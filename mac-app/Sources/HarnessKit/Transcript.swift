import Foundation

package enum HarnessRole: String, Codable, Sendable { case plan, implement, review }

/// 仅由 stdout 读取者追加，管道排空后由等待进程的线程收尾。
package final class OutputLines {
    private var buffer = Data()
    private let receive: (Data) -> Void

    package init(_ receive: @escaping (Data) -> Void) { self.receive = receive }

    package func append(_ chunk: Data) {
        var start = chunk.startIndex
        while let newline = chunk[start...].firstIndex(of: 10) {
            buffer.append(contentsOf: chunk[start..<newline])
            finish()
            start = newline + 1
        }
        buffer.append(contentsOf: chunk[start...])
    }

    package func finish() {
        if !buffer.isEmpty { receive(buffer) }
        buffer.removeAll(keepingCapacity: true)
    }
}

package enum HarnessFailure: String, Error, LocalizedError {
    case malformed, missingEnd, duplicateEnd, rejected, truncated, empty, cancelled, failed, limit
    package var errorDescription: String? { "CLI · \(rawValue)" }
}

/// 历史界面可以显示部分输出。工作流必须检查原始行，包括历史解析器会忽略的行。
package struct Transcript {
    private let cli: HarnessID
    private var answer = ""
    private var deltaID: String?
    private var ended = false
    private var failure: HarnessFailure?
    private var pendingTools: Set<String> = []
    private var completedSteps: Set<Int> = []
    package private(set) var session: String?
    package private(set) var model: String?
    package private(set) var tools = 0

    package init(_ cli: HarnessID) { self.cli = cli }

    package mutating func consume(_ line: Data) {
        guard failure == nil, !line.allSatisfy({ [9, 13, 32].contains($0) }) else { return }
        guard let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let kind = row[cli == .agy ? "event" : "type"] as? String else {
            failure = .malformed
            return
        }
        if let parent = row["parent_tool_use_id"], !(parent is NSNull), parent as? String != "" { return }
        let terminal = cli == .codex ? kind == "turn.completed" : kind == "result"
        if ended {
            failure = terminal ? .duplicateEnd : .malformed
            return
        }
        if kind == "turn.failed" || kind == "error" {
            if cli == .codex, kind == "error", cli.parse(row).isEmpty { return } // 明确的重连通知
            failure = .rejected
            return
        }
        if terminal {
            let result = cli == .agy ? row["result"] as? [String: Any] : row
            guard let result, Self.noFailure(row), Self.noFailure(result) else {
                failure = .rejected
                return
            }
            switch cli {
            case .claude, .grok:
                // JSON 数字 0 也能桥接为 Bool，不能将它当成显式布尔值。
                guard let flag = result["is_error"] as? NSNumber,
                      CFGetTypeID(flag) == CFBooleanGetTypeID(), !flag.boolValue,
                      (cli == .claude && result["subtype"] == nil) || result["subtype"] as? String == "success" else {
                    failure = .rejected
                    return
                }
            case .agy:
                guard result["status"] as? String == "SUCCESS" else { failure = .rejected; return }
            case .codex: break
            }
        } else {
            let known: Bool
            switch cli {
            case .claude, .grok:
                known = ["system", "assistant", "user", "stream_event", "rate_limit_event", "tool_progress",
                         "tool_use_summary", "init", "usage", "thinking"].contains(kind)
            case .codex:
                known = ["thread.started", "turn.started", "item.started", "item.updated", "item.completed"].contains(kind)
            case .agy:
                known = ["init", "step_update"].contains(kind)
            }
            guard known else { failure = .malformed; return }
        }

        if let value = (row["message"] as? [String: Any])?["model"] as? String ?? row["model"] as? String {
            model = value
        }
        if cli == .codex, kind == "item.completed", let item = row["item"] as? [String: Any],
           item["phase"] as? String == "commentary" { return }
        // Claude Code 可直接返回工具结果。只计已发起且尚未消费的调用，重复结果不延长空闲限时。
        if cli == .claude, let blocks = (row["message"] as? [String: Any])?["content"] as? [[String: Any]] {
            for block in blocks {
                if kind == "assistant", block["type"] as? String == "tool_use",
                   let id = block["id"] as? String, !id.isEmpty {
                    pendingTools.insert(id)
                } else if kind == "user", block["type"] as? String == "tool_result",
                          let id = block["tool_use_id"] as? String, pendingTools.remove(id) != nil {
                    tools += 1
                }
            }
        }
        if kind == "step_update", let step = row["step_update"] as? [String: Any],
           step["step_type"] as? String == "tool", step["state"] as? String == "DONE",
           let index = step["step_index"] as? Int, completedSteps.insert(index).inserted {
            tools += 1
        }
        if (kind == "item.completed" && (row["item"] as? [String: Any])?["type"] as? String == "command_execution")
            || kind == "tool_use_summary" { tools += 1 }
        for event in cli.parse(row) {
            switch event {
            case let .session(id):
                if session != nil && session != id { failure = .malformed }
                session = id
            case .completed: ended = true
            case .error: failure = .rejected
            case let .delta(id, text):
                if deltaID != id { deltaID = id; answer = "" }
                answer += text
            case let .message(_, text):
                deltaID = nil
                answer = text
            case let .fallback(text):
                // 独审与规划只取最后一条回答。终态正文和已收到的回答相悖时不采信任一份。
                let final = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let message = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                guard message.isEmpty || message == final else { failure = .rejected; return }
                answer = final
            }
        }
        if terminal && !ended { failure = .rejected }
    }

    private static func noFailure(_ row: [String: Any]) -> Bool {
        if let error = row["error"], !(error is NSNull) { return false }
        if let errors = row["errors"], !(errors is NSNull), (errors as? [Any])?.isEmpty != true { return false }
        if let status = row["status"], status as? String != "SUCCESS" { return false }
        if let value = row["is_error"] {
            guard let flag = value as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID(), !flag.boolValue else {
                return false
            }
        }
        return true
    }

    package func finish(exit: Int32, cancelled: Bool, drained: Bool) throws -> String {
        guard !cancelled else { throw HarnessFailure.cancelled }
        guard drained else { throw HarnessFailure.truncated }
        guard exit == 0 else { throw HarnessFailure.failed }
        if let failure { throw failure }
        guard ended else { throw HarnessFailure.missingEnd }
        let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw HarnessFailure.empty }
        return text
    }
}
