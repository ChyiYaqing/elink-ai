import Foundation

enum HistoryCodex {
    struct Thread {
        let id: String
        let source: String
        let rollout: String?
        let title: String?
        let cwd: String?
        let model: String?
        let started: Date?
        let updated: Date?

        func draft() -> HistoryDraft {
            var result = HistoryDraft(id: id)
            result.title = title
            result.directory = AgentSession.localDirectory(cwd)
            result.model = model
            result.startedAt = started
            result.updatedAt = updated
            return result
        }

        var human: Bool { source == "cli" || source == "vscode" }
    }

    static func threads(_ file: URL, id: String? = nil) throws -> [Thread] {
        try HistorySQLite.withReader(file, external: true) { db in
            let columns = Set(try HistorySQLite.query(db, "PRAGMA table_info(threads)") { $0.text(1) })
            func date(_ key: String) -> String {
                let seconds = columns.contains(key) ? key : "NULL"
                return columns.contains(key + "_ms") ? "coalesce(\(key)_ms / 1000.0, \(seconds))" : seconds
            }
            func column(_ name: String) -> String { columns.contains(name) ? name : "NULL" }
            return try HistorySQLite.query(db, """
                SELECT id, source, \(column("rollout_path")), \(column("title")), \(column("cwd")), \(column("model")),
                    \(date("created_at")), \(date("updated_at"))
                FROM threads \(id == nil ? "" : "WHERE id = ?")
                """, id.map { [.text($0)] } ?? []) { row -> Thread? in
                guard let id = row.text(0), let source = row.text(1) else { return nil }
                return Thread(id: id, source: source, rollout: row.text(2), title: row.text(3), cwd: row.text(4),
                              model: row.text(5), started: row.isNull(6) ? nil : row.date(6),
                              updated: row.isNull(7) ? nil : row.date(7))
            }.compactMap { $0 }
        }
    }

    struct Projection {
        let covered: Set<String>
        let drafts: [HistoryDraft]
    }

    static func project(_ file: URL, threads: [Thread], extract: Set<String>,
                        origin: HistoryExtractors.OriginLookup) throws -> Projection {
        try HistorySQLite.withReader(file, external: true) { db in
            var covered = Set<String>()
            var drafts: [HistoryDraft] = []
            let columns = Set(try HistorySQLite.query(db, "PRAGMA table_info(thread_items)") { $0.text(1) })
            let filter = columns.contains("item_type") ? "AND item_type IN ('userMessage', 'agentMessage', '')" : ""
            try HistorySQLite.execute(db, "BEGIN")
            for thread in threads {
                let id: [HistorySQLite.Value] = [.text(thread.id)]
                if !extract.contains(thread.id) {
                    let found = try HistorySQLite.query(db, """
                        SELECT 1 FROM thread_items WHERE thread_id = ? \(filter) LIMIT 1
                        """, id) { _ in true }
                    if !found.isEmpty { covered.insert(thread.id) }
                    continue
                }
                var draft = thread.draft()
                let rows = try HistorySQLite.query(db, """
                    SELECT item_json, created_at_ms FROM thread_items WHERE thread_id = ? \(filter)
                    ORDER BY rollout_ordinal, turn_id, item_id
                    """, id) { ($0.text(0), $0.isNull(1) ? nil : milliseconds($0.real(1))) }
                if !rows.isEmpty { covered.insert(thread.id) }
                for (json, date) in rows {
                    guard let json, let item = try? HistoryExtractors.object(Data(json.utf8)) else { continue }
                    switch item["type"] as? String {
                    case "userMessage":
                        let text = HistoryExtractors.text(item["content"])
                        draft.appendUser(text.flatMap(SessionScanner.questionReply) ?? text, at: date, origin: origin(thread.id))
                    case "agentMessage":
                        draft.append(.assistant, item["text"] as? String, at: date)
                    default: break
                    }
                }
                if !draft.messages.isEmpty { drafts.append(draft) }
            }
            try HistorySQLite.execute(db, "COMMIT")
            return Projection(covered: covered, drafts: drafts)
        }
    }

    static func rollout(_ file: URL, thread: Thread?, origin: HistoryExtractors.OriginLookup) throws -> HistoryDraft? {
        var draft = thread?.draft() ?? HistoryDraft(id: file.deletingPathExtension().lastPathComponent)
        var eligible = thread.map { $0.human || origin($0.id) != nil }
        var modernIDs = Set<String>()
        var turn: [RolloutMessage] = []
        func flushTurn() {
            // 部分版本在同一轮同时写新旧事件，现代事件带消息 ID 和完整正文。
            let modern = Set(turn.filter(\.modern).map(\.role))
            for message in turn where message.modern || !modern.contains(message.role) {
                if message.role == .user {
                    let text = SessionScanner.questionReply(message.text) ?? message.text
                    draft.appendUser(text, at: message.date, origin: origin(draft.id))
                } else {
                    draft.append(.assistant, message.text, at: message.date)
                }
            }
            turn.removeAll(keepingCapacity: true)
        }
        try HistoryExtractors.lines(file, containing: [
            "\"session_meta\"", "\"turn_context\"", "\"task_started\"", "\"task_complete\"",
            "\"item_completed\"", "\"user_message\"", "\"agent_message\"",
        ]) { record in
            guard let payload = record["payload"] as? HistoryExtractors.Object else { return }
            let date = StatusService.timestamp(record["timestamp"])
            switch record["type"] as? String {
            case "session_meta":
                guard thread == nil else { return }
                draft.id = payload["id"] as? String ?? draft.id
                let source = payload["source"] as? String
                eligible = source == "cli" || source == "vscode" || origin(draft.id) != nil
                draft.directory = AgentSession.localDirectory(payload["cwd"] as? String)
                draft.startedAt = StatusService.timestamp(payload["timestamp"]) ?? date
            case "turn_context":
                guard eligible == true else { return }
                draft.model = payload["model"] as? String ?? draft.model
                draft.directory = draft.directory ?? AgentSession.localDirectory(payload["cwd"] as? String)
            case "event_msg":
                guard eligible == true else { return }
                if ["task_started", "task_complete"].contains(payload["type"] as? String ?? "") {
                    flushTurn()
                } else if let message = rolloutMessage(payload, date: date) {
                    if let id = message.id, !modernIDs.insert(id).inserted { return }
                    turn.append(message)
                }
            default: break
            }
        }
        flushTurn()
        return eligible == true ? draft : nil
    }

    private struct RolloutMessage {
        let role: HistoryMessage.Role
        let text: String
        let date: Date?
        let modern: Bool
        let id: String?
    }

    private static func rolloutMessage(_ payload: HistoryExtractors.Object, date: Date?) -> RolloutMessage? {
        if let item = payload["item"] as? HistoryExtractors.Object, payload["type"] as? String == "item_completed" {
            let role: HistoryMessage.Role
            switch item["type"] as? String {
            case "UserMessage", "userMessage": role = .user
            case "AgentMessage", "agentMessage": role = .assistant
            default: return nil
            }
            guard let text = item["text"] as? String ?? HistoryExtractors.text(item["content"], outputParts: true),
                  !text.allSatisfy(\.isWhitespace) else { return nil }
            let completed = (payload["completed_at_ms"] as? NSNumber).map { milliseconds($0.doubleValue) }
            return RolloutMessage(role: role, text: text, date: completed ?? date,
                                  modern: true, id: item["id"] as? String)
        }
        let role: HistoryMessage.Role
        switch payload["type"] as? String {
        case "user_message": role = .user
        case "agent_message": role = .assistant
        default: return nil
        }
        guard let text = payload["message"] as? String else { return nil }
        return RolloutMessage(role: role, text: text, date: date, modern: false, id: nil)
    }

    private static func milliseconds(_ value: Double) -> Date { Date(timeIntervalSince1970: value / 1000) }
}
