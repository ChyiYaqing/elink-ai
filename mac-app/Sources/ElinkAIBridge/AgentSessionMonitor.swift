import Foundation

final class AgentSessionMonitor {
    private static let enabledKey = "elink_agent_sessions_enabled"

    static var isEnabled: Bool {
        get { enabled(in: .standard) }
        set { setEnabled(newValue, in: .standard) }
    }

    static func enabled(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: enabledKey) == nil ? true : defaults.bool(forKey: enabledKey)
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults) {
        defaults.set(enabled, forKey: enabledKey)
    }

    private let discovery = ProcessDiscovery()
    private let scanner = SessionScanner()
    private let inspectSession: ((AgentSession) -> SessionInspection)?
    private var tracker = LivenessTracker()
    private let queue = DispatchQueue(label: "ai.elink.agent-sessions", qos: .utility)
    /// 独立的详情解析队列：打开长会话时绝不阻塞 3 秒一次的存活轮询。
    private let inspectionQueue = DispatchQueue(label: "ai.elink.agent-session-inspect", qos: .userInitiated)
    private let inspectLock = NSLock()
    private var inspectGeneration: UInt64 = 0
    private struct ConsumerInspectionState {
        // 窗口隐藏后立即恢复时会复用 consumer，旧任务不能接管新请求。
        let id = UUID()
        var sessionID: String
        var switchGeneration: UInt64 = 1
        var running = false
        var pending: (session: AgentSession, completion: (SessionInspection) -> Void)?
    }
    private var consumerStates: [AnyHashable: ConsumerInspectionState] = [:]

    init(inspectSession: ((AgentSession) -> SessionInspection)? = nil) {
        self.inspectSession = inspectSession
    }

    var includeCloudHistory = false

    func poll(completion: @escaping ([AgentSession]) -> Void) {
        queue.async { [weak self, includeCloudHistory] in
            guard let self else { return }
            self.scanner.recentInterval = includeCloudHistory ? ClusterSessionSnapshot.history : 6 * 3600
            let snapshots = self.discovery.liveTranscripts()
            let tracked = self.tracker.update(snapshots: snapshots)
            var sessions = self.scanner.scan(live: tracked.live,
                                             claudeCwdCounts: tracked.claudeCwdCounts,
                                             geminiCwdCounts: tracked.geminiCwdCounts,
                                             antigravityLive: tracked.antigravityCount,
                                             claudeSessions: tracked.claudeSessions,
                                             grokSessions: tracked.grokSessions)
            for index in sessions.indices {
                sessions[index].resolveDirectory(from: snapshots)
                sessions[index].resolveProcess(from: snapshots)
            }
            DispatchQueue.main.async { [sessions] in completion(sessions) }
        }
    }

    func inspect(session: AgentSession, consumer: AnyHashable = "default",
                 completion: @escaping (SessionInspection) -> Void) {
        guard !session.isRemote else { return }
        inspectLock.withLock {
            var state = consumerStates[consumer] ?? ConsumerInspectionState(sessionID: session.id)
            // 同会话刷新只合并下一次请求，不能让正在解析的快照失效。
            if state.sessionID != session.id {
                state.sessionID = session.id
                state.switchGeneration &+= 1
            }
            state.pending = (session, completion)
            let running = state.running
            state.running = true
            consumerStates[consumer] = state
            guard !running else { return }
            let clearGen = inspectGeneration
            let stateID = state.id
            inspectionQueue.async { [weak self] in
                self?.runInspections(for: consumer, stateID: stateID, clearGen: clearGen)
            }
        }
    }

    private func runInspections(for consumer: AnyHashable, stateID: UUID, clearGen: UInt64) {
        func next() -> (AgentSession, (SessionInspection) -> Void, UInt64)? {
            inspectLock.withLock {
                guard inspectGeneration == clearGen, let state = consumerStates[consumer],
                      state.id == stateID else { return nil }
                guard let pending = state.pending else {
                    consumerStates[consumer]?.running = false
                    return nil
                }
                consumerStates[consumer]?.pending = nil
                return (pending.session, pending.completion, state.switchGeneration)
            }
        }
        let isCurrent = { [weak self] (generation: UInt64) in
            guard let self else { return false }
            return self.inspectLock.withLock {
                self.inspectGeneration == clearGen && self.consumerStates[consumer]?.id == stateID
                    && self.consumerStates[consumer]?.switchGeneration == generation
            }
        }
        guard let (session, completion, generation) = next() else { return }
        let result = inspectSession?(session) ?? scanner.inspect(session: session)
        if isCurrent(generation) {
            DispatchQueue.main.async {
                guard isCurrent(generation) else { return }
                completion(result)
            }
        }
        inspectLock.withLock {
            guard inspectGeneration == clearGen, consumerStates[consumer]?.id == stateID else { return }
            guard consumerStates[consumer]?.pending != nil else {
                consumerStates[consumer]?.running = false
                return
            }
            // 合并后的刷新排到队尾，让其他窗口先解析。
            inspectionQueue.async { [weak self] in
                self?.runInspections(for: consumer, stateID: stateID, clearGen: clearGen)
            }
        }
    }

    func cancelInspection(for consumer: AnyHashable) {
        inspectLock.withLock { consumerStates[consumer] = nil }
    }

    func clearInspectionCache() {
        inspectLock.withLock {
            inspectGeneration &+= 1
            consumerStates.removeAll()
            inspectionQueue.async { [weak self] in self?.scanner.clearInspectionCache() }
        }
    }

    /// 面板关闭时调用，避免重开时用陈旧的 miss 计数闪现过期存活状态。
    func reset() {
        clearInspectionCache()
        queue.async { [weak self] in self?.tracker.reset() }
    }
}
