import Foundation

enum HistoryChatEvent: Equatable {
    case session(String)
    case delta(String, String)
    case message(String, String)
    case fallback(String)
    case completed
    case error(String)
}

enum HistoryChatCLI: String, CaseIterable {
    case claude, codex, agy, grok

    init(provider: HistoryProvider) {
        switch provider {
        case .claude: self = .claude
        case .codex: self = .codex
        case .antigravity, .gemini: self = .agy
        case .grok: self = .grok
        }
    }

    var provider: HistoryProvider {
        switch self {
        case .claude: return .claude
        case .codex: return .codex
        case .agy: return .antigravity
        case .grok: return .grok
        }
    }

    func executable() -> String? {
        switch self {
        case .claude: return ClaudeDelegatedRefresh.claudeBinary() ?? UsageFetcher.cliBinary(rawValue, candidates: [])
        case .agy: return UsageFetcher.antigravityBinary()
        case .codex, .grok:
            let candidates = ["~/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
                .map { "\($0)/\(rawValue)" }
            return UsageFetcher.cliBinary(rawValue, candidates: candidates)
        }
    }

    func arguments(resume: String?, promptFile: String?, model: String? = nil) -> [String] {
        let model = model.map { ["--model", $0] } ?? []
        func flag(_ name: String) -> [String] { resume.map { [name, $0] } ?? [] }
        switch self {
        case .claude:
            return ["-p"] + model + flag("--resume") + ["--output-format", "stream-json", "--verbose",
                "--include-partial-messages", "--permission-mode", "manual", "--permission-prompts", "none",
                // 用户预先允许的规则、MCP 工具和 hook 都不会询问，只读只能靠限定工具。
                "--tools", "Read,Grep,Glob,WebSearch,WebFetch", "--strict-mcp-config",
                "--settings", #"{"disableAllHooks":true}"#]
        case .codex:
            return ["exec", "-s", "read-only", "-c", "approval_policy=\"never\"", "-c", "features.hooks=false"] + model
                + (resume.map { ["resume", "--json", $0] } ?? ["--json"]) + ["-"]
        case .agy:
            return model + flag("--conversation") + ["--output-format", "stream-json", "--input-format", "stream-json",
                                             "--mode", "plan", "--sandbox"]
        case .grok:
            return model + flag("--resume") + ["--output-format", "stream-json", "--prompt-file", promptFile ?? "",
                                      "--permission-mode", "plan", "--sandbox", "read-only"]
        }
    }

    func stdin(_ prompt: String) throws -> Data {
        switch self {
        case .grok: return Data()
        case .agy:
            return try JSONSerialization.data(withJSONObject: [
                "event": "user", "message": ["content": [["type": "text", "text": prompt]]],
            ]) + Data([10])
        case .claude, .codex: return Data(prompt.utf8)
        }
    }

    func parse(_ line: Data) -> [HistoryChatEvent] {
        guard let row = try? HistoryExtractors.object(line) else { return [] }
        let events: [HistoryChatEvent]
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

    static func validID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && id.first != "-" && id.first != "."
            && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    /// 错误前可能有多行警告（如 Grok），界面只显示几行，从“Error:”那行开始取。
    static func failureText(_ stderr: String) -> String {
        guard let range = stderr.range(of: #"(?m)^Error: "#, options: .regularExpression) else { return stderr }
        return String(stderr[range.upperBound...])
    }

    private typealias JSON = HistoryExtractors.Object

    private static func claudeEvents(_ row: JSON) -> [HistoryChatEvent] {
        if let parent = row["parent_tool_use_id"], !(parent is NSNull), (parent as? String) != "" { return [] }
        var result = session(row["session_id"])
        let message = row["message"] as? JSON
        switch row["type"] as? String {
        case "stream_event":
            guard let event = row["event"] as? JSON, let delta = event["delta"] as? JSON,
                  delta["type"] as? String == "text_delta", let text = delta["text"] as? String else { break }
            result.append(.delta(row["api_message_id"] as? String ?? "", text))
        case "assistant":
            if let text = HistoryExtractors.text(message?["content"]), !text.isEmpty {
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

    private static func codexEvents(_ row: JSON) -> [HistoryChatEvent] {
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

    private static func agyEvents(_ row: JSON) -> [HistoryChatEvent] {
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

    private static func grokEvents(_ row: JSON) -> [HistoryChatEvent] {
        let id = session(row["session_id"])
        switch row["type"] as? String {
        case "assistant":
            let message = row["message"] as? JSON
            guard let text = HistoryExtractors.text(message?["content"] ?? row["content"]), !text.isEmpty else { return id }
            return id + [.message(message?["id"] as? String ?? "", text)]
        case "result": return id + terminal(row, response: "result")
        case "error": return id + [.error(errorText(row))]
        default: return id
        }
    }

    private static func session(_ value: Any?) -> [HistoryChatEvent] {
        (value as? String).map { [.session($0)] } ?? []
    }

    private static func terminal(_ row: JSON, response: String) -> [HistoryChatEvent] {
        if row["is_error"] as? Bool == true || (row["status"] as? String).map({ $0 != "SUCCESS" }) == true {
            return [.error(errorText(row))]
        }
        return (row[response] as? String).map { [.fallback($0), .completed] } ?? [.completed]
    }

    private static func errorText(_ row: JSON) -> String {
        (row["error"] as? JSON)?["message"] as? String ?? row["error"] as? String
            ?? row["message"] as? String ?? row["result"] as? String
            ?? (row["errors"] as? [String])?.joined(separator: "\n")
            ?? tr("CLI 未能完成回答", "The CLI could not complete the reply")
    }
}

struct HistoryChatAnswer {
    private var order: [String] = []
    private var parts: [String: String] = [:]
    private var streaming: Set<String> = []

    var text: String { order.compactMap { parts[$0] }.joined(separator: "\n") }

    mutating func apply(_ event: HistoryChatEvent) {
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

enum HistoryChatContext {
    static func prompt(_ question: String, history: [HistoryMessage], byteLimit: Int = 60_000) -> String {
        guard !history.isEmpty else { return question }
        let opening = "<elink-history>\n"
        let closing = "</elink-history>"
        func omitted(_ count: Int) -> String {
            count == 0 ? "" : tr("[已省略 \(count) 条较早消息]\n", "[\(count) earlier messages omitted]\n")
        }
        var suffix: [String] = []
        var size = opening.utf8.count + closing.utf8.count
        for message in history.reversed() {
            let escaped = message.text.replacingOccurrences(of: "</elink-history>", with: "&lt;/elink-history&gt;")
            let entry = "\(message.role.rawValue): \(escaped)\n"
            let nextSize = size + entry.utf8.count
            let note = omitted(history.count - suffix.count - 1)
            guard nextSize + note.utf8.count <= byteLimit else {
                if suffix.isEmpty {
                    let label = tr("[最近一条消息已截断]", "[Newest message truncated]")
                    let prefix = opening + note + label + "\n" + message.role.rawValue + ": "
                    let budget = byteLimit - prefix.utf8.count - closing.utf8.count - 1
                    if budget > 0 {
                        // 从 UTF-8 尾部取字节，丢掉起点处落在字符中间的续字节。
                        let tail = escaped.utf8.suffix(budget).drop(while: { $0 & 0xc0 == 0x80 })
                        return prefix + String(decoding: tail, as: UTF8.self) + "\n" + closing + "\n\n" + question
                    }
                }
                break
            }
            size = nextSize
            suffix.append(entry)
        }
        let note = omitted(history.count - suffix.count)
        guard size + note.utf8.count <= byteLimit else { return question }
        return opening + note + suffix.reversed().joined() + closing + "\n\n" + question
    }
}
