import Combine
import Foundation

/// SSH 服务器的只读监控。公开接口都在主线程调用。
///
/// 只在服务器页可见时轮询：可以同时开多个窗口，所以 `start`/`stop` 成对计数，
/// 最后一个页面消失才停。
final class SSHServerMonitor: ObservableObject {
    @Published private(set) var servers: [SSHServer] = []
    /// 按服务器 id。失败时保留上一次读数，另在 `failures` 里标明原因。
    @Published private(set) var readings: [String: SSHReading] = [:]
    @Published private(set) var failures: [String: SSHFailure] = [:]

    /// 用户在本机改动了列表
    var onEdit: () -> Void = {}

    private let store: SSHServerStore?
    private var cloudChanges: AnyCancellable?
    private let transport: SSHTransport
    private let interval: TimeInterval
    private let clock: () -> Date

    /// 每台各占一个位置，一台卡住只占用自己的那个；同时最多连四台。
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "ai.elink.ssh"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 4
        return queue
    }()

    // 以下状态只在主线程读写
    private var viewers = 0
    private var timer: Timer?
    /// 正在读的服务器。取消后仍留在这里，直到连接真正结束，保证同一台不会同时连两次。
    private var inFlight: [String: CancellableOperation] = [:]
    /// 取消后等旧连接结束就要重读的服务器
    private var rereads: Set<String> = []
    /// 连续失败的次数，以及下一次自动读取不早于何时
    private var backoff: [String: (failures: Int, until: Date)] = [:]

    private static let timeout: TimeInterval = 15

    /// `store` 为 nil 时只存在内存里（测试和预览用），不碰用户的数据库。
    init(store: SSHServerStore? = nil, transport: SSHTransport = SSHConnection(),
         interval: TimeInterval = 10, clock: @escaping () -> Date = Date.init) {
        self.store = store
        self.transport = transport
        self.interval = interval
        self.clock = clock
        servers = store?.load() ?? []
        if let store {
            cloudChanges = NotificationCenter.default.publisher(for: SSHServerSync.didChange, object: store.store)
                .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.reload() }
        }
    }

    /// 账户同步改动了列表：登录信息变了的丢掉旧读数，页面开着就马上读。
    private func reload() {
        guard let store else { return }
        let old = Dictionary(servers.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        servers = store.load()
        let current = Set(servers.map(\.id))
        for id in old.keys where !current.contains(id) { forget(id) }
        for server in servers {
            var previous = old[server.id]
            previous?.name = server.name
            previous?.hostKeys = server.hostKeys
            // 收到公钥后，之前因为没核实而停下的要重试
            guard previous != server || failures[server.id] == .hostKeyUnverified else { continue }
            if previous != nil { forget(server.id) }
            if viewers > 0 { read(server.id) }
        }
    }

    private func forget(_ id: String) {
        readings[id] = nil
        failures[id] = nil
        backoff[id] = nil
        rereads.remove(id)
        inFlight[id]?.cancel()
    }

    deinit {
        timer?.invalidate()
        inFlight.values.forEach { $0.cancel() }
    }

    // MARK: - 生命周期

    func start() {
        viewers += 1
        guard viewers == 1 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.poll()
        }
        // 来回切换页面时不重复读刚读过的
        poll(skippingNewerThan: 5)
    }

    func stop() {
        guard viewers > 0 else { return }
        viewers -= 1
        guard viewers == 0 else { return }
        timer?.invalidate()
        timer = nil
        rereads.removeAll()
        inFlight.values.forEach { $0.cancel() }
    }

    /// 立即读一轮
    func refresh() {
        for server in servers {
            backoff[server.id] = nil
            read(server.id)
        }
    }

    /// 自动读取的一轮：跳过还在退避的服务器。
    func poll(skippingNewerThan age: TimeInterval = 0) {
        let now = clock()
        for server in servers where now >= backoff[server.id]?.until ?? .distantPast {
            if let last = readings[server.id]?.fetchedAt, (0..<age).contains(now.timeIntervalSince(last)) { continue }
            read(server.id)
        }
    }

    // MARK: - 读取

    private func read(_ id: String) {
        if let running = inFlight[id] {
            // 没取消的那次就是最新的，不用再排；已取消的要等它断开
            if running.isCancelled { rereads.insert(id) }
            return
        }
        guard let server = servers.first(where: { $0.id == id }) else { return }
        let op = CancellableOperation()
        inFlight[id] = op
        // 隔了很久的读数只能算出这段时间的平均值，当成「现在的速率」显示是错的
        let previous = readings[id].flatMap { clock().timeIntervalSince($0.fetchedAt) <= 120 ? $0 : nil }
        queue.addOperation { [transport, clock, weak self] in
            let result = op.isCancelled ? .failure(.timedOut)
                : Self.fetch(server, previous: previous, transport: transport, clock: clock, operation: op)
            var keys: String?
            if server.auth == .password, server.hostKeys?.isEmpty ?? true, case .success = result {
                keys = transport.hostKeys(of: server)
            }
            DispatchQueue.main.async { [keys] in
                self?.finish(id, op: op, result: result)
                if let keys, !op.isCancelled { self?.record(hostKeys: keys, for: server) }
            }
        }
    }

    private static func fetch(_ server: SSHServer, previous: SSHReading?, transport: SSHTransport,
                              clock: () -> Date, operation: CancellableOperation) -> Result<SSHReading, SSHFailure> {
        transport.run(SSHProbe.script, on: server, timeout: timeout, operation: operation)
            .flatMap { SSHProbe.parse($0, previous: previous, now: clock()) }
    }

    /// 记下核实过的公钥，其他设备收到后才敢把密码发给它
    private func record(hostKeys: String, for server: SSHServer) {
        guard let index = servers.firstIndex(of: server),
              (try? store?.record(hostKeys: hostKeys, for: server)) != false else { return }
        servers[index].hostKeys = hostKeys
        onEdit()
    }

    private func finish(_ id: String, op: CancellableOperation, result: Result<SSHReading, SSHFailure>) {
        inFlight[id] = nil
        // 取消意味着页面关了，或这台服务器已经被修改、删除：结果作废
        guard !op.isCancelled else {
            if rereads.remove(id) != nil { read(id) }
            return
        }
        switch result {
        case let .success(reading):
            readings[id] = reading
            backoff[id] = nil
            if failures[id] != nil { failures[id] = nil }
        case let .failure(failure):
            let count = (backoff[id]?.failures ?? 0) + 1
            backoff[id] = (count, Self.retryDate(after: failure, failures: count, now: clock()))
            if failures[id] != failure {
                failures[id] = failure
                Log.warning("ssh server \(id.prefix(8)) read failed: \(failure)", category: "ssh")
            }
        }
    }

    /// 登录类的失败不会自己好，反复尝试还会让这台 Mac 被 fail2ban 封掉，
    /// 所以等用户修改或手动刷新；其余的从 30 秒起翻倍，最多 5 分钟。
    static func retryDate(after failure: SSHFailure, failures: Int, now: Date) -> Date {
        switch failure {
        case .authentication, .passphrase, .keyUnreadable, .hostKeyChanged, .hostKeyUnverified:
            return .distantFuture
        default:
            return now.addingTimeInterval(min(300, 30 * pow(2, Double(failures - 1))))
        }
    }

    // MARK: - 编辑

    /// 用表单里的内容连一次，不保存。completion 在主线程。
    @discardableResult
    func test(_ server: SSHServer,
              completion: @escaping (Result<SSHReading, SSHFailure>) -> Void) -> CancellableOperation {
        let op = CancellableOperation()
        // 测试不能放宽校验，否则没核实的主机会先收到密码
        let server = trusting(server, accepting: false)
        // 不排在轮询后面：有人正等着结果
        DispatchQueue.global(qos: .userInitiated).async { [transport, clock] in
            guard !op.isCancelled else { return }
            let result = Self.fetch(server, previous: nil, transport: transport, clock: clock, operation: op)
            DispatchQueue.main.async {
                guard !op.isCancelled else { return }
                completion(result)
            }
        }
        return op
    }

    /// 换了地址或登录方式，或者看过主机密钥的提示后仍然保存，就重新记一次主机公钥；其余沿用已核实的。
    private func trusting(_ server: SSHServer, accepting: Bool = true) -> SSHServer {
        var server = server
        let valid = (try? SSHServerStore.validated(server)) ?? server
        let old = servers.first { $0.id == server.id }
        // 只是测试时，表单里预填的旧密码只能发给原来那台：换了端口或地址，公钥也要对得上
        if !accepting, let old, old.auth == .password, valid.auth == .password, valid.password == old.password {
            server.hostKeys = old.hostKeys
            return server
        }
        let sameHost = old.map { ($0.host, $0.port, $0.auth) == (valid.host, valid.port, valid.auth) } ?? false
        let warned = failures[server.id] == .hostKeyChanged || failures[server.id] == .hostKeyUnverified
        server.hostKeys = sameHost && !warned ? old?.hostKeys : nil
        return server
    }

    /// 保存（新增或覆盖）并马上读一次；登录信息变了就丢掉旧读数。
    func save(_ server: SSHServer) throws {
        let server = trusting(server)
        let saved = try store?.save(server) ?? SSHServerStore.validated(server)
        if let index = servers.firstIndex(where: { $0.id == saved.id }) {
            let old = servers[index]
            if (old.host, old.port, old.user, old.auth) != (saved.host, saved.port, saved.user, saved.auth) {
                readings[saved.id] = nil
                failures[saved.id] = nil
            }
            servers[index] = saved
        } else {
            servers.append(saved)
        }
        backoff[saved.id] = nil
        inFlight[saved.id]?.cancel()
        read(saved.id)
        onEdit()
    }

    func remove(id: String) throws {
        try store?.remove(id: id)
        servers.removeAll { $0.id == id }
        forget(id)
        onEdit()
    }
}
