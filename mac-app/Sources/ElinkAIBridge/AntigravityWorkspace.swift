import Foundation
import SQLite3

enum AntigravityWorkspace {
    static func database(for transcript: URL) -> URL {
        let conversation = transcript.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        return conversation.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("conversations/\(conversation.lastPathComponent).db")
    }

    static func directory(for transcript: URL) -> String? {
        let file = database(for: transcript)
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        // 仅取已落盘的工作区快照，不创建 WAL 或共享内存文件。
        guard sqlite3_open_v2(file.absoluteString + "?immutable=1", &db,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else { return nil }

        // 仅读取会话级元数据的前缀，不从消息正文或工具访问过的文件猜测项目。
        let sql = "SELECT substr(data, 1, 65536) FROM trajectory_metadata_blob WHERE id = 'main'"
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_step(statement) == SQLITE_ROW,
              let bytes = sqlite3_column_blob(statement, 0) else { return nil }
        return directory(metadata: Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0))))
    }

    // 当前 Antigravity CLI 的 protobuf 首字段是工作区，内含两份本地 URI。
    // 只接受已知格式且两者一致的单目录记录，格式变化时退回会话标题。
    static func directory(metadata: Data) -> String? {
        func field(_ tag: UInt8, from data: inout Data) -> Data? {
            guard data.popFirst() == tag else { return nil }
            var length = 0
            for shift in [0, 7, 14] {
                guard let byte = data.popFirst() else { return nil }
                length |= Int(byte & 0x7f) << shift
                if byte < 0x80 {
                    guard length <= data.count else { return nil }
                    defer { data.removeFirst(length) }
                    return data.prefix(length)
                }
            }
            return nil
        }

        var data = metadata
        guard var workspace = field(0x0a, from: &data), data.first != 0x0a,
              let uri = field(0x0a, from: &workspace),
              field(0x12, from: &workspace) == uri,
              let text = String(data: uri, encoding: .utf8), text.hasPrefix("file:///"),
              let url = URL(string: text), url.query == nil, url.fragment == nil,
              url.path.hasPrefix("/") else { return nil }
        return AgentSession.localDirectory(url.path)
    }
}
