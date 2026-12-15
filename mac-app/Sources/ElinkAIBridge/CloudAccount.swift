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
    @Published private(set) var errorMessage: String?
    @Published private(set) var devices: [CloudDevice] = []
    @Published private var resendDeadlines: [String: ContinuousClock.Instant] = [:]

    var email: String? { identity?.owner.email }
    var signedIn: Bool { identity?.session != nil }
    var needsLogin: Bool {
        if case .expired = identity { return true }
        return false
    }

    let deviceID: String
    private let deviceName: String
    private let store: UsageStore
    private let api: CloudAPI
    weak var manager: ClusterManager?
    private var periodic: Task<Void, Never>?
    private var pending: Task<Void, Never>?
    private var syncRequested = false

    init(store: UsageStore, credentials: ClusterCredentials, api: CloudAPI) {
        self.store = store
        self.api = api
        identity = credentials.cloud
        deviceID = credentials.nodeID
        deviceName = String(credentials.nodeName.unicodeScalars.prefix(64))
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
                do { try await Task.sleep(nanoseconds: 30_000_000_000) }
                catch { return }
            }
        }
    }

    @MainActor
    func usageChanged() {
        guard signedIn, pending == nil else { return }
        pending = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) }
            catch { return }
            self?.pending = nil
            await self?.syncNow()
        }
    }

    @MainActor
    private func transition(to next: CloudIdentity) throws {
        guard let manager else { throw CloudAPIError.unavailable }
        try manager.setCloudIdentity(next)
        identity = next
        devices = []
        lastSync = nil
        errorMessage = nil
        if !signedIn {
            pending?.cancel()
            pending = nil
            periodic?.cancel()
            periodic = nil
            syncRequested = false
        }
    }

    @MainActor
    private func handle(_ error: Error) {
        if error as? CloudAPIError == .unauthorized, let owner = identity?.owner {
            do { try transition(to: .expired(owner)) }
            catch { errorMessage = error.localizedDescription; return }
        }
        errorMessage = error.localizedDescription
    }

    @MainActor
    private func checkIdentity() -> Bool {
        guard store.hasCurrentSyncIdentity() else {
            errorMessage = tr("另一进程已更改同步账户，请重新启动 Elink。", "Another process changed the sync account. Restart Elink.")
            devices = []
            return false
        }
        return true
    }

    @MainActor
    private func perform(_ operation: () async throws -> Void) async -> Bool {
        guard !busy, checkIdentity() else { return false }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            try await operation()
            return true
        } catch {
            handle(error)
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
        return await perform {
            let result = try await api.devices(token: session.token)
            guard identity?.session == session else { throw CloudAPIError.unauthorized }
            devices = result
        }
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

    @MainActor @discardableResult
    func syncNow() async -> Bool {
        guard let session = identity?.session, let manager, checkIdentity() else { return false }
        guard !syncing else {
            syncRequested = true
            return false
        }
        syncing = true
        let epoch = store.clusterDataEpoch()
        defer {
            syncing = false
            if syncRequested {
                syncRequested = false
                usageChanged()
            }
        }
        do {
            let live = await manager.cloudLiveStatus()
            let updates = try await CloudSync(store: store, api: api).run(session: session, epoch: epoch, live: live)
            guard identity?.session == session, checkIdentity() else { return false }
            manager.acceptCloudUpdates(updates)
            lastSync = Date()
            errorMessage = nil
            return true
        } catch {
            if identity?.session == session, !(error is CancellationError) {
                manager.restoreCloudUpdates()
                handle(error)
            }
            return false
        }
    }
}
