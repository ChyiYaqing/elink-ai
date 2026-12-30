import Foundation
import os
import SQLite3
import zlib

enum HistorySync {
    static let stream = "history"
    /// 每段正文压缩前的字节数。各段独立压缩，追加消息不影响前面的段。
    static let chunkSize = 45_000
    /// 无法压缩的内容会略微变长，加密后仍要放得进一条 64 KiB 的云端记录。
    static let chunkLimit = 45_100
    static let didChange = Notification.Name("ElinkHistorySyncDidChange")
    private static let log = Logger(subsystem: "local.elink-ai.bridge", category: "history-sync")

    static let schema = """
        CREATE TABLE IF NOT EXISTS history_uploads (
            owner TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            chunks INTEGER NOT NULL, revision INTEGER NOT NULL, synced INTEGER NOT NULL,
            PRIMARY KEY (owner, provider, session_id)
        );
        CREATE INDEX IF NOT EXISTS history_uploads_session ON history_uploads(provider, session_id);
        CREATE TABLE IF NOT EXISTS history_sent (
            owner TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            chunk INTEGER NOT NULL, revision INTEGER NOT NULL, hash BLOB NOT NULL,
            PRIMARY KEY (owner, provider, session_id, chunk)
        );
        CREATE TABLE IF NOT EXISTS history_parts (
            node_id TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            chunk INTEGER NOT NULL, revision INTEGER NOT NULL, data BLOB NOT NULL,
            PRIMARY KEY (node_id, provider, session_id, chunk)
        );
        CREATE TABLE IF NOT EXISTS history_applied (
            node_id TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            revision INTEGER NOT NULL, PRIMARY KEY (node_id, provider, session_id)
        );
        """

    /// 旧版把整个会话压缩后再切块，新版读不了。重传全部会话并从头拉取，补回升级前跳过的新格式记录。
    /// 已清空的会话也重发删除标记，否则没收到旧标记的机器会一直留着副本。
    static func migrate(_ db: OpaquePointer) throws {
        _ = try HistorySQLite.transaction(db) {
            // 升级前下载的对话没有版本记录，趁头还在补上，否则云端回滚后会被旧副本覆盖。
            // 缺段或段比头旧，说明头还没保存过，不能算数。段比头新，说明保存后又收到了下一版的一部分。
            let unrecorded = try HistorySQLite.query(db, """
                SELECT node_id, provider, session_id FROM history_parts
                JOIN history_sessions USING (node_id, provider, session_id)
                LEFT JOIN history_applied a USING (node_id, provider, session_id)
                WHERE chunk = 0 AND a.revision IS NULL
                """) { row -> HistoryKey? in
                guard let node = row.text(0), let provider = row.text(1).flatMap(HistoryProvider.init(rawValue:)),
                      let id = row.text(2) else { return nil }
                return HistoryKey(nodeID: node, provider: provider, sessionID: id)
            }.compactMap { $0 }
            for key in unrecorded {
                guard let (head, revision, stored) = try storedHead(key, in: db), stored.count == head.parts.count,
                      zip(stored, head.parts).allSatisfy({ $0 >= $1 }) else { continue }
                try recordApplied(key, revision: revision, in: db)
            }
            guard try !HistorySQLite.query(db, "SELECT 1 FROM sqlite_master WHERE name = 'history_chunks'", [], { _ in true })
                .isEmpty else { return }
            try HistorySQLite.execute(db, """
                UPDATE history_uploads SET synced = 0, chunks = max(chunks, 1);
                UPDATE usage_metadata SET value = '0' WHERE key = 'cloud_cursor';
                DELETE FROM history_parts;
                DROP TABLE history_chunks;
                """)
        }
    }

    /// 第 0 块是头，其余各块依次是正文的一段。空块表示已删除。
    struct Chunk: Codable {
        let nodeID: String
        let provider: String
        let sessionID: String
        let index: Int
        let revision: Int64
        let part: Data

        var valid: Bool {
            index >= 0 && revision > 0 && part.count <= chunkLimit
                && [nodeID, provider, sessionID].allSatisfy { !$0.isEmpty && !$0.utf8.contains(0) }
        }
    }

    /// 列出正文各段的版本。接收端凑齐这些版本才更新会话，不会混用新旧两版的段。
    struct Head: Codable {
        let body: Body
        let parts: [Int64]
    }

    struct Body: Codable {
        struct Message: Codable {
            let seq: Int
            let role: HistoryMessage.Role
            let sentAt: Double?
            let text: String

            /// 字符串相等会忽略组合字符的不同写法，这里要求逐字节一致。
            func isIdentical(to other: Self) -> Bool {
                seq == other.seq && role == other.role && sentAt == other.sentAt
                    && text.utf8.elementsEqual(other.text.utf8)
            }
        }

        var title: String
        let projectDirectory: String?
        let model: String?
        let startedAt: Double
        let updatedAt: Double
        let continuedFrom: HistoryOrigin?
        var messages: [Message]

        init(_ conversation: HistoryArchive.Conversation) {
            let session = conversation.session
            title = session.title
            projectDirectory = session.projectDirectory
            model = session.model
            startedAt = session.startedAt.timeIntervalSince1970
            updatedAt = session.updatedAt.timeIntervalSince1970
            continuedFrom = session.continuedFrom
            messages = conversation.messages.map {
                Message(seq: $0.seq, role: $0.role, sentAt: $0.sentAt?.timeIntervalSince1970, text: $0.text)
            }
        }

        private init(_ row: HistorySQLite.Row) {
            title = row.text(3) ?? ""
            projectDirectory = row.text(4)
            model = row.text(5)
            startedAt = row.real(6)
            updatedAt = row.real(7)
            continuedFrom = HistoryOrigin(encoded: row.text(8))
            messages = []
        }

        static func read(_ db: OpaquePointer, key: HistoryKey) throws -> Self? {
            guard var body = try HistorySQLite.query(db, """
                SELECT \(HistoryArchive.sessionColumns) FROM history_sessions s
                WHERE node_id = ? AND provider = ? AND session_id = ?
                """, key.bindings, Self.init).first else { return nil }
            body.messages = try messages(db, key: key)
            return body
        }

        static func messages(_ db: OpaquePointer, key: HistoryKey) throws -> [Message] {
            try HistorySQLite.query(db, """
                SELECT seq, role, sent_at, text FROM history_messages
                WHERE node_id = ? AND provider = ? AND session_id = ? ORDER BY seq
                """, key.bindings) { row in
                guard let role = row.text(1).flatMap(HistoryMessage.Role.init(rawValue:)),
                      let text = row.text(3) else { throw CloudAPIError.invalidResponse }
                return Message(seq: Int(row.integer(0)), role: role,
                               sentAt: row.isNull(2) ? nil : row.real(2), text: text)
            }
        }

        var valid: Bool {
            startedAt.isFinite && updatedAt.isFinite
                && messages.allSatisfy { $0.seq >= 0 && ($0.sentAt?.isFinite ?? true) }
                && zip(messages, messages.dropFirst()).allSatisfy { $0.seq < $1.seq }
        }
    }

    static func markEdited(_ db: OpaquePointer, key: HistoryKey) throws {
        try HistorySQLite.run(db, """
            UPDATE history_uploads SET synced = 0, revision = revision + 1
            WHERE provider = ? AND session_id = ?
            """, Array(key.bindings.dropFirst()))
    }

    static func skipRecord() {
        log.warning("Skipped an invalid conversation history record")
    }

    static func apply(_ chunks: [Chunk], to db: OpaquePointer, localID: String) throws -> Bool {
        let scope = "node_id = ? AND provider = ? AND session_id = ?"
        var changed = false
        var updated = Set<HistoryKey>()
        for chunk in chunks where chunk.nodeID != localID {
            guard let provider = HistoryProvider(rawValue: chunk.provider) else {
                skipRecord()
                continue
            }
            let key = HistoryKey(nodeID: chunk.nodeID, provider: provider, sessionID: chunk.sessionID)
            if !chunk.part.isEmpty {
                try HistorySQLite.run(db, """
                    INSERT INTO history_parts (node_id, provider, session_id, chunk, revision, data)
                    VALUES (?, ?, ?, ?, ?, ?)
                    ON CONFLICT(node_id, provider, session_id, chunk) DO UPDATE SET
                        revision = excluded.revision, data = excluded.data
                    WHERE excluded.revision > revision
                    """, key.bindings + [.integer(Int64(chunk.index)), .integer(chunk.revision), .blob(chunk.part)])
                if sqlite3_changes(db) > 0 { updated.insert(key) }
            } else if chunk.index == 0 {
                // 对方只是撤下了云端副本，例如关闭同步。已经下载的对话留在本机。
                try HistorySQLite.run(db, "DELETE FROM history_parts WHERE \(scope) AND revision <= ?",
                                      key.bindings + [.integer(chunk.revision)])
            } else {
                try HistorySQLite.run(db, "DELETE FROM history_parts WHERE \(scope) AND chunk = ? AND revision <= ?",
                                      key.bindings + [.integer(Int64(chunk.index)), .integer(chunk.revision)])
            }
        }
        for key in updated where try assemble(key, in: db) { changed = true }
        return changed
    }

    private static func recordApplied(_ key: HistoryKey, revision: Int64, in db: OpaquePointer) throws {
        try HistorySQLite.run(db, "INSERT OR REPLACE INTO history_applied VALUES (?, ?, ?, ?)",
                              key.bindings + [.integer(revision)])
    }

    /// 头、它的版本，以及它列出的各段现存的版本。
    private static func storedHead(_ key: HistoryKey, in db: OpaquePointer) throws -> (Head, Int64, [Int64])? {
        let scope = "node_id = ? AND provider = ? AND session_id = ?"
        guard let (packed, revision) = try HistorySQLite.query(
            db, "SELECT data, revision FROM history_parts WHERE \(scope) AND chunk = 0",
            key.bindings, { ($0.blob(0), $0.integer(1)) }).first else { return nil }
        guard let data = inflate(packed), let head = try? JSONDecoder().decode(Head.self, from: data) else {
            skipRecord()
            return nil
        }
        let revisions = try HistorySQLite.query(db, """
            SELECT revision FROM history_parts WHERE \(scope) AND chunk BETWEEN 1 AND ? ORDER BY chunk
            """, key.bindings + [.integer(Int64(head.parts.count))]) { $0.integer(0) }
        return (head, revision, revisions)
    }

    private static func assemble(_ key: HistoryKey, in db: OpaquePointer) throws -> Bool {
        let scope = "node_id = ? AND provider = ? AND session_id = ?"
        guard let (head, revision, stored) = try storedHead(key, in: db), stored == head.parts else { return false }
        // 换账户或云端回滚后可能拉到更旧的副本，不能用它覆盖已保存的对话。
        guard try HistorySQLite.query(db, "SELECT 1 FROM history_applied WHERE \(scope) AND revision > ?",
                                      key.bindings + [.integer(revision)], { _ in true }).isEmpty else { return false }
        let parts = try HistorySQLite.query(db, """
            SELECT data FROM history_parts WHERE \(scope) AND chunk BETWEEN 1 AND ? ORDER BY chunk
            """, key.bindings + [.integer(Int64(head.parts.count))]) { inflate($0.blob(0)) }
        var body = head.body
        guard let messages = decodeMessages(parts) else {
            skipRecord()
            return false
        }
        body.messages = messages
        guard body.valid else {
            skipRecord()
            return false
        }
        try HistoryArchive.replace(body, key: key, in: db)
        try recordApplied(key, revision: revision, in: db)
        return true
    }

    /// 每条消息编码后加一个逗号，追加消息只会在末尾增加字节。键的顺序必须固定，否则没变的段也会重传。
    static func encodeMessages(_ messages: [Body.Message]) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = Data()
        for message in messages {
            data.append(try encoder.encode(message))
            data.append(UInt8(ascii: ","))
        }
        return data
    }

    private static func decodeMessages(_ parts: [Data?]) -> [Body.Message]? {
        var data = Data("[".utf8)
        for part in parts {
            guard let part else { return nil }
            data.append(part)
        }
        if data.count > 1 { data.removeLast() }
        data.append(UInt8(ascii: "]"))
        return try? JSONDecoder().decode([Body.Message].self, from: data)
    }

    static func compress(_ data: Data) throws -> Data {
        var length = compressBound(uLong(data.count))
        var compressed = Data(count: Int(length))
        let status = compressed.withUnsafeMutableBytes { output in
            data.withUnsafeBytes { input in
                compress2(output.bindMemory(to: Bytef.self).baseAddress, &length,
                          input.bindMemory(to: Bytef.self).baseAddress, uLong(input.count), Z_DEFAULT_COMPRESSION)
            }
        }
        guard status == Z_OK else { throw CloudAPIError.invalidResponse }
        compressed.count = Int(length)
        return compressed
    }

    private static func inflate(_ data: Data) -> Data? {
        guard let length = uInt(exactly: data.count) else { return nil }
        var stream = z_stream()
        guard inflateInit_(&stream, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { inflateEnd(&stream) }
        return data.withUnsafeBytes { input in
            stream.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = length
            var unpacked = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let status = buffer.withUnsafeMutableBufferPointer { output in
                    stream.next_out = output.baseAddress
                    stream.avail_out = uInt(output.count)
                    return zlib.inflate(&stream, Z_NO_FLUSH)
                }
                guard status == Z_OK || status == Z_STREAM_END else { return nil }
                unpacked.append(contentsOf: buffer.prefix(buffer.count - Int(stream.avail_out)))
                if status == Z_STREAM_END { return stream.avail_in == 0 ? unpacked : nil }
            }
        }
    }
}

extension HistorySync {
    final class Transfer {
        private let lock = NSLock()
        private var retryByOwner: [String: ContinuousClock.Instant] = [:]

        func isCoolingDown(owner: String) -> Bool {
            lock.holding { retryByOwner[owner].map { $0 > ContinuousClock.now } ?? false }
        }

        func pauseUploads(owner: String) {
            lock.holding { retryByOwner[owner] = ContinuousClock.now.advanced(by: .seconds(3600)) }
        }
    }

    struct Ack {
        let owner: String
        let key: HistoryKey
        let revision: Int64
        /// 云端最多还有多少块。
        let chunks: Int
        let complete: Bool
        var sent: [(index: Int, hash: Data)] = []
    }

    struct Upload {
        var acknowledged: [Ack] = []
        /// 本批各会话的版本，以及发送前云端可能已有的块数。整批被拒绝时用来恢复。
        var previous: [Ack] = []
        var more = false
    }

    private struct Candidate {
        let key: HistoryKey
        let chunks: Int
        let revision: Int64
        let synced: Bool
    }

    static func hasClears(_ db: OpaquePointer, owner: String, localID: String, enabled: Bool) throws -> Bool {
        try !candidatesToClear(db, owner: owner, localID: localID, enabled: enabled, limit: 1).isEmpty
    }

    private static func candidatesToClear(_ db: OpaquePointer, owner: String, localID: String, enabled: Bool,
                                          limit: Int) throws -> [Candidate] {
        try HistorySQLite.query(db, """
            SELECT u.provider, u.session_id, u.chunks, u.revision, u.synced FROM history_uploads u
            LEFT JOIN history_sessions s ON s.node_id = ? AND s.provider = u.provider AND s.session_id = u.session_id
            WHERE u.owner = ? AND u.chunks > 0 AND (? = 0 OR s.session_id IS NULL)
            ORDER BY u.synced DESC, u.provider, u.session_id LIMIT ?
            """, [.text(localID), .text(owner), .integer(enabled ? 1 : 0), .integer(Int64(limit))]) {
                candidate($0, localID: localID)
            }.compactMap { $0 }
    }

    private static func candidate(_ row: HistorySQLite.Row, localID: String) -> Candidate? {
        guard let provider = row.text(0).flatMap(HistoryProvider.init(rawValue:)), let id = row.text(1) else { return nil }
        return Candidate(key: HistoryKey(nodeID: localID, provider: provider, sessionID: id),
                         chunks: Int(row.integer(2)), revision: row.integer(3), synced: row.integer(4) == 1)
    }

    static func prepare(_ db: OpaquePointer, owner: String, localID: String, enabled: Bool,
                        allowUpload: Bool, append: (Chunk) throws -> Bool) throws -> Upload {
        // 只取一批所能容纳的会话数，再多取一条判断是否需要下一轮。
        let limit: Int64 = 257
        let now = Date().timeIntervalSince1970
        let clears = try candidatesToClear(db, owner: owner, localID: localID, enabled: enabled, limit: Int(limit))
        let uploads = enabled && allowUpload ? try HistorySQLite.query(db, """
            SELECT s.provider, s.session_id, coalesce(u.chunks, 0), coalesce(u.revision, 0), 0
            FROM history_sessions s
            LEFT JOIN history_uploads u ON u.owner = ? AND u.provider = s.provider AND u.session_id = s.session_id
            WHERE s.node_id = ? AND coalesce(u.synced, 0) = 0
            ORDER BY s.updated_at DESC, s.provider, s.session_id LIMIT ?
            """, [.text(owner), .text(localID), .integer(limit)]) {
                candidate($0, localID: localID)
            }.compactMap { $0 } : []

        let clearing = !clears.isEmpty
        let candidates = clearing ? clears : uploads
        var result = Upload()
        if clearing && !uploads.isEmpty { result.more = true }
        for candidate in candidates {
            // 确认存在的副本单独成批，只会腾出空间。未知的块可能是新增，配额满时会让整批被拒绝。
            if clearing, candidate.synced != candidates[0].synced {
                result.more = true
                break
            }
            let key = candidate.key
            let session: [HistorySQLite.Value] = [.text(owner), .text(key.provider.rawValue), .text(key.sessionID)]
            let revision = max(candidate.revision + 1, Int64(now * 1000))
            var sending: [Int] = []
            var hashes: [(index: Int, hash: Data)] = []
            func send(_ index: Int, _ part: Data) throws -> Bool {
                guard try append(Chunk(nodeID: localID, provider: key.provider.rawValue, sessionID: key.sessionID,
                                       index: index, revision: revision, part: part)) else { return false }
                sending.append(index)
                return true
            }

            var complete = true
            var count = 0
            if !clearing {
                guard var body = try Body.read(db, key: key) else { continue }
                let data = try encodeMessages(body.messages)
                body.messages = []
                // 头必须放得进一条记录。标题可由用户任意命名，过长时只上传开头。
                body.title = String(decoding: body.title.utf8.prefix(4000), as: UTF8.self)
                let known = Dictionary(uniqueKeysWithValues: try HistorySQLite.query(db, """
                    SELECT chunk, revision, hash FROM history_sent WHERE owner = ? AND provider = ? AND session_id = ?
                    """, session) { (Int($0.integer(0)), (revision: $0.integer(1), hash: $0.blob(2))) })
                var parts: [Int64] = []
                for offset in stride(from: 0, to: data.count, by: chunkSize) {
                    let index = parts.count + 1
                    let slice = data.subdata(in: offset..<min(offset + chunkSize, data.count))
                    let hash = ClusterCrypto.sha256(slice)
                    if let sent = known[index], sent.hash == hash {
                        parts.append(sent.revision)
                    } else if try send(index, compress(slice)) {
                        parts.append(revision)
                        hashes.append((index, hash))
                    } else {
                        complete = false
                        break
                    }
                }
                // 头最后发送。接收端收到它时，它列出的各段都已在云端。
                if complete {
                    count = parts.count + 1
                    complete = try send(0, compress(JSONEncoder().encode(Head(body: body, parts: parts))))
                }
            }
            let chunks = max(candidate.chunks, (sending.max() ?? -1) + 1)
            // 从末尾往前删，中断后剩下的块仍是连续的。
            var remaining = chunks
            while complete, remaining > count {
                complete = try send(remaining - 1, Data())
                if complete { remaining -= 1 }
            }

            if !sending.isEmpty {
                // 发出后到收到回复前，云端可能是新旧任一版。先留空哈希，只有本次的回包能填上。
                for index in sending {
                    try HistorySQLite.run(db, """
                        INSERT OR REPLACE INTO history_sent (owner, provider, session_id, chunk, revision, hash)
                        VALUES (?, ?, ?, ?, ?, x'')
                        """, session + [.integer(Int64(index)), .integer(revision)])
                }
                try HistorySQLite.run(db, """
                    INSERT INTO history_uploads (owner, provider, session_id, chunks, revision, synced)
                    VALUES (?, ?, ?, ?, ?, 0)
                    ON CONFLICT(owner, provider, session_id) DO UPDATE SET
                        chunks = excluded.chunks, revision = excluded.revision, synced = 0
                    """, session + [.integer(Int64(chunks)), .integer(revision)])
                result.previous.append(Ack(owner: owner, key: key, revision: revision, chunks: candidate.chunks,
                                           complete: false))
                result.acknowledged.append(Ack(owner: owner, key: key, revision: revision, chunks: remaining,
                                               complete: complete && !clearing, sent: hashes))
            }
            guard complete else {
                result.more = true
                break
            }
        }
        return result
    }

    static func acknowledge(_ acks: [Ack], in db: OpaquePointer) throws {
        for ack in acks {
            for part in ack.sent {
                try HistorySQLite.run(db, """
                    UPDATE history_sent SET hash = ?
                    WHERE owner = ? AND provider = ? AND session_id = ? AND chunk = ? AND revision = ?
                    """, [.blob(part.hash)] + uploadKey(ack) + [.integer(Int64(part.index)), .integer(ack.revision)])
            }
            // 清空后仍保留版本。服务端留有同版本的空标记，时钟回拨时新正文也必须更高。
            try setChunks(ack, in: db)
        }
    }

    static func restore(_ previous: [Ack], in db: OpaquePointer) throws {
        for state in previous { try setChunks(state, in: db) }
    }

    private static func setChunks(_ ack: Ack, in db: OpaquePointer) throws {
        try HistorySQLite.run(db, """
            UPDATE history_uploads SET synced = ?, chunks = ?
            WHERE owner = ? AND provider = ? AND session_id = ? AND revision = ?
            """, [.integer(ack.complete ? 1 : 0), .integer(Int64(ack.chunks))] + uploadKey(ack) + [.integer(ack.revision)])
    }

    private static func uploadKey(_ ack: Ack) -> [HistorySQLite.Value] {
        [.text(ack.owner), .text(ack.key.provider.rawValue), .text(ack.key.sessionID)]
    }
}
