import Foundation

package enum HarnessEvent: Equatable, Sendable {
    case session(String)
    case delta(String, String)
    case message(String, String)
    case fallback(String)
    case completed
    case error(String)
}

package enum HarnessID: String, CaseIterable, Codable, Sendable {
    case claude, codex, agy, grok

    package func arguments(resume: String?, promptFile: String?, model: String? = nil,
                           role: HarnessRole? = nil) -> [String] {
        let model = model.map { ["--model", $0] } ?? []
        func flag(_ name: String) -> [String] { resume.map { [name, $0] } ?? [] }
        let edit = role == .implement
        switch self {
        case .claude:
            let tools = edit ? "Read,Grep,Glob,Edit,Write" : "Read,Grep,Glob"
            let options = role == nil ? [] : ["--disable-slash-commands", "--no-session-persistence",
                                               "--setting-sources", "user", "--no-chrome"]
            return options + ["-p"] + model + flag("--resume") + ["--output-format", "stream-json", "--verbose",
                "--include-partial-messages", "--permission-mode", edit ? "acceptEdits" : "manual", "--permission-prompts", "none",
                // 用户预先允许的规则、MCP 工具和 hook 都不会询问，只读只能靠限定工具。
                "--tools", role == nil ? "Read,Grep,Glob,WebSearch,WebFetch" : tools, "--strict-mcp-config",
                "--settings", #"{"disableAllHooks":true}"#]
        case .codex:
            if role != nil {
                return ["app-server", "--stdio", "--disable", "hooks", "--disable", "multi_agent",
                        "--disable", "apps", "--disable", "memories", "--disable", "shell_snapshot",
                        "-c", "web_search=\"disabled\""]
            }
            return ["exec", "-s", "read-only", "-c", "approval_policy=\"never\"", "-c", "features.hooks=false"] + model
                + (resume.map { ["resume", "--json", $0] } ?? ["--json"]) + ["-"]
        case .agy:
            let options = role == nil ? [] : ["--no-server", "--disable-slash-commands"]
            return options + model + flag("--conversation") + ["--output-format", "stream-json", "--input-format", "stream-json",
                                             "--mode", edit ? "accept-edits" : "plan", "--sandbox"]
        case .grok:
            let options = role == nil ? [] : ["--disable-web-search", "--no-memory", "--no-subagents"]
            return options + model + flag("--resume") + ["--output-format", "stream-json", "--prompt-file", promptFile ?? "",
                                      "--permission-mode", edit ? "acceptEdits" : "plan", "--sandbox", edit ? "enabled" : "read-only"]
        }
    }

    package func stdin(_ prompt: String) throws -> Data {
        switch self {
        case .grok: return Data()
        case .agy:
            return try JSONSerialization.data(withJSONObject: [
                "event": "user", "message": ["content": [["type": "text", "text": prompt]]],
            ]) + Data([10])
        case .claude, .codex: return Data(prompt.utf8)
        }
    }

    package func parse(_ line: Data) -> [HarnessEvent] {
        guard let row = try? JSONSerialization.jsonObject(with: line) as? JSON else { return [] }
        return parse(row)
    }

    func parse(_ row: [String: Any]) -> [HarnessEvent] {
        let events: [HarnessEvent]
        switch self {
        case .claude: events = Self.claudeEvents(row)
        case .codex: events = Self.codexEvents(row)
        case .agy: events = Self.agyEvents(row)
        case .grok: events = Self.grokEvents(row)
        }
        return events.filter {
            if case let .session(id) = $0 { return Self.validID(id) }
            return true
        }
    }

    package static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.first != "-" && id.first != "."
            && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    private typealias JSON = [String: Any]

    private static func assistantText(_ content: Any?) -> String? {
        if let text = content as? String { return text }
        guard let parts = content as? [JSON] else { return nil }
        return parts.compactMap {
            $0["thought"] as? Bool != true && $0["type"] as? String == "text" ? $0["text"] as? String : nil
        }.joined()
    }

    private static func claudeEvents(_ row: JSON) -> [HarnessEvent] {
        if let parent = row["parent_tool_use_id"], !(parent is NSNull), (parent as? String) != "" { return [] }
        var result = session(row["session_id"])
        let message = row["message"] as? JSON
        switch row["type"] as? String {
        case "stream_event":
            guard let event = row["event"] as? JSON, let delta = event["delta"] as? JSON,
                  delta["type"] as? String == "text_delta", let text = delta["text"] as? String else { break }
            result.append(.delta(row["api_message_id"] as? String ?? "", text))
        case "assistant":
            if let text = assistantText(message?["content"]), !text.isEmpty {
                result.append(.message(message?["id"] as? String ?? "", text))
            }
        case "result":
            if row["is_error"] as? Bool == true, let text = row["result"] as? String, !text.isEmpty {
                result.append(.error(text))
            } else {
                result += terminal(row, response: "result")
            }
        case "error": result.append(.error(errorText(row)))
        default: break
        }
        return result
    }

    private static func codexEvents(_ row: JSON) -> [HarnessEvent] {
        switch row["type"] as? String {
        case "thread.started": return session(row["thread_id"])
        case "item.completed":
            guard let item = row["item"] as? JSON, item["type"] as? String == "agent_message",
                  let text = item["text"] as? String else { return [] }
            return [.message(item["id"] as? String ?? "", text)]
        case "turn.completed": return [.completed]
        case "turn.failed": return [.error(errorText(row))]
        case "error":
            let message = errorText(row)
            let retry = message.range(of: #"^Reconnecting\.\.\.\s+\d+/\d+\b"#,
                                      options: [.regularExpression, .caseInsensitive]) != nil
            return retry ? [] : [.error(message)]
        default: return []
        }
    }

    private static func agyEvents(_ row: JSON) -> [HarnessEvent] {
        switch row["event"] as? String {
        case "init": return session(row["conversation_id"])
        case "step_update":
            guard let step = row["step_update"] as? JSON, step["step_type"] as? String == "agent_response",
                  let text = step["text_delta"] as? String else { return [] }
            return [.delta(String(step["step_index"] as? Int ?? 0), text)]
        case "result":
            guard let result = row["result"] as? JSON else { return [] }
            return session(result["conversation_id"]) + terminal(result, response: "response")
        default: return []
        }
    }

    private static func grokEvents(_ row: JSON) -> [HarnessEvent] {
        let id = session(row["session_id"])
        switch row["type"] as? String {
        case "assistant":
            let message = row["message"] as? JSON
            guard let text = assistantText(message?["content"] ?? row["content"]), !text.isEmpty else { return id }
            return id + [.message(message?["id"] as? String ?? "", text)]
        case "result": return id + terminal(row, response: "result")
        case "error": return id + [.error(errorText(row))]
        default: return id
        }
    }

    private static func session(_ value: Any?) -> [HarnessEvent] {
        (value as? String).map { [.session($0)] } ?? []
    }

    private static func terminal(_ row: JSON, response: String) -> [HarnessEvent] {
        if row["is_error"] as? Bool == true || (row["status"] as? String).map({ $0 != "SUCCESS" }) == true {
            return [.error(errorText(row))]
        }
        return (row[response] as? String).map { [.fallback($0), .completed] } ?? [.completed]
    }

    private static func errorText(_ row: JSON) -> String {
        (row["error"] as? JSON)?["message"] as? String ?? row["error"] as? String
            ?? row["message"] as? String ?? row["result"] as? String
            ?? (row["errors"] as? [String])?.joined(separator: "\n")
            ?? "CLI error"
    }
}

package struct HarnessAnswer {
    package init() {}
    private var order: [String] = []
    private var parts: [String: String] = [:]
    private var streaming: Set<String> = []

    package var text: String { order.compactMap { parts[$0] }.joined(separator: "\n") }

    package mutating func apply(_ event: HarnessEvent) {
        switch event {
        case let .delta(id, text):
            if parts[id] == nil { order.append(id) }
            streaming.insert(id)
            parts[id, default: ""] += text
        case let .message(id, text):
            let key = parts[id] == nil && streaming.contains("") ? "" : id
            let hadDeltas = streaming.remove(key) != nil
            if key.isEmpty, let last = order.last, parts[last] == text { return }
            if parts[key] == nil { order.append(key) }
            if let old = parts[key], !hadDeltas, old != text, !old.hasPrefix(text), !text.hasPrefix(old) {
                parts[key] = old + "\n" + text
            } else if !(parts[key]?.hasPrefix(text) ?? false) {
                parts[key] = text
            }
        case let .fallback(text):
            if order.isEmpty && !text.isEmpty {
                order.append("")
                parts[""] = text
            }
        case let .error(message):
            let error = message.trimmingCharacters(in: .whitespacesAndNewlines)
            if !error.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines) == error {
                order.removeAll()
                parts.removeAll()
                streaming.removeAll()
            } else if let last = order.last, !error.isEmpty,
                      parts[last]?.trimmingCharacters(in: .whitespacesAndNewlines) == error {
                order.removeLast()
                parts.removeValue(forKey: last)
                streaming.remove(last)
            }
        default: break
        }
    }
}
