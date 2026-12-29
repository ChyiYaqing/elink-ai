import Foundation

/// 退出后仅保留账户标识，用来区分同一账户重登、换号和重置密钥。
enum CloudIdentity: Codable, Equatable {
    struct Owner: Codable, Equatable {
        let email: String
        let keyDigest: Data
    }

    case active(CloudSession)
    case expired(Owner)
    case signedOut(Owner)

    var session: CloudSession? {
        if case let .active(session) = self { return session }
        return nil
    }

    var owner: Owner {
        switch self {
        case .active(let session):
            return Owner(email: session.email, keyDigest: ClusterCrypto.sha256(Data(session.secret.accountKey.utf8)))
        case .expired(let owner), .signedOut(let owner): return owner
        }
    }
}

final class CloudAccount: ObservableObject {
    @Published private(set) var identity: CloudIdentity?
    @Published private(set) var busy = false
    @Published private(set) var syncing = false
    @Published private(set) var lastSync: Date?
    @Published private(set) var sessionSyncEnabled = false
    @Published private(set) var sessionSyncWarning: String?
    @Published private(set) var historySyncEnabled = false
    @Published private(set) var historySyncWarning: String?
    @Published private(set) var serverSyncEnabled = false
    @Published private(set) var syncErrorMessage: String?
    @Published private(set) var accountErrorMessage: String?
    @Published private(set) var devices: [CloudDevice] = []
    @Published private var resendDeadlines: [String: ContinuousClock.Instant] = [:]

    var errorMessage: String? { accountErrorMessage ?? syncErrorMessage }
    var lastErrorWasSync: Bool { accountErrorMessage == nil && syncErrorMessage != nil }
    var email: String? { identity?.owner.email }
    var signedIn: Bool { identity?.session != nil }
    var needsLogin: Bool {
        if case .expired = identity { return true }
        return false
    }

    static let syncInterval: TimeInterval = 30
    /// 会话有新内容或正打开界面时，最快隔多久同步一次。
    static let liveInterval: TimeInterval = 5
    // 首次扫描返回前不写槽位。空数组表示本机已没有可同步的会话。
    var localSessions: [AgentSession]?
    private(set) var remoteSessions: [ClusterSessionSnapshot] = []

    let deviceID: String
    private let deviceName: String
    private let store: UsageStore
    private let api: CloudAPI
    weak var manager: ClusterManager?
    private var periodic: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var syncRequested = false
    private var manualRequested = false
    private var inFlight = false
    private var lastAttempt = Date.distantPast
    private let historyTransfer = HistorySync.Transfer()
    private var accountOperationID = 0

    init(store: UsageStore, credentials: ClusterCredentials, api: CloudAPI) {
        self.store = store
        self.api = api
        identity = credentials.cloud
        sessionSyncEnabled = credentials.cloud?.session != nil && store.cloudSessionSyncEnabled
        historySyncEnabled = credentials.cloud?.session != nil && store.cloudHistorySyncEnabled
        serverSyncEnabled = credentials.cloud?.session != nil && store.cloudServerSyncEnabled
        deviceID = credentials.nodeID
        deviceName = String(credentials.nodeName.unicodeScalars.prefix(64))
        if sessionSyncEnabled { remoteSessions = store.cloudSessions() }
    }

    deinit {
        periodic?.cancel()
        pending?.cancel()
    }

    @MainActor
    func start() {
        guard signedIn, periodic == nil else { return }
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                await self?.syncNow()
                do { try await Task.sleep(nanoseconds: UInt64(Self.syncInterval * 1_000_000_000)) }
                catch { return }
            }
        }
    }

    @MainActor
    func usageChanged(quiet: Bool = false) {
        guard signedIn, pending == nil else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) }
            catch { return }
            self?.pending = nil
            await self?.syncNow(quiet: quiet)
        }
    }

    /// 本机会话有新内容。聊天时会频繁发生，所以限频，也不显示“同步中”。
    @MainActor
    func sessionsChanged() {
        guard sessionSyncEnabled || historySyncEnabled, signedIn, pending == nil else { return }
        let wait = max(2, Self.liveInterval + lastAttempt.timeIntervalSinceNow)
        pending = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            catch { return }
            self?.pending = nil
            await self?.syncNow(quiet: true)
        }
    }

    /// 界面打开时更快取回其他设备的会话。出错后交给 30 秒一次的定时同步重试。
    @MainActor
    func refreshIfStale() {
        guard sessionSyncEnabled || historySyncEnabled, signedIn, !inFlight, syncErrorMessage == nil,
              -lastAttempt.timeIntervalSinceNow >= Self.liveInterval else { return }
        Task { [weak self] in await self?.syncNow(quiet: true) }
    }

    @MainActor
    private func transition(to next: CloudIdentity) throws {
        guard let manager else { throw CloudAPIError.unavailable }
        try manager.setCloudIdentity(next)
        remoteSessions = []
        localSessions = nil
        identity = next
        historySyncEnabled = signedIn && store.cloudHistorySyncEnabled
        serverSyncEnabled = signedIn && store.cloudServerSyncEnabled
        historySyncWarning = nil
        sessionSyncEnabled = signedIn && store.cloudSessionSyncEnabled
        sessionSyncWarning = nil
        devices = []
        lastSync = nil
        syncErrorMessage = nil
        accountErrorMessage = nil
        if !signedIn {
            pending?.cancel()
            pending = nil
            periodic?.cancel()
            periodic = nil
            syncRequested = false
        }
    }

    @MainActor
    private func setError(_ message: String?, sync: Bool = false) {
        if sync {
            syncErrorMessage = message
        } else {
            accountErrorMessage = message
        }
    }

    @MainActor
    private func handle(_ error: Error, sync: Bool = false) {
        if error as? CloudAPIError == .unauthorized, let owner = identity?.owner {
            do { try transition(to: .expired(owner)) }
            catch { setError(error.localizedDescription, sync: sync); return }
        }
        setError(error.localizedDescription, sync: sync)
    }

    @MainActor
    private func checkIdentity(sync: Bool = false) -> Bool {
        guard store.hasCurrentSyncIdentity() else {
            setError(tr("另一进程已更改同步账户，请重新启动 Elink。",
                        "Another process changed the sync account. Restart Elink."), sync: sync)
            devices = []
            remoteSessions = []
            return false
        }
        return true
    }

    @MainActor
    private func perform(refreshingDevices: Bool = false, _ operation: () async throws -> Void) async -> Bool {
        guard !busy, checkIdentity() else { return false }
        // 手动刷新、移除设备或退出后，不再采用更早的后台设备列表。
        accountOperationID += 1
        busy = true
        defer { busy = false }
        accountErrorMessage = nil
        do {
            try await operation()
            return true
        } catch {
            if !refreshingDevices || syncErrorMessage == nil || error as? CloudAPIError == .unauthorized {
                handle(error)
            }
            return false
        }
    }

    func resendDeadline(for email: String) -> ContinuousClock.Instant? {
        AccountCrypto.normalizedEmail(email).flatMap { resendDeadlines[$0] }
    }

    func resendSeconds(for email: String, at now: ContinuousClock.Instant = .now) -> Int {
        guard let deadline = resendDeadline(for: email), now < deadline else { return 0 }
        let remaining = now.duration(to: deadline).components
        return Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0)
    }

    @MainActor @discardableResult
    func sendCode(email: String) async -> Bool {
        guard !signedIn, resendSeconds(for: email) == 0 else { return false }
        return await perform {
            try await api.sendCode(email: email)
            guard let address = AccountCrypto.normalizedEmail(email) else { return }
            let now = ContinuousClock.now
            resendDeadlines = resendDeadlines.filter { $0.value > now }
            resendDeadlines[address] = now + .seconds(60)
        }
    }

    @MainActor @discardableResult
    func authenticate(email: String, password: String, code: String?) async -> Bool {
        guard !signedIn else { return false }
        let success = await perform {
            let session = try await api.authenticate(email: email, password: password, code: code,
                                                     deviceID: deviceID, deviceName: deviceName)
            try transition(to: .active(session))
        }
        if success {
            start()
            await refreshDevices()
        }
        return success && signedIn
    }

    @MainActor @discardableResult
    func refreshDevices() async -> Bool {
        guard let session = identity?.session else { return false }
        return await perform(refreshingDevices: true) { try await loadDevices(for: session) }
    }

    @MainActor
    private func loadDevices(for session: CloudSession) async throws {
        let operation = accountOperationID
        let result: Result<[CloudDevice], Error>
        do { result = .success(try await api.devices(token: session.token)) }
        catch { result = .failure(error) }
        guard operation == accountOperationID, identity?.session == session, checkIdentity() else { return }
        devices = try result.get()
    }

    @MainActor @discardableResult
    func removeDevice(id: String) async -> Bool {
        guard id != deviceID, let session = identity?.session else { return false }
        return await perform {
            try await api.removeDevice(id: id, token: session.token)
            devices.removeAll { $0.id == id }
        }
    }

    @MainActor @discardableResult
    func logout() async -> Bool {
        guard let session = identity?.session, let owner = identity?.owner else { return false }
        return await perform {
            do { try await api.removeDevice(id: deviceID, token: session.token) }
            catch CloudAPIError.unauthorized {}
            try transition(to: .signedOut(owner))
        }
    }

    @MainActor
    func setSessionSyncEnabled(_ enabled: Bool) {
        guard signedIn, enabled != sessionSyncEnabled, checkIdentity() else { return }
        do {
            try store.setCloudSessionSyncEnabled(enabled)
            localSessions = nil
            remoteSessions = []
            sessionSyncWarning = nil
            sessionSyncEnabled = enabled
            usageChanged()
        } catch {
            handle(error)
        }
    }

    @MainActor
    func setHistorySyncEnabled(_ enabled: Bool) {
        guard signedIn, enabled != historySyncEnabled, checkIdentity() else { return }
        do {
            try store.setCloudHistorySyncEnabled(enabled)
            historySyncEnabled = enabled
            historySyncWarning = nil
            usageChanged()
        } catch {
            handle(error)
        }
    }

    @MainActor
    func setServerSyncEnabled(_ enabled: Bool) {
        guard let session = identity?.session, enabled != serverSyncEnabled, checkIdentity() else { return }
        do {
            try store.setCloudServerSyncEnabled(enabled, owner: SSHServerSync.owner(of: session))
            serverSyncEnabled = enabled
            usageChanged()
        } catch {
            handle(error)
        }
    }

    /// 在本机新增、修改或删除了服务器
    @MainActor
    func serversChanged() {
        if serverSyncEnabled { usageChanged(quiet: true) }
    }

    @MainActor @discardableResult
    func syncNow(quiet: Bool = false) async -> Bool {
        guard let session = identity?.session, let manager, checkIdentity(sync: true) else { return false }
        if !quiet { syncing = true }
        guard !inFlight else {
            syncRequested = true
            if !quiet { manualRequested = true }
            return false
        }
        inFlight = true
        lastAttempt = Date()
        let epoch = store.clusterDataEpoch()
        defer {
            inFlight = false
            if syncing { syncing = false }
            if syncRequested {
                syncRequested = false
                let quiet = !manualRequested
                manualRequested = false
                usageChanged(quiet: quiet)
            }
        }
        do {
            let live = await manager.cloudLiveStatus()
            let updates = try await CloudSync(store: store, api: api, historyTransfer: historyTransfer).run(
                session: session, epoch: epoch, live: live, sessions: localSessions)
            guard identity?.session == session, store.clusterDataEpoch() == epoch,
                  checkIdentity(sync: true) else { return false }
            remoteSessions = sessionSyncEnabled ? store.cloudSessions() : []
            manager.acceptCloudUpdates(updates.live)
            sessionSyncWarning = updates.sessionQuotaExceeded
                ? tr("云空间不足，Agent 会话未同步。用量和在线状态已同步。",
                     "Cloud storage is full. Usage and live status synced, but Agent sessions didn’t.")
                : nil
            if updates.historyRequested && !updates.historySupported {
                historySyncWarning = tr("云服务暂不支持对话历史同步", "The cloud service does not yet support conversation history sync.")
            } else if historySyncEnabled && updates.historyQuotaExceeded {
                historySyncWarning = tr("对话历史云空间不足，上传暂停一小时。",
                                        "Conversation history storage is full. Uploads pause for one hour.")
            } else {
                historySyncWarning = nil
            }
            if updates.historyMore { usageChanged(quiet: true) }
            lastSync = Date()
            setError(nil, sync: true)
        } catch {
            if identity?.session == session, store.clusterDataEpoch() == epoch, !(error is CancellationError) {
                remoteSessions = sessionSyncEnabled ? store.cloudSessions() : []
                manager.restoreCloudUpdates()
                handle(error, sync: true)
            }
            return false
        }

        // 设备列表暂时不可用时保留上次结果，不回滚已经完成的用量同步。频繁的安静同步不查设备，免得被慢请求拖住。
        guard !quiet, !busy else { return true }
        do { try await loadDevices(for: session) }
        catch {
            if error as? CloudAPIError == .unauthorized {
                handle(error, sync: true)
                return false
            }
        }
        return identity?.session == session && checkIdentity(sync: true)
    }
}
