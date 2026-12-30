import Foundation

enum HistoryProvider: String, Hashable {
    case claude, codex, antigravity, gemini, grok
}

struct HistoryKey: Hashable {
    let nodeID: String
    let provider: HistoryProvider
    let sessionID: String

    var bindings: [HistorySQLite.Value] {
        [.text(nodeID), .text(provider.rawValue), .text(sessionID)]
    }
}

struct HistoryOrigin: Codable, Equatable {
    let nodeID: String
    let sessionID: String

    fileprivate func encode() throws -> String {
        // 编码两段 ID，设备或会话标识里的分隔符不会和归档格式冲突。
        let data = try JSONEncoder().encode([nodeID, sessionID])
        return String(decoding: data, as: UTF8.self)
    }

    init?(encoded: String?) {
        guard let encoded, let parts = try? JSONDecoder().decode([String].self, from: Data(encoded.utf8)),
              parts.count == 2 else { return nil }
        self.init(nodeID: parts[0], sessionID: parts[1])
    }

    init(nodeID: String, sessionID: String) {
        self.nodeID = nodeID
        self.sessionID = sessionID
    }
}

struct HistorySession: Equatable {
    let key: HistoryKey
    let title: String
    let projectDirectory: String?
    let model: String?
    let startedAt: Date
    let updatedAt: Date
    let continuedFrom: HistoryOrigin?
}

struct HistoryMessage: Equatable {
    enum Role: String, Codable { case user, assistant }

    let seq: Int
    let role: Role
    let sentAt: Date?
    let text: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        // Swift 的 String 等值包含 Unicode 规范等价，归档要保留原字节。
        lhs.seq == rhs.seq && lhs.role == rhs.role && lhs.sentAt == rhs.sentAt
            && lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

struct HistoryMatch: Equatable {
    let session: HistorySession
    // 搜索只返回正文片段，打开会话时再读取完整消息。
    let message: HistoryMessage
}

struct HistorySessionHit {
    let session: HistorySession
    let count: Int
    let snippet: String
    var assistantSource: String? = nil
}

struct HistorySource: Equatable {
    let fileID: Int64
    let size: Int64
    let modifiedAt: Double

    static func read(_ file: URL) -> Self? {
        var info = stat()
        guard stat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let time = info.st_mtimespec
        return Self(fileID: Int64(bitPattern: info.st_ino), size: info.st_size,
                    modifiedAt: Double(time.tv_sec) + Double(time.tv_nsec) / 1e9)
    }

    var date: Date { Date(timeIntervalSince1970: modifiedAt) }
}

struct HistoryArchive {
    struct Conversation: Equatable {
        let session: HistorySession
        let messages: [HistoryMessage]
    }

    let store: UsageStore

    static let schema = """
        CREATE TABLE IF NOT EXISTS history_sessions (
            node_id TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            title TEXT NOT NULL, project_dir TEXT, model TEXT, started_at REAL NOT NULL,
            updated_at REAL NOT NULL, continued_from TEXT,
            PRIMARY KEY (node_id, provider, session_id)
        );
        CREATE INDEX IF NOT EXISTS history_sessions_updated ON history_sessions(updated_at DESC);
        CREATE TABLE IF NOT EXISTS history_messages (
            node_id TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            seq INTEGER NOT NULL, role TEXT NOT NULL, sent_at REAL, text TEXT NOT NULL,
            PRIMARY KEY (node_id, provider, session_id, seq)
        );
        CREATE TABLE IF NOT EXISTS history_continuations (
            provider TEXT NOT NULL, session_id TEXT NOT NULL,
            from_node_id TEXT NOT NULL, from_session_id TEXT NOT NULL,
            PRIMARY KEY (provider, session_id)
        );
        CREATE TABLE IF NOT EXISTS history_devices (
            node_id TEXT PRIMARY KEY NOT NULL, name TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS history_extraction_version (
            id INTEGER PRIMARY KEY CHECK (id = 1), version INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS history_sources (
            path TEXT PRIMARY KEY NOT NULL, file_id INTEGER NOT NULL,
            size INTEGER NOT NULL, modified_at REAL NOT NULL
        );
        """

    private static let extractionVersion: Int64 = 2

    static func invalidateOldExtraction(in db: OpaquePointer) throws {
        func storedVersion() throws -> Int64? {
            try HistorySQLite.query(db, "SELECT version FROM history_extraction_version WHERE id = 1") {
                $0.integer(0)
            }.first
        }
        guard try storedVersion() != extractionVersion else { return }
        // 只失效修改时间，保留路径和大小：扫描靠它们得知完整版日志曾经归档过、日志是否变短。源文件已经消失的历史仍能浏览。
        _ = try HistorySQLite.transaction(db) {
            guard try storedVersion() != extractionVersion else { return }
            try HistorySQLite.execute(db, "UPDATE history_sources SET modified_at = -1")
            try HistorySQLite.run(db, "INSERT OR REPLACE INTO history_extraction_version VALUES (1, ?)",
                                  [.integer(extractionVersion)])
        }
    }

    func sessions(nodeID: String? = nil, provider: HistoryProvider? = nil,
                  projectDirectory: String? = nil) throws -> [HistorySession] {
        let filter = Self.filter(nodeID, provider, projectDirectory)
        return try read { db in
            try HistorySQLite.query(db, """
                SELECT \(Self.sessionColumns) FROM history_sessions s
                WHERE 1 = 1 \(filter.sql)
                ORDER BY s.updated_at DESC, s.node_id, s.provider, s.session_id
                """, filter.values, Self.session).compactMap { $0 }
        }
    }

    /// 已不在当前账户里的设备名称。
    func deviceNames() throws -> [String: String] {
        try read { db in
            let entries = try HistorySQLite.query(db, "SELECT node_id, name FROM history_devices") {
                ($0.text(0) ?? "", $0.text(1) ?? "")
            }
            return Dictionary(uniqueKeysWithValues: entries)
        }
    }

    /// 各会话首条提问的开头，用来整理显示标题。
    func openings() throws -> [HistoryKey: String] {
        try read { db in
            let entries = try HistorySQLite.query(db, """
                SELECT s.node_id, s.provider, s.session_id,
                       (SELECT substr(m.text, 1, 2000) FROM history_messages m
                        WHERE m.node_id = s.node_id AND m.provider = s.provider AND m.session_id = s.session_id
                            AND m.role = 'user' ORDER BY m.seq LIMIT 1)
                FROM history_sessions s
                """) { row -> (HistoryKey, String)? in
                guard let node = row.text(0), let provider = row.text(1).flatMap(HistoryProvider.init(rawValue:)),
                      let id = row.text(2), let text = row.text(3) else { return nil }
                return (HistoryKey(nodeID: node, provider: provider, sessionID: id), text)
            }.compactMap { $0 }
            return Dictionary(uniqueKeysWithValues: entries)
        }
    }

    func messages(for key: HistoryKey) throws -> [HistoryMessage] {
        try read { try Self.messages($0, for: key) }
    }

    func search(_ keyword: String, nodeID: String? = nil, provider: HistoryProvider? = nil,
                projectDirectory: String? = nil, limit: Int = 200) throws -> [HistoryMatch] {
        guard !keyword.isEmpty, limit > 0 else { return [] }
        let filter = Self.filter(nodeID, provider, projectDirectory)
        return try read { db in
            try HistorySQLite.query(db, """
                SELECT \(Self.sessionColumns), m.seq, m.role, m.sent_at, \(Self.snippet)
                FROM history_messages m JOIN history_sessions s USING (node_id, provider, session_id)
                WHERE m.text LIKE ?2 ESCAPE '\\' \(filter.sql)
                ORDER BY s.updated_at DESC, s.node_id, s.provider, s.session_id, m.seq
                LIMIT ?
                """, Self.searchBindings(keyword) + filter.values + [.integer(Int64(limit))]) { row -> HistoryMatch? in
                guard let session = Self.session(row), let message = Self.message(row, offset: 9) else { return nil }
                return HistoryMatch(session: session, message: message)
            }.compactMap { $0 }
        }
    }

    func sessionHits(_ keyword: String, nodeID: String? = nil, provider: HistoryProvider? = nil,
                     projectDirectory: String? = nil, includeAssistantSource: Bool = false) throws -> [HistorySessionHit] {
        guard !keyword.isEmpty else { return [] }
        let filter = Self.filter(nodeID, provider, projectDirectory)
        return try read { db in
            try HistorySQLite.query(db, """
                WITH hits AS (
                    SELECT m.node_id, m.provider, m.session_id, count(*) AS hit_count, min(m.seq) AS first_seq
                    FROM history_messages m JOIN history_sessions s USING (node_id, provider, session_id)
                    WHERE m.text LIKE ?2 ESCAPE '\\' \(filter.sql)
                    GROUP BY m.node_id, m.provider, m.session_id
                )
                SELECT \(Self.sessionColumns), hits.hit_count, \(Self.snippet),
                       \(includeAssistantSource ? "CASE WHEN m.role = 'assistant' THEN m.text END" : "NULL")
                FROM hits JOIN history_sessions s USING (node_id, provider, session_id)
                JOIN history_messages m USING (node_id, provider, session_id)
                WHERE m.seq = hits.first_seq
                ORDER BY s.updated_at DESC, s.node_id, s.provider, s.session_id
                """, Self.searchBindings(keyword) + filter.values) { row -> HistorySessionHit? in
                guard let session = Self.session(row), let snippet = row.text(10) else { return nil }
                return HistorySessionHit(session: session, count: Int(row.integer(9)), snippet: snippet, assistantSource: row.text(11))
            }.compactMap { $0 }
        }
    }

    func detail(for key: HistoryKey, keyword: String) throws -> (messages: [HistoryMessage], hits: [Int: String]) {
        try read { db in
            // 正文和命中序号使用同一快照，避免归档事务在两次读取间重排序号。
            try HistorySQLite.execute(db, "BEGIN")
            let messages = try Self.messages(db, for: key)
            let hits = try keyword.isEmpty ? [] : HistorySQLite.query(db, """
                SELECT m.seq, \(Self.snippet) FROM history_messages m
                WHERE m.text LIKE ?2 ESCAPE '\\' AND node_id = ? AND provider = ? AND session_id = ? ORDER BY m.seq
                """, Self.searchBindings(keyword) + key.bindings) { (Int($0.integer(0)), $0.text(1) ?? "") }
            try HistorySQLite.execute(db, "COMMIT")
            return (messages, Dictionary(uniqueKeysWithValues: hits))
        }
    }

    private static let snippet: String = {
        let position = "instr(lower(m.text), lower(?1))"
        return "substr(m.text, max(1, \(position) - 60), length(?1) + 60 + min(60, \(position) - 1))"
    }()

    private static func searchBindings(_ keyword: String) -> [HistorySQLite.Value] {
        let pattern = keyword.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return [.text(keyword), .text("%" + pattern + "%")]
    }

    func read<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        try HistorySQLite.withReader(URL(fileURLWithPath: store.historyDatabasePath), body)
    }

    static func sources(_ db: OpaquePointer) throws -> [String: HistorySource] {
        let entries = try HistorySQLite.query(db, "SELECT path, file_id, size, modified_at FROM history_sources") {
            ($0.text(0) ?? "", HistorySource(fileID: $0.integer(1), size: $0.integer(2), modifiedAt: $0.real(3)))
        }
        return Dictionary(uniqueKeysWithValues: entries)
    }

    static func continuations(_ db: OpaquePointer, nodeID: String) throws -> [HistoryKey: HistoryOrigin] {
        let entries = try HistorySQLite.query(db, """
            SELECT provider, session_id, from_node_id, from_session_id FROM history_continuations
            """) { row -> (HistoryKey, HistoryOrigin)? in
            guard let provider = row.text(0).flatMap(HistoryProvider.init(rawValue:)),
                  let id = row.text(1), let fromNode = row.text(2), let fromSession = row.text(3) else { return nil }
            return (HistoryKey(nodeID: nodeID, provider: provider, sessionID: id),
                    HistoryOrigin(nodeID: fromNode, sessionID: fromSession))
        }.compactMap { $0 }
        return Dictionary(uniqueKeysWithValues: entries)
    }

    static func existing(_ db: OpaquePointer, for key: HistoryKey) throws -> Conversation? {
        guard let session = try existingSession(db, for: key) else { return nil }
        return Conversation(session: session, messages: try messages(db, for: key))
    }

    static func existingSession(_ db: OpaquePointer, for key: HistoryKey) throws -> HistorySession? {
        try HistorySQLite.query(db, """
            SELECT \(sessionColumns) FROM history_sessions s WHERE node_id = ? AND provider = ? AND session_id = ?
            """, key.bindings, session).first ?? nil
    }

    func save(_ conversation: Conversation?, sources: [String: HistorySource] = [:],
              removedSources: [String] = [], remove key: HistoryKey? = nil,
              replaceMessages: Bool = true) throws -> Int {
        guard conversation != nil || key != nil || !sources.isEmpty || !removedSources.isEmpty else { return 0 }
        return try store.writeHistoryWithNode { db, localID in
            try HistorySQLite.transaction(db) {
                if let conversation {
                    let key = conversation.session.key
                    try Self.replace(HistorySync.Body(conversation), key: key, in: db, replaceMessages: replaceMessages)
                    if key.nodeID == localID { try HistorySync.markEdited(db, key: key) }
                }
                if let key {
                    try Self.delete(db, key: key)
                    if key.nodeID == localID, key != conversation?.session.key {
                        try HistorySync.markEdited(db, key: key)
                    }
                }
                for (path, source) in sources {
                    try HistorySQLite.run(db, """
                        INSERT INTO history_sources (path, file_id, size, modified_at) VALUES (?, ?, ?, ?)
                        ON CONFLICT(path) DO UPDATE SET file_id = excluded.file_id, size = excluded.size,
                            modified_at = excluded.modified_at
                        WHERE file_id != excluded.file_id OR size != excluded.size OR modified_at != excluded.modified_at
                        """, [.text(path), .integer(source.fileID), .integer(source.size), .real(source.modifiedAt)])
                }
                for path in removedSources {
                    try HistorySQLite.run(db, "DELETE FROM history_sources WHERE path = ?", [.text(path)])
                }
            }
        }
    }

    static let sessionColumns = """
        s.node_id, s.provider, s.session_id, s.title, s.project_dir, s.model, s.started_at, s.updated_at, s.continued_from
        """

    private static func filter(_ nodeID: String?, _ provider: HistoryProvider?,
                               _ projectDirectory: String?) -> (sql: String, values: [HistorySQLite.Value]) {
        var sql = ""
        var values: [HistorySQLite.Value] = []
        for (column, value) in [("node_id", nodeID), ("provider", provider?.rawValue), ("project_dir", projectDirectory)] {
            if let value {
                sql += " AND s.\(column) = ?"
                values.append(.text(value))
            }
        }
        return (sql, values)
    }

    private static func session(_ row: HistorySQLite.Row) -> HistorySession? {
        guard let node = row.text(0), let provider = row.text(1).flatMap(HistoryProvider.init(rawValue:)),
              let id = row.text(2), let title = row.text(3) else { return nil }
        return HistorySession(key: HistoryKey(nodeID: node, provider: provider, sessionID: id),
                              title: title, projectDirectory: row.text(4), model: row.text(5),
                              startedAt: row.date(6), updatedAt: row.date(7),
                              continuedFrom: HistoryOrigin(encoded: row.text(8)))
    }

    private static func message(_ row: HistorySQLite.Row, offset: Int32) -> HistoryMessage? {
        guard let role = row.text(offset + 1).flatMap(HistoryMessage.Role.init(rawValue:)),
              let text = row.text(offset + 3) else { return nil }
        return HistoryMessage(seq: Int(row.integer(offset)), role: role,
                              sentAt: row.isNull(offset + 2) ? nil : row.date(offset + 2), text: text)
    }

    private static func messages(_ db: OpaquePointer, for key: HistoryKey) throws -> [HistoryMessage] {
        try HistorySQLite.query(db, """
            SELECT seq, role, sent_at, text FROM history_messages
            WHERE node_id = ? AND provider = ? AND session_id = ? ORDER BY seq
            """, key.bindings) { message($0, offset: 0) }.compactMap { $0 }
    }

    private static func deleteMessages(_ db: OpaquePointer, key: HistoryKey) throws {
        try HistorySQLite.run(db, """
            DELETE FROM history_messages WHERE node_id = ? AND provider = ? AND session_id = ?
            """, key.bindings)
    }

    static func delete(_ db: OpaquePointer, key: HistoryKey) throws {
        try deleteMessages(db, key: key)
        try HistorySQLite.run(db, """
            DELETE FROM history_sessions WHERE node_id = ? AND provider = ? AND session_id = ?
            """, key.bindings)
    }

    static func replace(_ body: HistorySync.Body, key: HistoryKey, in db: OpaquePointer,
                        replaceMessages: Bool = true) throws {
        let origin = try body.continuedFrom?.encode()
        try HistorySQLite.run(db, """
            INSERT INTO history_sessions
            (node_id, provider, session_id, title, project_dir, model, started_at, updated_at, continued_from)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(node_id, provider, session_id) DO UPDATE SET title = excluded.title,
                project_dir = excluded.project_dir, model = excluded.model, started_at = excluded.started_at,
                updated_at = excluded.updated_at, continued_from = excluded.continued_from
            """, key.bindings + [.text(body.title), .text(body.projectDirectory), .text(body.model),
                                 .real(body.startedAt), .real(body.updatedAt), .text(origin)])
        guard replaceMessages else { return }
        // 会话多半只在末尾追加。只改写第一处差异之后的消息，免得长会话每次更新都重写全文。
        let old = try HistorySync.Body.messages(db, key: key)
        let kept = zip(old, body.messages).prefix { $0.isIdentical(to: $1) }.count
        if kept < old.count {
            try HistorySQLite.run(db, """
                DELETE FROM history_messages WHERE node_id = ? AND provider = ? AND session_id = ? AND seq >= ?
                """, key.bindings + [.integer(Int64(old[kept].seq))])
        }
        try HistorySQLite.statement(db, """
            INSERT INTO history_messages (node_id, provider, session_id, seq, role, sent_at, text)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """) { statement in
            for message in body.messages[kept...] {
                try HistorySQLite.run(statement, key.bindings + [.integer(Int64(message.seq)),
                    .text(message.role.rawValue), message.sentAt.map(HistorySQLite.Value.real) ?? .null, .text(message.text)])
            }
        }
    }
}
