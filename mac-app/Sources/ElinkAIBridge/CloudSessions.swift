import Foundation

/// 只复制列表与详情需要的值。子代理独占一个槽位，父子关系用本机扫描后的根会话标识。
struct SyncedSession: Codable {
    let id: String
    let parentID: String?
    let kind: AgentKind
    let isAntigravity: Bool
    let title: String
    let snippet: String
    let model: String
    let prompt: String
    let lastModified: Date
    let lastActivity: Date?
    let isLive: Bool
    let projectDirectory: String?
    let nickname: String?
    let metrics: SessionMetrics
    let tokensPerSecond: Double?
    /// 存原始字符串：旧版本遇到将来新增的状态时当作没有记录，而不是整条解码失败
    let turn: String?
    /// 旧版本遇到不认识的 `kind` 会让整次同步失败，所以 Grok 另用这个字段标明，`kind` 仍填旧版本认识的值
    let isGrok: Bool?
    /// 对话归档里的会话编号。旧版本没有这个字段，接收端再从路径推
    let sessionID: String?
    var transcript: [TranscriptEntry] = []

    init(_ session: AgentSession, parentID: String?) {
        id = Self.identifier(session.id)
        self.parentID = parentID.map(Self.identifier)
        kind = session.kind == .grok ? .gemini : session.kind
        isGrok = session.kind == .grok ? true : nil
        // 编号来自日志，过长的不传，免得挤占正文
        sessionID = session.historyKey(localID: "").map(\.sessionID).flatMap { $0.utf8.count <= 256 ? $0 : nil }
        isAntigravity = session.isAntigravity
        title = String(session.title.unicodeScalars.prefix(128))
        snippet = String(session.snippet.unicodeScalars.prefix(256))
        model = String(session.model.unicodeScalars.prefix(96))
        prompt = String(session.prompt.unicodeScalars.prefix(640))
        lastModified = session.lastModified
        lastActivity = session.lastActivity
        isLive = session.isLive
        projectDirectory = session.projectDirectory.map { String($0.unicodeScalars.prefix(512)) }
        nickname = session.nickname.map { String($0.unicodeScalars.prefix(96)) }
        metrics = session.metrics
        tokensPerSecond = session.tokensPerSecond
        turn = session.turn?.rawValue
    }

    fileprivate static func identifier(_ value: String) -> String {
        value.utf8.count <= 256 ? value : ClusterCrypto.sha256(Data(value.utf8)).base64EncodedString()
    }
}

struct ClusterSessionSnapshot: Codable {
    static let slotCount = 12
    static let sealedLimit = 32 * 1024
    static let history: TimeInterval = 24 * 3600
    static let freshness = 3 * CloudAccount.syncInterval

    let nodeID: String
    let nodeName: String
    let slot: Int
    var observedAt: Date
    var session: SyncedSession?

    struct SlotState: Codable, Equatable {
        enum Content: Codable, Equatable {
            case unknown
            case confirmedEmpty
            case published(key: Data, hash: Data)
        }

        let content: Content
        let revision: Int64
    }

    private struct Candidate {
        let session: AgentSession
        let parent: String?
        var activity: Date { session.lastActivity ?? session.lastModified }
        var key: Data { ClusterCrypto.sha256(Data(session.id.utf8)) }
    }

    /// 排名决定入选，已入选的会话尽量留在原槽位，避免一条新消息触发整组重传。
    static func slots(_ roots: [AgentSession], live: ClusterLiveStatus, previous: [Int: SlotState])
        throws -> [(snapshot: Self, ack: SlotState)] {
        var candidates: [Candidate] = []
        for root in roots where !root.isRemote {
            candidates.append(Candidate(session: root, parent: nil))
            for child in root.children where !child.isRemote {
                candidates.append(Candidate(session: child, parent: root.id))
            }
        }
        let cutoff = live.observedAt.addingTimeInterval(-history)
        candidates.removeAll { !$0.session.isLive && $0.activity < cutoff }
        candidates.sort { a, b in
            if a.session.isLive != b.session.isLive { return a.session.isLive }
            if a.session.needsYou != b.session.needsYou { return a.session.needsYou }
            return a.activity == b.activity ? a.session.id < b.session.id : a.activity > b.activity
        }
        var assigned: [Int: Candidate] = [:]
        var new: [Candidate] = []
        for item in candidates.prefix(slotCount) {
            let key = item.key
            if let slot = previous.first(where: {
                if case .published(key, _) = $0.value.content { return true }
                return false
            })?.key {
                assigned[slot] = item
            } else {
                new.append(item)
            }
        }
        let indices = 0..<slotCount
        for (slot, item) in zip(indices.filter { assigned[$0] == nil }, new) { assigned[slot] = item }

        guard let millis = Int64(exactly: (live.observedAt.timeIntervalSince1970 * 1000).rounded()),
              millis > 0 else { throw CloudAPIError.invalidResponse }
        return try indices.map { slot in
            let item = assigned[slot]
            let value = item.map { SyncedSession($0.session, parentID: $0.parent) }
            // 哈希不含本轮时间，给真实时间戳预留空间，避免编码长度变化影响裁剪。
            var snapshot = Self(nodeID: live.nodeID, nodeName: live.nodeName, slot: slot,
                                observedAt: Date(timeIntervalSince1970: 0), session: value)
            if let item { try snapshot.appendTail(item.session.transcript) }
            let content: SlotState.Content
            if let item {
                let hash = ClusterCrypto.sha256(try ClusterCrypto.encoder.encode(snapshot))
                content = .published(key: item.key, hash: hash)
            } else {
                content = .confirmedEmpty
            }
            let revision: Int64
            if let old = previous[slot] {
                revision = old.content == content ? old.revision : max(millis, old.revision + 1)
            } else {
                revision = millis
            }
            snapshot.observedAt = Date(timeIntervalSince1970: Double(revision) / 1000)
            return (snapshot, SlotState(content: content, revision: revision))
        }
    }

    /// 先算空数组的信封大小，逐条扣除实际 JSON 字节（含转义和逗号），最后还原时间正序。
    private mutating func appendTail(_ transcript: [TranscriptEntry]) throws {
        let envelope = try ClusterCrypto.encoder.encode(CloudSync.Payload.session(snapshot: self))
        var budget = Self.sealedLimit - 28 - 32 - envelope.count
        var tail: [TranscriptEntry] = []
        for entry in transcript.reversed() {
            let row = TranscriptEntry(id: SyncedSession.identifier(entry.id), role: entry.role,
                                      title: String(entry.title.unicodeScalars.prefix(96)),
                                      text: String(entry.text.unicodeScalars.prefix(2048)))
            budget -= try ClusterCrypto.encoder.encode(row).count + 1
            guard budget >= 0 else { break }
            tail.append(row)
        }
        session?.transcript = tail.reversed()
    }

    var revision: Int64? { Int64(exactly: (observedAt.timeIntervalSince1970 * 1000).rounded()) }

    /// 同路径可以出现在多台设备上。跨设备的选择、展开和父子匹配均使用带节点的标识。
    static func roots(_ snapshots: [Self], now: Date = Date()) -> [AgentSession] {
        var sessions: [String: AgentSession] = [:]
        for snapshot in snapshots.sorted(by: { $0.observedAt < $1.observedAt }) {
            guard let value = snapshot.session else { continue }
            let prefix = "cloud:\(snapshot.nodeID)\0"
            let age = now.timeIntervalSince(snapshot.observedAt)
            let live = value.isLive && abs(age) <= freshness
            let activity = value.lastActivity ?? value.lastModified
            guard (value.isLive && age <= history) || now.timeIntervalSince(activity) <= history else { continue }
            let id = prefix + value.id
            var session = AgentSession(
                id: id, kind: value.isGrok == true ? .grok : value.kind, title: value.title, snippet: value.snippet, model: value.model,
                lastModified: value.lastModified, prompt: value.prompt, transcript: value.transcript,
                parentID: value.parentID.map { prefix + $0 }, nickname: value.nickname, isLive: live,
                lastActivity: value.lastActivity, tokensPerSecond: value.tokensPerSecond, metrics: value.metrics,
                projectDirectory: value.projectDirectory, isAntigravity: value.isAntigravity,
                remoteDevice: QuotaIdentity.nodeLabel(snapshot.nodeID, name: snapshot.nodeName))
            session.threadID = value.sessionID ?? ""
            session.turn = value.turn.flatMap(SessionTurn.init)
            sessions[id] = session
        }
        let ordered = sessions.values.sorted(by: AgentSession.listOrder)
        var children: [String: [AgentSession]] = [:]
        var roots: [AgentSession] = []
        for session in ordered {
            if let parent = session.parentID, let root = sessions[parent], root.parentID == nil {
                children[parent, default: []].append(session)
            } else {
                roots.append(session)
            }
        }
        for index in roots.indices { roots[index].children = children[roots[index].id] ?? [] }
        return roots
    }
}
