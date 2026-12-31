import CryptoKit
import Foundation

final class ClusterManager: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var nodes: [ClusterNodeRecord] = []

    let cloud: CloudAccount
    var localStatusProvider: (() -> BridgeSnapshot)?
    /// 聚合时区实际变化（登录/退出）后触发；宿主据此调度用量维护任务，
    /// 迁移起点由持久化的“已应用分桶时区”决定，与凭据的瞬时旧值无关
    var onAggregationTimeZoneChange: (() -> Void)?

    let store: UsageStore
    private let lock = NSLock()
    private var credentials: ClusterCredentials
    private var liveStatuses: [String: ClusterLiveStatus] = [:]
    // 每次换账户时 +1；汇总期间变了就丢弃结果，避免把旧账户的数据算进来
    private var credentialsGeneration = 0

    init(store: UsageStore, credentials: ClusterCredentials? = nil,
         credentialStore: ClusterCredentialStore? = nil,
         cloudAPI: CloudAPI = CloudAPI()) {
        self.store = store
        self.credentials = credentials ?? (credentialStore ?? ClusterCredentialStore(store: store)).loadOrCreate()
        cloud = CloudAccount(store: store, credentials: self.credentials, api: cloudAPI)
        if self.credentials.cloud?.session != nil { liveStatuses = store.cloudLiveStatuses() }
        cloud.manager = self
        enabled = self.credentials.isClustered
        StatusService.setAggregationTimeZone(self.credentials.timezone)
        store.configureClusterStorage(
            nodeID: self.credentials.nodeID,
            nodeName: self.credentials.nodeName,
            aggregationEnabled: self.credentials.isClustered
        )
        store.onLocalDetailsChange = { [weak cloud] in
            Task { @MainActor in cloud?.usageChanged() }
        }
        store.onClusterUsageChange = { [weak cloud] _ in
            Task { @MainActor in cloud?.usageChanged() }
        }
        refreshPublishedState()
    }

    var nodeID: String { lock.holding { credentials.nodeID } }
    var nodeName: String { lock.holding { credentials.nodeName } }
    private var isClusteredNow: Bool { lock.holding { credentials.isClustered } }

    func start() {
        Task { @MainActor [weak self] in self?.cloud.start() }
    }

    @MainActor
    func setCloudIdentity(_ next: CloudIdentity) throws {
        let old = lock.holding { credentials }
        let oldZone = Self.resolvedTimeZone(old.timezone)
        var value = old
        value.clusterID = nil
        value.clusterSecret = nil
        value.cloud = next
        value.timezone = next.session?.secret.timezone
        try store.saveCloudCredentials(value, replacing: old)
        let cached = next.session == nil ? [:] : store.cloudLiveStatuses()
        lock.holding {
            credentialsGeneration += 1
            credentials = value
            liveStatuses = cached
        }
        store.setClusterAggregationEnabled(value.isClustered)
        enabled = value.isClustered
        NotificationCenter.default.post(name: UsageStore.dataDidChangeNotification, object: nil)
        StatusService.setAggregationTimeZone(value.timezone)
        if oldZone != Self.resolvedTimeZone(value.timezone) { onAggregationTimeZoneChange?() }
        refreshPublishedState()
    }

    @MainActor
    func restoreCloudUpdates() {
        let statuses = store.cloudLiveStatuses()
        lock.holding { liveStatuses = statuses }
        refreshPublishedState()
    }

    func cloudLiveStatus() async -> ClusterLiveStatus {
        let local = localStatusProvider?() ?? BridgeSnapshot()
        return ClusterLiveStatus(nodeID: nodeID, nodeName: nodeName, observedAt: Date(), local: local)
    }

    @MainActor
    func acceptCloudUpdates(_ updates: [ClusterLiveStatus]) {
        lock.holding {
            for update in updates where update.nodeID != credentials.nodeID {
                if let old = liveStatuses[update.nodeID], old.observedAt >= update.observedAt { continue }
                liveStatuses[update.nodeID] = update
            }
        }
        let now = Date()
        store.upsertClusterNode(ClusterNodeRecord(nodeID: nodeID, name: nodeName, endpoint: nil,
                                                 lastSeenAt: now, lastSyncAt: now))
        refreshPublishedState()
    }

    func protectedQuotaID(_ identity: String) -> String {
        let key = lock.holding { () -> SymmetricKey? in
            if let encoded = credentials.cloud?.session?.secret.accountKey, let data = Data(base64Encoded: encoded) {
                return SymmetricKey(data: data)
            }
            return try? ClusterCrypto.clusterKey(credentials)
        }
        return ClusterCrypto.protectedQuotaID(identity, clusterKey: key)
    }

    func aggregate(local: BridgeSnapshot, now: Date = Date(),
                   localEmailHints: @autoclosure () -> [String: [String: String]] = [:]) -> BridgeSnapshot {
        let generation = lock.holding { credentialsGeneration }
        guard isClusteredNow, store.hasCurrentSyncIdentity() else { return local }
        let emailHints = localEmailHints()
        store.upsertClusterNode(ClusterNodeRecord(
            nodeID: nodeID,
            name: nodeName,
            endpoint: nil,
            lastSeenAt: now,
            lastSyncAt: nil
        ))
        var result = local
        let today = StatusService.dayKey(now)
        let rows = store.clusterUsage(provider: "claude", since: today)
            + store.clusterUsage(provider: "codex", since: today)
            + store.clusterUsage(provider: "gemini", since: today)
        let localID = nodeID
        let known = lock.holding { Array(liveStatuses.values) }
        let live = Self.quotaPeers(known, excluding: localID, now: now)
            + [ClusterLiveStatus(nodeID: localID, nodeName: nodeName, observedAt: now, local: local)]
        result.claude = aggregateProvider("claude", rows: rows, live: live, now: now, localEmailHints: emailHints)
        result.codex = aggregateProvider("codex", rows: rows, live: live, now: now, localEmailHints: emailHints)
        result.gemini = aggregateProvider("gemini", rows: rows, live: live, now: now, localEmailHints: emailHints)
        // 额度只看 7 天内的观测，用量按日期算，机器离线再久也不丢
        result.grokDays = GrokUsage.merged(known.filter { $0.nodeID != localID }.compactMap(\.grokDays) + [local.grokDays])
        let grokCost = GrokUsage.costSummary(result.grokDays, now: now)
        result.grok = aggregateProvider("grok", rows: (result.grokDays[today] ?? [:]).map {
            DailyModelUsage(day: today, provider: "grok", model: $0.key, tokens: $0.value.tokens)
        }, live: live, now: now, localEmailHints: emailHints)
        result.grok.costToday = grokCost.todayTokens > 0 ? grokCost.todayCost : nil
        result.grok.unpricedModels = grokCost.unpricedModels
        result.usageFetchedAt = StatusService.latestUsageFetchedAt(
            claude: result.claude.usageFetchedAt,
            codex: result.codex.usageFetchedAt,
            gemini: result.gemini.usageFetchedAt
        )
        let records = store.clusterNodes()
        let online = records.filter { $0.isOnline(at: now) }.count
        result.cluster = ClusterSummary(
            enabled: true,
            nodeCount: max(1, records.count),
            onlineCount: max(1, online),
            lastSyncedAt: records.compactMap(\.lastSyncAt).max()
        )
        guard store.hasCurrentSyncIdentity(), lock.holding({ credentialsGeneration == generation }) else {
            return local
        }
        return result
    }

    static func quotaPeers(_ statuses: [ClusterLiveStatus], excluding localID: String, now: Date)
        -> [ClusterLiveStatus] {
        // Manifests relay observations from other nodes, including our own older
        // state. Never let that echo reintroduce accounts removed from this Mac.
        statuses.filter { $0.nodeID != localID && now.timeIntervalSince($0.observedAt) < 7 * 86400 }
    }

    private func aggregateProvider(_ provider: String, rows: [DailyModelUsage],
                                   live: [ClusterLiveStatus], now: Date,
                                   localEmailHints: [String: [String: String]] = [:]) -> AgentStatus {
        let statuses = Self.quotaObservations(provider, from: live)
        var models: [String: Int] = [:]
        for row in rows where row.provider == provider { models[row.model, default: 0] += row.tokens }
        let sortedModels = models.map { ModelUsage(model: $0.key, tokens: $0.value) }
            .sorted { $0.tokens == $1.tokens ? $0.model < $1.model : $0.tokens > $1.tokens }
        let online = statuses.filter { now.timeIntervalSince($0.0) < 90 }
        let preferred = Self.preferredUsageStatus(statuses, now: now)
        var value = preferred ?? AgentStatus()
        if let accounts = Self.mergeAccounts(statuses, now: now, includesLocalLast: true,
                                             localEmailHints: localEmailHints[provider] ?? [:]),
           let first = accounts.first {
            value.accounts = accounts
            value.quota = first.usage
        }
        value.tokensToday = sortedModels.reduce(0) { $0 + $1.tokens }
        value.modelUsageToday = sortedModels
        if online.contains(where: { $0.1.state == "working" }) { value.state = "working" }
        else if !online.isEmpty { value.state = "idle" }
        else { value.state = "offline" }
        value.needsInput = online.contains { $0.1.needsInput }
        value.primary = value.primary.discardingIfExpired(at: now)
        value.weekly = value.weekly.discardingIfExpired(at: now)
        return value
    }

    static func quotaObservations(_ provider: String, from live: [ClusterLiveStatus])
        -> [(Date, AgentStatus)] {
        live.compactMap { node in
            let input: AgentStatus?
            switch provider {
            case "claude": input = node.claude
            case "codex": input = node.codex
            case "grok": input = node.grok
            default: input = node.gemini // Legacy peers may not report Gemini.
            }
            guard var status = input else { return nil }
            if status.accounts?.isEmpty != false, status.quota.hasWindows {
                // Never collapse unattributed values just because they came
                // from the same provider or two Macs share a display name.
                status.accounts = [QuotaIdentity.node(node.nodeID, name: node.nodeName, usage: status.quota)]
            } else {
                let source = QuotaIdentity.nodeLabel(node.nodeID, name: node.nodeName)
                let nodeAccountID = "node-" + QuotaIdentity.fingerprint([node.nodeID])
                status.accounts = status.accounts?.map {
                    if $0.unidentified == true {
                        let label = $0.id == nodeAccountID ? $0.label : source
                        return QuotaAccount(id: nodeAccountID, label: label, usage: $0.usage,
                                            unidentified: true, sourceNode: source, email: nil)
                    }
                    var row = $0
                    row.sourceNode = source
                    return row
                }
            }
            return (node.observedAt, status)
        }
    }

    /// Called separately for each provider. Keep local configuration order (the local
    /// status is appended last), then deterministic order for remote-only accounts.
    static func mergeAccounts(_ statuses: [(Date, AgentStatus)], now: Date,
                              includesLocalLast: Bool = false,
                              localEmailHints: [String: String] = [:]) -> [QuotaAccount]? {
        var candidates: [String: [(date: Date, isLocal: Bool, account: QuotaAccount)]] = [:]
        let lastIndex = statuses.count - 1
        for (index, entry) in statuses.enumerated() {
            let (date, status) = entry
            let isLocal = includesLocalLast && index == lastIndex
            for account in status.accounts ?? [] where QuotaAccount.valid(id: account.id, label: account.label) {
                candidates[account.id, default: []].append((date, isLocal, account.current(at: now)))
            }
        }
        guard !candidates.isEmpty else { return nil }
        let local = statuses.last?.1.accounts?.map(\.id) ?? []
        let ids = local + candidates.keys.filter { !local.contains($0) }.sorted()
        var merged = ids.prefix(32).compactMap { id -> QuotaAccount? in
            guard let allRows = candidates[id] else { return nil }
            let identifiedRows = allRows.filter { $0.account.unidentified != true }
            let rows = identifiedRows.isEmpty ? allRows : identifiedRows
            guard let status = preferredUsageStatus(rows.map { ($0.date, $0.account.status) },
                                                    now: now, errorFreeTolerance: 0) else { return nil }
            // Carry the name of the node that supplied the chosen observation,
            // preserving the newest observation time and deterministic tie-breaking.
            var chosen = rows.filter { $0.account.status.quota.ignoringPlan() == status.quota.ignoringPlan() }
                .sorted { lhs, rhs in
                    let lhsTime = lhs.account.usage.fetchedAt ?? lhs.date
                    let rhsTime = rhs.account.usage.fetchedAt ?? rhs.date
                    if lhsTime != rhsTime { return lhsTime > rhsTime }
                    if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
                    let lhsNode = lhs.account.sourceNode ?? ""
                    let rhsNode = rhs.account.sourceNode ?? ""
                    if lhsNode != rhsNode { return lhsNode < rhsNode }
                    switch (lhs.account.email, rhs.account.email) {
                    case let (l?, r?) where l != r: return l < r
                    case (.some, .none): return true
                    case (.none, .some): return false
                    default: break
                    }
                    switch (lhs.account.plan, rhs.account.plan) {
                    case let (l?, r?) where l != r: return l < r
                    case (.some, .none): return true
                    case (.none, .some): return false
                    default: break
                    }
                    return lhs.account.label < rhs.account.label
                }
                .first?.account
            if chosen?.unidentified == true {
                chosen?.email = nil
                chosen?.plan = nil
                chosen?.usage.plan = nil
            } else {
                if chosen?.email == nil {
                    let emailRows = rows.filter { $0.account.unidentified != true && $0.account.email != nil }
                    if let localEmail = emailRows.first(where: \.isLocal)?.account.email {
                        chosen?.email = localEmail
                    } else {
                        chosen?.email = emailRows.max { lhs, rhs in
                            let lhsTime = lhs.account.usage.fetchedAt ?? lhs.date
                            let rhsTime = rhs.account.usage.fetchedAt ?? rhs.date
                            if lhsTime != rhsTime { return lhsTime < rhsTime }
                            let lhsNode = lhs.account.sourceNode ?? ""
                            let rhsNode = rhs.account.sourceNode ?? ""
                            if lhsNode != rhsNode { return lhsNode > rhsNode }
                            return (lhs.account.email ?? "") > (rhs.account.email ?? "")
                        }?.account.email
                    }
                }
                if chosen?.email == nil, let hint = localEmailHints[id].flatMap(AccountCrypto.normalizedEmail) {
                    chosen?.email = hint
                }
                let currentPlan = UsagePlan.normalize(chosen?.plan) ?? UsagePlan.normalize(chosen?.usage.plan)
                if let currentPlan {
                    chosen?.plan = currentPlan
                    chosen?.usage.plan = currentPlan
                } else {
                    let planRows = rows.compactMap { row -> (date: Date, isLocal: Bool, account: QuotaAccount, plan: String)? in
                        guard row.account.unidentified != true,
                              let plan = UsagePlan.normalize(row.account.plan) ?? UsagePlan.normalize(row.account.usage.plan) else {
                            return nil
                        }
                        return (row.date, row.isLocal, row.account, plan)
                    }
                    let inheritedPlan: String?
                    if let localPlan = planRows.first(where: \.isLocal)?.plan {
                        inheritedPlan = localPlan
                    } else {
                        inheritedPlan = planRows.max { lhs, rhs in
                            let lhsTime = lhs.account.usage.fetchedAt ?? lhs.date
                            let rhsTime = rhs.account.usage.fetchedAt ?? rhs.date
                            if lhsTime != rhsTime { return lhsTime < rhsTime }
                            let lhsNode = lhs.account.sourceNode ?? ""
                            let rhsNode = rhs.account.sourceNode ?? ""
                            if lhsNode != rhsNode { return lhsNode > rhsNode }
                            return lhs.plan > rhs.plan
                        }?.plan
                    }
                    if let inheritedPlan {
                        chosen?.plan = inheritedPlan
                        chosen?.usage.plan = inheritedPlan
                    }
                }
                if chosen?.usage.primaryIsFiveHour == nil {
                    let windowRows = rows.filter {
                        $0.account.unidentified != true && $0.account.usage.primaryIsFiveHour != nil
                    }
                    if let localFlag = windowRows.first(where: \.isLocal)?.account.usage.primaryIsFiveHour {
                        chosen?.usage.primaryIsFiveHour = localFlag
                    } else {
                        chosen?.usage.primaryIsFiveHour = windowRows.max { lhs, rhs in
                            let lhsTime = lhs.account.usage.fetchedAt ?? lhs.date
                            let rhsTime = rhs.account.usage.fetchedAt ?? rhs.date
                            if lhsTime != rhsTime { return lhsTime < rhsTime }
                            let lhsNode = lhs.account.sourceNode ?? ""
                            let rhsNode = rhs.account.sourceNode ?? ""
                            if lhsNode != rhsNode { return lhsNode > rhsNode }
                            let lhsFlag = lhs.account.usage.primaryIsFiveHour == true ? 1 : 0
                            let rhsFlag = rhs.account.usage.primaryIsFiveHour == true ? 1 : 0
                            return lhsFlag > rhsFlag
                        }?.account.usage.primaryIsFiveHour
                    }
                }
                // An older peer can supply fresher usage but only a generic label.
                if let labeled = rows.first(where: { $0.account.geminiProduct != nil }) {
                    chosen?.label = labeled.account.label
                }
            }
            return chosen
        }
        // A CLI-only Mac can learn about the primary Antigravity pool from a peer.
        if merged.first?.geminiProduct == "Gemini CLI",
           let index = merged.firstIndex(where: { $0.geminiProduct == "Antigravity" && $0.usage.hasWindows }) {
            let primary = merged.remove(at: index)
            merged.insert(primary, at: 0)
        }
        return merged
    }

    static func preferredUsageStatus(_ statuses: [(Date, AgentStatus)], now: Date,
                                     errorFreeTolerance: TimeInterval = 10 * 60) -> AgentStatus? {
        let normalized = statuses.map { candidate -> (Date, AgentStatus) in
            var value = candidate.1
            value.primary = value.primary.discardingIfExpired(at: now)
            value.weekly = value.weekly.discardingIfExpired(at: now)
            // 模型级限额也要按此刻重算倒计时：远端节点的剩余分钟是它同步那一刻算的，
            // 不刷新就会随每次快照往后漂，过期的那条也会一直挂着。
            value.scopedLimits = value.scopedLimits
                .map { $0.discardingIfExpired(at: now) }
                .filter { $0.window.percent != nil }
            return (candidate.0, value)
        }
        let withUsage = normalized.filter {
            $0.1.quota.hasWindows
        }
        let candidates = withUsage.isEmpty ? normalized : withUsage
        guard let newest = candidates.map({ $0.1.usageFetchedAt ?? $0.0 }).max() else {
            return nil
        }
        let recent = candidates.filter {
            newest.timeIntervalSince($0.1.usageFetchedAt ?? $0.0) <= errorFreeTolerance
        }
        let errorFree = recent.filter { $0.1.error == nil }
        let preferred = errorFree.isEmpty ? recent : errorFree
        return preferred.max {
            ($0.1.usageFetchedAt ?? $0.0) < ($1.1.usageFetchedAt ?? $1.0)
        }?.1
    }


    private static func resolvedTimeZone(_ identifier: String?) -> String {
        (identifier.flatMap(TimeZone.init(identifier:)) ?? .current).identifier
    }

    private func refreshPublishedState() {
        let records = store.clusterNodes()
        if Thread.isMainThread {
            nodes = records
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.nodes = records
            }
        }
    }

}
