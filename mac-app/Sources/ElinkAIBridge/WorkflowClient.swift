import Foundation
import Combine
import CryptoKit
import ServiceManagement
import WorkflowProtocol
import HarnessKit

/// 进度只通知正在显示这项任务的行和详情，任务顺序由客户端维护。
final class WorkflowRunItem: ObservableObject, Identifiable {
    let id: UUID
    let createdAt: Date
    let objectWillChange = ObservableObjectPublisher()
    fileprivate(set) var run: WorkflowRun {
        willSet { objectWillChange.send() }
    }

    init(_ run: WorkflowRun) {
        id = run.id
        createdAt = run.createdAt
        self.run = run
    }
}

/// App 不读工作流数据库。每次调用有独立的超时，重连后按游标补齐变化。
final class WorkflowClient: ObservableObject {
    enum Service: Equatable {
        case off, unpackaged, requiresApproval, connecting, connected, failed(String)
    }

    private(set) var items: [WorkflowRunItem] = []
    private var byID: [UUID: WorkflowRunItem] = [:]
    @Published private(set) var delivering = 0
    @Published private(set) var installed: [HarnessID] = []
    @Published private(set) var service = Service.off
    @Published private(set) var busy = false
    @Published var error: String?

    var connected: Bool { service == .connected }
    var enabled: Bool { service != .off && service != .unpackaged }
    func item(_ id: UUID?) -> WorkflowRunItem? { id.flatMap { byID[$0] } }

    private let queue = DispatchQueue(label: "local.elink-ai.workflow.client", qos: .userInitiated)
    private var cursor: WorkflowCursor?
    private var refreshing = false
    private var refreshAgain = false

    init() {}

    #if DEBUG
    init(previewRuns: [WorkflowRun], installed: [HarnessID]) {
        items = previewRuns.map(WorkflowRunItem.init)
        byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        delivering = previewRuns.filter { $0.phase == .delivering }.count
        self.installed = installed
        service = .connected
    }
    #endif

    static var agent: SMAppService { SMAppService.agent(plistName: WorkflowWire.plist) }
    static var packaged: Bool {
        let bundle = Bundle.main.bundleURL
        return bundle.pathExtension == "app" && FileManager.default.isExecutableFile(atPath: WorkflowWire.service(in: bundle).path)
    }

    func refresh() {
        guard !busy, !refreshing else { refreshAgain = true; return }
        guard Self.packaged else {
            setService(.unpackaged)
            return
        }
        let state = Self.agent.status
        guard state == .enabled else {
            setService(state == .requiresApproval ? .requiresApproval : .off)
            return
        }
        if !enabled || service == .requiresApproval { setService(.connecting) }
        refreshing = true
        let start = cursor
        queue.async {
            let result: Result<([HarnessID], [BoardPage]), Error> = Result {
                let link = try WorkflowLink()
                guard case let .connected(installed) = try link.request(.connect) else { throw WorkflowLink.invalid }
                var pages: [BoardPage] = []
                repeat {
                    guard case let .board(page) = try link.request(.changes(pages.last?.cursor ?? start)) else {
                        throw WorkflowLink.invalid
                    }
                    pages.append(page)
                } while pages.last?.more == true && pages.count < 20
                return (installed, pages)
            }
            DispatchQueue.main.async {
                defer {
                    self.refreshing = false
                    if self.refreshAgain { self.refreshAgain = false; self.refresh() }
                }
                switch result {
                case let .success((installed, pages)):
                    self.apply(installed: installed, pages: pages)
                case let .failure(error):
                    self.setService(.failed(error.localizedDescription))
                }
            }
        }
    }

    private func setService(_ state: Service) {
        if service != state { service = state }
    }

    func apply(installed: [HarnessID], pages: [BoardPage]) {
        if self.installed != installed { self.installed = installed }
        setService(.connected)
        guard let last = pages.last else { return }
        cursor = last.cursor
        guard pages.contains(where: { $0.reset || !$0.runs.isEmpty }) else { return }

        // 同一批分页中服务也可能换库。最后一次 reset 之前的记录都不再有效。
        let batch = pages[(pages.lastIndex(where: \.reset) ?? pages.startIndex)...]
        let reset = batch.first?.reset == true
        if reset { byID.removeAll() }
        var activeDeliveries = reset ? 0 : delivering
        var eligibilityChanged = false
        var additions: [WorkflowRunItem] = []
        for page in batch {
            for run in page.runs {
                if let item = byID[run.id] {
                    let old = item.run.phase
                    if old == .delivering { activeDeliveries -= 1 }
                    if old.dependencyUnavailable != run.phase.dependencyUnavailable { eligibilityChanged = true }
                    item.run = run
                } else {
                    let item = WorkflowRunItem(run)
                    byID[item.id] = item
                    additions.append(item)
                }
                if run.phase == .delivering { activeDeliveries += 1 }
            }
        }
        if activeDeliveries != delivering { delivering = activeDeliveries }
        // 前置任务列表的成员也会在任务取消或耗尽轮次时变化。
        if reset || !additions.isEmpty || eligibilityChanged { objectWillChange.send() }
        guard reset || !additions.isEmpty else { return }
        additions.sort { $0.createdAt > $1.createdAt }
        if reset || items.isEmpty {
            items = additions
        } else if let first = items.first, let last = additions.last, last.createdAt >= first.createdAt {
            items.insert(contentsOf: additions, at: 0)
        } else {
            // 补读按变更序号分页，后到的任务不一定更早创建。
            let previous = items.last?.createdAt
            items.append(contentsOf: additions)
            if let previous, let newest = additions.first, newest.createdAt > previous {
                items.sort { $0.createdAt > $1.createdAt }
            }
        }
    }

    func enable() {
        perform {
            guard Self.packaged else { throw WorkflowLink.invalid }
            let agent = Self.agent
            if agent.status == .notRegistered { try agent.register() }
            if agent.status == .requiresApproval { DispatchQueue.main.async { SMAppService.openSystemSettingsLoginItems() } }
        }
    }

    func disable() {
        perform {
            let agent = Self.agent
            if agent.status == .enabled { try WorkflowLink().stop(upgrade: false) }
            if agent.status != .notRegistered { try agent.unregister() }
        }
    }

    func submit(_ card: WorkflowCard, accepted: @escaping (UUID) -> Void) {
        send(.enqueue(card), accepted: accepted)
    }

    func control(_ run: WorkflowRun, _ action: WorkflowAction) {
        send(.control(id: run.id, revision: run.revision, action: action))
    }

    func reconcile(_ run: WorkflowRun) {
        perform {
            guard case .receipt(run.id) = try WorkflowLink().request(.reconcile(run.id, revision: run.revision))
            else { throw WorkflowLink.invalid }
        }
    }

    private func send(_ command: WorkflowCommand, accepted: ((UUID) -> Void)? = nil) {
        perform {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let hash = SHA256.hash(data: try encoder.encode(command)).map { String(format: "%02x", $0) }.joined()
            let key = "workflow.pending." + hash
            let defaults = UserDefaults.standard
            let id = defaults.string(forKey: key).flatMap(UUID.init(uuidString:)) ?? UUID()
            defaults.set(id.uuidString, forKey: key)
            let run = try Self.confirm(command, id: id, digest: hash) { try WorkflowLink().request($0) }
            defaults.removeObject(forKey: key)
            if let accepted { DispatchQueue.main.async { accepted(run) } }
        }
    }

    @discardableResult
    static func confirm(_ command: WorkflowCommand, id: UUID, digest: String,
                        request: (WorkflowRequest) throws -> WorkflowReply) throws -> UUID {
        let result: WorkflowReply
        do { result = try request(.send(id, command)) }
        catch is WorkflowLink.Interrupted { result = try request(.receipt(id, digest: digest)) }
        guard case let .receipt(run?) = result else { throw WorkflowLink.invalid }
        if case let .control(expected, _, _) = command, run != expected { throw WorkflowLink.invalid }
        return run
    }

    func read(_ run: WorkflowRun, _ artifact: Artifact, completion: @escaping (Result<String, Error>) -> Void) {
        queue.async {
            let result = Result { () throws -> String in
                let link = try WorkflowLink()
                var data = Data()
                while true {
                    guard case let .chunk(chunk, more) = try link.request(.read(run.id, revision: run.revision,
                                                                                artifact, offset: data.count)),
                          !chunk.isEmpty || !more, data.count + chunk.count <= 8_000_000 else { throw WorkflowLink.invalid }
                    data.append(chunk)
                    if !more { return String(decoding: data, as: UTF8.self) }
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private func perform(_ operation: @escaping () throws -> Void) {
        guard !busy else { return }
        busy = true
        error = nil
        queue.async {
            let result = Result { try operation() }
            DispatchQueue.main.async {
                self.busy = false
                if case let .failure(error) = result { self.error = error.localizedDescription }
                self.refresh()
            }
        }
    }
}

/// 仅在后台串行队列使用。回复、连接中断、超时竞争同一次完成。
final class WorkflowLink {
    struct Interrupted: LocalizedError {
        var errorDescription: String? { WorkflowLink.invalid.localizedDescription }
    }
    static var invalid: WorkflowError { WorkflowError(tr("工作流服务不可用或版本不兼容", "Service unavailable or incompatible")) }
    private let connection: NSXPCConnection

    init(app: URL = Bundle.main.bundleURL) throws {
        let requirement = try WorkflowWire.requirement(for: WorkflowWire.service(in: app))
        connection = NSXPCConnection(machServiceName: WorkflowWire.label, options: [])
        connection.setCodeSigningRequirement(requirement)
        connection.remoteObjectInterface = NSXPCInterface(with: WorkflowTransport.self)
        connection.resume()
    }

    deinit { connection.invalidate() }

    func stop(upgrade: Bool) throws {
        guard case .stopped = try request(.prepareStop(UUID(), upgrade: upgrade)) else { throw Self.invalid }
    }

    private final class ReplyBox {
        let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var data: Data?
        func receive(_ reply: Data) {
            lock.withLock {
                guard data == nil else { return }
                data = reply
                ready.signal()
            }
        }
        func value() -> Data? { lock.withLock { data } }
    }

    func request(_ request: WorkflowRequest) throws -> WorkflowReply {
        let box = ReplyBox()
        let data = try WorkflowWire.encode(request)
        guard let proxy = connection.remoteObjectProxyWithErrorHandler({ _ in box.receive(Data()) }) as? WorkflowTransport
        else { throw Interrupted() }
        proxy.request(data, reply: box.receive)
        guard box.ready.wait(timeout: .now() + 20) == .success, let response = box.value(), !response.isEmpty else {
            throw Interrupted()
        }
        let reply = try WorkflowWire.decode(WorkflowReply.self, response)
        if case let .failed(message) = reply { throw WorkflowError(message) }
        return reply
    }
}
