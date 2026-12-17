import Foundation

/// 从 lighthouse 拿到的一个节点。
struct MeshRosterHost: Equatable {
    var name: String
    var overlay: String
    /// lighthouse 日志里这个节点最后一次握手/拆隧道的时间。仅作上下文：nebula 只记
    /// 状态变化，所以这里沉默表示隧道稳定，不代表节点消失。
    var lastActivityAt: Int
    /// lighthouse 自己探测的结果。nil 表示它没探测过（或探不了），与探测失败不同。
    var lighthouseReachable: Bool?
    var lighthouseRttUs: Int?
}

/// 结合两个观测点后对某节点的结论。
enum MeshState: String {
    /// 本机能到达
    case online
    /// lighthouse 能到达而本机不能：设备是活的，坏的是本机到它的那条隧道
    case tunnelDown = "tunnel_down"
    /// 两个观测点都到不了
    case offline
    /// 本机到不了，且 lighthouse 没有意见，暂时无法归因
    case unreachable
}

/// 取 lighthouse 历史时说不出答案的三种原因。都要能分开告诉用户：空图配一句
/// 「暂无数据」会把「没配地址」「连不上」「lighthouse 太旧」全说成同一件事。
enum MeshHistoryError: Error, Equatable {
    case notConfigured
    case unreachable
    /// 老版本 lighthouse 不认 `/history`，对任何路径都返回名册文档。
    case unsupported
}

/// 一个节点，聚合好可直接渲染。
struct MeshHostView: Equatable {
    var name: String
    var overlay: String
    var state: MeshState
    /// 本轮探测的往返值，与窗口平均值不同：“当前”一列的意义就在于它可以和背后
    /// 那一小时不一致。
    var latestRttUs: UInt32?
    var samples = 0
    var okSamples = 0
    var rttMinUs: Int?
    var rttMaxUs: Int?
    var rttSumUs = 0
    /// lighthouse 自己的往返值。本机到不了对方时展示，它是“判隧道坏而不是判设备坏”
    /// 的依据。
    var lighthouseRttUs: Int?

    var rttAvgUs: Int? { okSamples > 0 ? rttSumUs / okSamples : nil }
    var lostSamples: Int { max(0, samples - okSamples) }
}

/// 本机视角的 nebula overlay。
///
/// 与 Multi-Host Sync 刻意分开：那边是“和我共享用量的那几台”（装了本应用并配对过），
/// 这边是“VPN 上的每一台设备”（凡是有证书的，绝大多数永远不会跑本应用）。用集群同步
/// 去测网格，等于让小集合冒充大集合，而且量到的是局域网路径而不是隧道。
final class MeshMonitor: ObservableObject {
    private static let lighthouseKey = "elink_mesh_lighthouse_url"

    /// 采集器发布名册的地址，例如 `http://192.168.100.200:8767`。
    /// 留空则关闭网格视图：没有名册就没有设备清单可探。
    static var lighthouse: String {
        get { UserDefaults.standard.string(forKey: lighthouseKey) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: lighthouseKey) }
    }

    /// 允许省略 scheme：面板里手输地址时补全比报错友好。
    static func lighthouseURL(from text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let normalized = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
        guard let url = URL(string: normalized), url.host != nil else { return nil }
        return url
    }

    @Published private(set) var hosts: [MeshHostView] = []
    /// 有没有一个可用的 lighthouse 地址。没配地址和连不上必须分开：前者要用户去填一个，
    /// 后者只能等，而「lighthouse 不可达」这一句会把没填地址的人引向排查网络。
    @Published private(set) var configured: Bool
    /// 一次名册拉取失败后置 false；视图继续用上一次的名册，lighthouse 重启不该让
    /// 整个网格视图变空。
    @Published private(set) var lighthouseReachable = false
    /// 完全打不开 ICMP socket 时为 false，UI 据此说明“测不了”，而不是把每台都画成掉线
    @Published private(set) var icmpAvailable = IcmpProbe.available()
    @Published private(set) var updatedAt: Date?

    private let store: UsageStore
    private var lighthouseURL: URL?
    private let windowSeconds: TimeInterval
    private let queue = DispatchQueue(label: "ai.elink.mesh-monitor", qos: .utility)
    private let refreshLock = NSLock()
    private var refreshPending = false
    private let session: URLSession
    private var timer: Timer?
    private var roster: [MeshRosterHost] = []

    init(store: UsageStore, lighthouseURL: URL?,
         windowSeconds: TimeInterval = 3600,
         session: URLSession = .shared) {
        self.store = store
        self.lighthouseURL = lighthouseURL
        self.configured = lighthouseURL != nil
        self.windowSeconds = windowSeconds
        self.session = session
    }

    deinit { timer?.invalidate() }

    /// 换 lighthouse 地址后立刻生效。面板里改完还要重启应用才认，等于把一个
    /// 输入框做成了配置文件。
    func reconfigure(lighthouseURL: URL?, interval: TimeInterval = 30) {
        queue.async { [weak self] in
            guard let self else { return }
            self.lighthouseURL = lighthouseURL
            self.roster = []
        }
        publishConfigured(lighthouseURL != nil)
        guard lighthouseURL != nil else {
            stop()
            publish(hosts: [], lighthouseReachable: false,
                    icmpAvailable: icmpAvailable, at: Date())
            return
        }
        start(interval: interval)
    }

    /// 三十秒既能让节点恢复很快可见，又不至于让网格本身变成一个流量来源。
    func start(interval: TimeInterval = 30) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            self?.queue.async { self?.runOnce() }
        }
        queue.async { [weak self] in self?.runOnce() }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// 面板打开时补一轮，但只在数据确实旧了才补。
    ///
    /// 这张卡是「我怀疑出问题了」才会点开的，等满 30 秒常规节拍才看到答案，等于让它
    /// 诚实而不可用——年龄那行避免了误导，可要的答案还是得等。
    ///
    /// 守卫不能省：探测队列是串行的，一轮全网约四秒（不通的节点各占一次超时），反复
    /// 开关面板会把 sweep 排成队列，变成持续发包。
    func refreshIfStale(maxAge: TimeInterval = 10, now: Date = Date()) {
        guard configured, Self.isStale(updatedAt, maxAge: maxAge, now: now) else { return }
        refreshLock.lock()
        defer { refreshLock.unlock() }
        guard !refreshPending else { return }
        refreshPending = true
        queue.async { [weak self] in
            guard let self else { return }
            self.runOnce()
            DispatchQueue.main.async {
                self.refreshLock.withLock { self.refreshPending = false }
            }
        }
    }

    /// 从未探测过也算旧：那正是最需要补一轮的时候。
    static func isStale(_ updatedAt: Date?, maxAge: TimeInterval, now: Date = Date()) -> Bool {
        guard let updatedAt else { return true }
        return now.timeIntervalSince(updatedAt) >= maxAge
    }

    func runOnce(now: Date = Date()) {
        let fetched = fetchRoster()
        if let fetched { roster = fetched }
        let available = IcmpProbe.available()

        // 状态取本轮探测自己的结果，不从桶里读回：桶跨五分钟，刚掉线的节点会被读成
        // 还在线。
        var probed: [String: (MeshState, UInt32?)] = [:]
        if available {
            for (index, host) in roster.enumerated() {
                let rtt = IcmpProbe.ping(address: host.overlay, sequence: UInt16(index + 1))
                store.recordMeshSample(hostName: host.name, at: now, rttUs: rtt)
                probed[host.name] = (Self.classify(local: rtt,
                                                   lighthouseReachable: host.lighthouseReachable),
                                     rtt)
            }
        }

        let window = store.meshAggregates(since: now.addingTimeInterval(-windowSeconds))
        let views = roster.map { host -> MeshHostView in
            let aggregate = window[host.name]
            let (state, latest) = probed[host.name] ?? (.unreachable, nil)
            return MeshHostView(
                name: host.name, overlay: host.overlay,
                state: available ? state : .unreachable,
                latestRttUs: latest,
                samples: aggregate?.samples ?? 0,
                okSamples: aggregate?.okSamples ?? 0,
                rttMinUs: aggregate?.rttMinUs,
                rttMaxUs: aggregate?.rttMaxUs,
                rttSumUs: aggregate?.rttSumUs ?? 0,
                lighthouseRttUs: host.lighthouseRttUs
            )
        }
        publish(hosts: views, lighthouseReachable: fetched != nil,
                icmpAvailable: available, at: now)
    }

    /// 某节点的逐桶历史，本机视角。同步读库：只在用户点开某一台时调用，一次十几行。
    func history(for hostName: String, window: TimeInterval = 6 * 3600) -> [MeshBucketPoint] {
        store.meshHistory(hostName: hostName, since: Date().addingTimeInterval(-window))
    }

    /// lighthouse 视角的逐桶历史，按节点名分组。
    ///
    /// 本机视角只测得到「我到它」的那些隧道，而网格上大多数链路本机根本不在其上。
    /// 2026-07-29 夜里断的是 lighthouse 到 DS925 那一条：本机对两端都通，两条本地曲线
    /// 平得像什么都没发生。要回答那种问题只能问 lighthouse 自己。
    ///
    /// 而且必须问它要**历史**而不是当前值：事故发生在夜里，本机那时是睡着的，任何
    /// 「本机在线时顺手记一笔」的方案在这种时段都只会留下空白。
    func fetchLighthouseHistory(
        window: TimeInterval,
        completion: @escaping (Result<[String: [MeshBucketPoint]], MeshHistoryError>) -> Void
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let finish = { (result: Result<[String: [MeshBucketPoint]], MeshHistoryError>) in
                DispatchQueue.main.async { completion(result) }
            }
            guard let base = self.lighthouseURL,
                  let url = Self.historyURL(base: base, window: window) else {
                finish(.failure(.notConfigured))
                return
            }
            var request = URLRequest(url: url)
            // 比名册那 5 秒宽：一次七天的查询要读上万行并拼成一份文档。
            request.timeoutInterval = 15
            // 不像 fetchRoster 那样用信号量等结果：那条路径的调用者本身是同步的，
            // 而这里只是取地址要用一下这条串行队列。阻塞在这里等十几秒，会把整轮
            // ICMP sweep 一起卡住——为了看历史而让实时状态停摆，本末倒置。
            self.session.dataTask(with: request) { data, _, _ in
                guard let data else {
                    finish(.failure(.unreachable))
                    return
                }
                guard let history = Self.parseHistory(data) else {
                    finish(.failure(.unsupported))
                    return
                }
                finish(.success(history))
            }.resume()
        }
    }

    /// 一次探测的往返上限。这个数字的作用不是「多久算慢」，而是划出一个**做算术不会
    /// 溢出**的取值域：图表要算 `high - low`、报表要算 `samples - okSamples`，Swift 的
    /// 整数运算越界会直接 trap，而这些数来自一份明文 HTTP 文档——lighthouse 被换掉、
    /// 或者 overlay 上有人插在中间，就能用一个 `Int.max` 把 app 打崩。
    ///
    /// 一小时的往返在任何真实链路上都是荒谬值，所以拒绝它不会丢掉有意义的数据。
    static let maxPlausibleRttUs = 3_600_000_000
    /// 一个五分钟桶里最多容得下的探测次数，同上：给算术划一个安全域。
    static let maxPlausibleSamples = 1_000_000

    /// 计数必须自洽：非负、且成功数不超过总数。不自洽的桶直接丢弃而不是钳到边界——
    /// 「探了 5 次成功 9 次」不是一个可以修正的值，它只说明这份文档不可信。
    static func sanitizedCounts(samples: Int, ok: Int) -> (samples: Int, ok: Int)? {
        guard samples >= 0, ok >= 0, ok <= samples, samples <= maxPlausibleSamples else {
            return nil
        }
        return (samples, ok)
    }

    /// 往返值超出取值域就当作没有这个读数：延迟缺失只是少画一段线，而 trap 是崩溃。
    static func sanitizedRtt(_ value: Any?) -> Int? {
        guard let micros = value as? Int, micros >= 0, micros <= maxPlausibleRttUs else {
            return nil
        }
        return micros
    }

    static func historyURL(base: URL, window: TimeInterval) -> URL? {
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.path = "/history"
        components?.queryItems = [URLQueryItem(name: "window", value: String(Int(window)))]
        return components?.url
    }

    /// 解析 lighthouse 的历史文档。
    ///
    /// 返回 nil 而不是空字典表示「这不是一份历史文档」——老版本 lighthouse 对任何路径
    /// 都回名册，两者都有 `hosts` 键，靠 `bucket_width_s` 区分。把它当成空历史会让
    /// 「lighthouse 太旧」显示成「这段时间一切正常」。
    static func parseHistory(_ data: Data) -> [String: [MeshBucketPoint]]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["bucket_width_s"] != nil,
              let hosts = object["hosts"] as? [[String: Any]] else { return nil }
        var result: [String: [MeshBucketPoint]] = [:]
        for host in hosts {
            guard let name = host["name"] as? String,
                  let rows = host["buckets"] as? [[Any?]] else { continue }
            result[name] = rows.compactMap { row in
                // [bucket_at, samples, ok_samples, rtt_min_us, rtt_max_us, rtt_sum_us]
                guard row.count >= 6,
                      let bucketAt = row[0] as? Double ?? (row[0] as? Int).map(Double.init),
                      let samples = row[1] as? Int, let ok = row[2] as? Int,
                      let counts = Self.sanitizedCounts(samples: samples, ok: ok) else { return nil }
                let sum = row[5] as? Int
                return MeshBucketPoint(
                    bucketAt: Date(timeIntervalSince1970: bucketAt),
                    samples: counts.samples, okSamples: counts.ok,
                    rttMinUs: Self.sanitizedRtt(row[3]), rttMaxUs: Self.sanitizedRtt(row[4]),
                    rttAvgUs: counts.ok > 0 ? Self.sanitizedRtt(sum).map { $0 / counts.ok } : nil
                )
            }
        }
        return result
    }

    /// 本机探通就结束提问：无论 lighthouse 怎么看，本机能到达对方，而这正是用户在问的。
    static func classify(local: UInt32?, lighthouseReachable: Bool?) -> MeshState {
        if local != nil { return .online }
        switch lighthouseReachable {
        case .some(true): return .tunnelDown
        case .some(false): return .offline
        case .none: return .unreachable
        }
    }

    /// 名册的条数上限。每一条都会换来一次串行 ICMP 探测和一次落库，所以这份明文
    /// 文档的长度直接决定本机干多少活。一张 nebula 网不会有几百台，超出就说明这份
    /// 文档不是它自称的东西。
    static let maxRosterHosts = 256
    /// 名字只用来显示和当数据库主键，长的没有意义，只会撑大每一行。
    static let maxHostNameLength = 64

    /// 解析 lighthouse 发布的名册。
    ///
    /// overlay 地址解析不出来的条目直接丢弃而不是猜：探测需要地址，编一个出来等于
    /// 报告一台不存在的设备。
    static func parseRoster(_ data: Data) -> [MeshRosterHost] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hosts = object["hosts"] as? [[String: Any]] else { return [] }
        return hosts.prefix(maxRosterHosts).compactMap { host in
            guard let name = host["name"] as? String,
                  !name.isEmpty, name.count <= maxHostNameLength,
                  let overlay = host["overlay"] as? String,
                  overlay.withCString({ pointer -> Bool in
                      var address = in_addr()
                      return inet_pton(AF_INET, pointer, &address) == 1
                  }) else { return nil }
            let probedAt = host["probed_at"] as? Int
            let rtt = sanitizedRtt(host["rtt_us"])
            return MeshRosterHost(
                name: name, overlay: overlay,
                lastActivityAt: host["last_activity_at"] as? Int ?? 0,
                lighthouseReachable: probedAt.map { _ in rtt != nil },
                lighthouseRttUs: rtt
            )
        }
    }

    /// 明文 HTTP，无鉴权，因此 lighthouse 侧只绑 overlay 地址：这份文档列出了每台
    /// 节点及其 WAN 地址，保护手段是只有 VPN 内能碰到那个端口。
    private func fetchRoster() -> [MeshRosterHost]? {
        guard let lighthouseURL else { return nil }
        var request = URLRequest(url: lighthouseURL)
        request.timeoutInterval = 5
        var result: [MeshRosterHost]?
        let waiter = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, _, _ in
            if let data { result = Self.parseRoster(data) }
            waiter.signal()
        }.resume()
        _ = waiter.wait(timeout: .now() + 8)
        guard let roster = result, !roster.isEmpty else { return nil }
        return roster
    }

    private func publish(hosts: [MeshHostView], lighthouseReachable: Bool,
                         icmpAvailable: Bool, at now: Date) {
        let apply = { [weak self] in
            guard let self else { return }
            self.hosts = hosts
            self.lighthouseReachable = lighthouseReachable
            self.icmpAvailable = icmpAvailable
            self.updatedAt = now
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }

    private func publishConfigured(_ configured: Bool) {
        let apply: () -> Void = { [weak self] in
            self?.configured = configured
        }
        if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    }
}
