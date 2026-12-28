import Foundation
import os
import SQLite3
import zlib

enum HistorySync {
    static let stream = "history"
    static let chunkSize = 45_000
    static let didChange = Notification.Name("ElinkHistorySyncDidChange")
    private static let log = Logger(subsystem: "local.elink-ai.bridge", category: "history-sync")

    static let schema = """
        CREATE TABLE IF NOT EXISTS history_uploads (
            owner TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            chunks INTEGER NOT NULL, revision INTEGER NOT NULL, synced INTEGER NOT NULL,
            PRIMARY KEY (owner, provider, session_id)
        );
        CREATE INDEX IF NOT EXISTS history_uploads_session ON history_uploads(provider, session_id);
        CREATE TABLE IF NOT EXISTS history_chunks (
            node_id TEXT NOT NULL, provider TEXT NOT NULL, session_id TEXT NOT NULL,
            chunk INTEGER NOT NULL, count INTEGER NOT NULL, revision INTEGER NOT NULL, data BLOB NOT NULL,
            PRIMARY KEY (node_id, provider, session_id, chunk)
        );
        """

    struct Chunk: Codable {
        let nodeID: String
        let provider: String
        let sessionID: String
        let index: Int
        let count: Int
        let revision: Int64
        let data: Data

        var valid: Bool {
            index >= 0 && revision > 0
                && ([nodeID, provider, sessionID].allSatisfy { !$0.isEmpty && !$0.utf8.contains(0) })
                && (count == 0 ? data.isEmpty : (index < count && !data.isEmpty && data.count <= chunkSize
                    && (index == count - 1 || data.count == chunkSize)))
        }
    }

    struct Body: Codable {
        struct Message: Codable {
            let seq: Int
            let role: HistoryMessage.Role
            let sentAt: Double?
            let text: String
        }

        let title: String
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
            body.messages = try HistorySQLite.query(db, """
                SELECT seq, role, sent_at, text FROM history_messages
                WHERE node_id = ? AND provider = ? AND session_id = ? ORDER BY seq
                """, key.bindings) { row in
                guard let role = row.text(1).flatMap(HistoryMessage.Role.init(rawValue:)),
                      let text = row.text(3) else { throw CloudAPIError.invalidResponse }
                return Message(seq: Int(row.integer(0)), role: role,
                               sentAt: row.isNull(2) ? nil : row.real(2), text: text)
            }
            return body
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

    static func clearRemote(_ db: OpaquePointer, localID: String) throws -> Bool {
        var changed = false
        for table in ["history_messages", "history_sessions", "history_chunks"] {
            try HistorySQLite.run(db, "DELETE FROM \(table) WHERE node_id != ?", [.text(localID)])
            changed = changed || sqlite3_changes(db) > 0
        }
        return changed
    }

    static func skipRecord() {
        log.warning("Skipped an invalid conversation history record")
    }

    static func apply(_ chunks: [Chunk], to db: OpaquePointer, localID: String) throws -> Bool {
        var changed = false
        for chunk in chunks where chunk.nodeID != localID {
            guard let provider = HistoryProvider(rawValue: chunk.provider) else {
                skipRecord()
                continue
            }
            let key = HistoryKey(nodeID: chunk.nodeID, provider: provider, sessionID: chunk.sessionID)
            if try apply(chunk, key: key, to: db) { changed = true }
        }
        return changed
    }

    private static func apply(_ chunk: Chunk, key: HistoryKey, to db: OpaquePointer) throws -> Bool {
        let scope = "node_id = ? AND provider = ? AND session_id = ?"
        if chunk.count == 0 {
            guard chunk.index == 0 else { return false }
            try HistoryArchive.delete(db, key: key)
            try HistorySQLite.run(db, "DELETE FROM history_chunks WHERE \(scope) AND revision <= ?",
                                  key.bindings + [.integer(chunk.revision)])
            return true
        }

        let version = try HistorySQLite.query(db, """
            SELECT revision, count FROM history_chunks WHERE \(scope) LIMIT 1
            """, key.bindings) { ($0.integer(0), Int($0.integer(1))) }.first
        if let (revision, count) = version {
            if revision > chunk.revision { return false }
            if revision == chunk.revision && count != chunk.count {
                skipRecord()
                return false
            }
            if revision < chunk.revision {
                try HistorySQLite.run(db, "DELETE FROM history_chunks WHERE \(scope)", key.bindings)
            }
        }

        try HistorySQLite.run(db, """
            INSERT OR REPLACE INTO history_chunks (node_id, provider, session_id, chunk, count, revision, data)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """, key.bindings + [.integer(Int64(chunk.index)), .integer(Int64(chunk.count)),
                                 .integer(chunk.revision), .blob(chunk.data)])
        let received = try HistorySQLite.query(db, "SELECT count(*) FROM history_chunks WHERE \(scope)",
                                               key.bindings) { Int($0.integer(0)) }.first
        guard received == chunk.count else { return false }
        let parts = try HistorySQLite.query(db, """
            SELECT data FROM history_chunks WHERE \(scope) ORDER BY chunk
            """, key.bindings) { $0.blob(0) }
        var compressed = Data()
        for part in parts { compressed.append(part) }
        try HistorySQLite.run(db, "DELETE FROM history_chunks WHERE \(scope)", key.bindings)
        guard let data = inflate(compressed), let body = try? JSONDecoder().decode(Body.self, from: data),
              body.valid else {
            skipRecord()
            return false
        }
        try HistoryArchive.replace(body, key: key, in: db)
        return true
    }

    static func compress(_ body: Body) throws -> Data {
        let data = try JSONEncoder().encode(body)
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
        private var pending: (epoch: Int, progress: Progress)?
        private var retryByOwner: [String: ContinuousClock.Instant] = [:]

        func progress(ifEpoch epoch: Int) -> Progress? {
            lock.holding { pending?.epoch == epoch ? pending?.progress : nil }
        }

        func advance(_ progress: Progress?, epoch: Int) {
            lock.holding { pending = progress.map { (epoch, $0) } }
        }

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
        let chunks: Int
    }

    struct Progress {
        let ack: Ack
        let compressed: Data?
        let next: Int
    }

    struct Upload {
        var acknowledged: [Ack] = []
        /// 本批各会话的版本，以及发送前云端可能已有的块数。整批被拒绝时用来恢复。
        var previous: [Ack] = []
        var progress: Progress?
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
                        allowUpload: Bool, continuing: Progress?, append: (Chunk) throws -> Bool) throws -> Upload {
        // 只取一批所能容纳的会话数，再多取一条判断是否需要下一轮。
        let limit: Int64 = 257
        let now = Date().timeIntervalSince1970
        let clears = try candidatesToClear(db, owner: owner, localID: localID, enabled: enabled, limit: Int(limit))
        let uploads = enabled && allowUpload ? try HistorySQLite.query(db, """
            SELECT s.provider, s.session_id, coalesce(u.chunks, 0), coalesce(u.revision, 0), 0
            FROM history_sessions s
            LEFT JOIN history_uploads u ON u.owner = ? AND u.provider = s.provider AND u.session_id = s.session_id
            WHERE s.node_id = ? AND coalesce(u.synced, 0) = 0 AND s.updated_at < ?
            ORDER BY s.updated_at DESC, s.provider, s.session_id LIMIT ?
            """, [.text(owner), .text(localID), .real(now - 300), .integer(limit)]) {
                candidate($0, localID: localID)
            }.compactMap { $0 } : []

        let clearing = !clears.isEmpty
        var candidates = clearing ? clears : uploads
        var result = Upload()
        if clearing && !uploads.isEmpty { result.more = true }
        if let continuing, continuing.ack.owner == owner, (continuing.compressed == nil) == clearing,
           let index = candidates.firstIndex(where: { $0.key == continuing.ack.key && $0.revision == continuing.ack.revision }) {
            let pending = candidates.remove(at: index)
            candidates.insert(pending, at: 0)
        }

        for candidate in candidates {
            // 确认存在的副本单独成批，只会腾出空间。未知的块可能是新增，配额满时会让整批被拒绝。
            if clearing, candidate.synced != candidates[0].synced {
                result.more = true
                break
            }
            let key = candidate.key
            let compressed: Data?
            let revision: Int64
            let start: Int
            if let continuing, continuing.ack.owner == owner, continuing.ack.key == key,
               continuing.ack.revision == candidate.revision, (continuing.compressed == nil) == clearing {
                compressed = continuing.compressed
                revision = candidate.revision
                start = continuing.next
            } else {
                if clearing {
                    compressed = nil
                } else {
                    guard let body = try Body.read(db, key: key) else { continue }
                    compressed = try compress(body)
                }
                revision = max(candidate.revision + 1, Int64(now * 1000))
                start = 0
            }

            let count = compressed.map { ($0.count + chunkSize - 1) / chunkSize } ?? 0
            let ack = Ack(owner: owner, key: key, revision: revision, chunks: count)
            let end = max(candidate.chunks, count)
            var next = start
            while next < end {
                let data: Data
                if let compressed, next < count {
                    let offset = next * chunkSize
                    data = compressed.subdata(in: offset..<min(offset + chunkSize, compressed.count))
                } else {
                    data = Data()
                }
                let chunk = Chunk(nodeID: localID, provider: key.provider.rawValue, sessionID: key.sessionID,
                                  index: next, count: next < count ? count : 0, revision: revision, data: data)
                guard try append(chunk) else { break }
                next += 1
            }
            if next > start {
                try HistorySQLite.run(db, """
                    INSERT INTO history_uploads (owner, provider, session_id, chunks, revision, synced)
                    VALUES (?, ?, ?, ?, ?, 0)
                    ON CONFLICT(owner, provider, session_id) DO UPDATE SET
                        chunks = excluded.chunks, revision = excluded.revision, synced = 0
                    """, uploadKey(ack) + [.integer(Int64(max(candidate.chunks, next))), .integer(revision)])
                result.previous.append(Ack(owner: owner, key: key, revision: revision, chunks: candidate.chunks))
            }
            if next == end {
                result.acknowledged.append(ack)
            } else {
                if next > 0 { result.progress = Progress(ack: ack, compressed: compressed, next: next) }
                result.more = true
                break
            }
        }
        return result
    }

    static func acknowledge(_ acks: [Ack], in db: OpaquePointer) throws {
        // 清空后仍保留版本。服务端留有同版本的空标记，时钟回拨时新正文也必须更高。
        for ack in acks { try setChunks(ack, synced: ack.chunks > 0, in: db) }
    }

    static func restore(_ previous: [Ack], in db: OpaquePointer) throws {
        for state in previous { try setChunks(state, synced: false, in: db) }
    }

    private static func setChunks(_ ack: Ack, synced: Bool, in db: OpaquePointer) throws {
        try HistorySQLite.run(db, """
            UPDATE history_uploads SET synced = ?, chunks = ?
            WHERE owner = ? AND provider = ? AND session_id = ? AND revision = ?
            """, [.integer(synced ? 1 : 0), .integer(Int64(ack.chunks))] + uploadKey(ack) + [.integer(ack.revision)])
    }

    private static func uploadKey(_ ack: Ack) -> [HistorySQLite.Value] {
        [.text(ack.owner), .text(ack.key.provider.rawValue), .text(ack.key.sessionID)]
    }
}
