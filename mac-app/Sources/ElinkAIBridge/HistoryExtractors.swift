import Foundation

struct HistoryDraft {
    var id: String
    var title: String?
    var directory: String?
    var model: String?
    var startedAt: Date?
    var updatedAt: Date?
    /// 日志有坏行、比上次归档时短，或由别的格式迁移而来，缺少的消息不代表用户撤销了它们。
    var isDamaged = false
    private(set) var messages: [HistoryMessage] = []
    private var hasUser = false

    init(id: String) { self.id = id }

    mutating func append(_ role: HistoryMessage.Role, _ text: String?, at date: Date?) {
        guard let text, !text.allSatisfy(\.isWhitespace) else { return }
        messages.append(HistoryMessage(seq: messages.count, role: role, sentAt: date, text: text))
        if role == .user { hasUser = true }
    }

    mutating func appendUser(_ text: String?, at date: Date?, origin: HistoryOrigin?) {
        let body = HistoryExtractors.userText(text, origin: origin, firstPrompt: !hasUser)
        append(.user, body, at: date)
    }

    func conversation(key: HistoryKey, origin: HistoryOrigin?, modified: Date) -> HistoryArchive.Conversation? {
        guard !messages.isEmpty else { return nil }
        let firstPrompt = messages.first { $0.role == .user }?.text
        let fallbackTitle = firstPrompt?.split(whereSeparator: \.isNewline).first.map { String($0.prefix(120)) }
        let dates = messages.compactMap(\.sentAt)
        let started = startedAt ?? dates.min() ?? modified
        let updated = max(updatedAt ?? dates.max() ?? modified, dates.max() ?? started, started)
        let session = HistorySession(key: key, title: title ?? fallbackTitle ?? id,
                                     projectDirectory: directory, model: model, startedAt: started,
                                     updatedAt: updated, continuedFrom: origin)
        return HistoryArchive.Conversation(session: session, messages: messages)
    }
}

enum HistoryExtractors {
    typealias Object = [String: Any]
    typealias OriginLookup = (String) -> HistoryOrigin?

    static func object(_ data: Data) throws -> Object {
        guard let object = try JSONSerialization.jsonObject(with: data) as? Object else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return object
    }

    static func lines(_ file: URL, containing: [String] = [], _ body: (Object) throws -> Void) throws {
        try JSONLines.read(file, containing: containing) { data, complete in
            guard complete, let record = try? object(data) else { return }
            try body(record)
        }
    }

    static func text(_ content: Any?, untypedParts: Bool = false, outputParts: Bool = false) -> String? {
        if let content = content as? String { return content }
        guard let parts = content as? [Object] else { return nil }
        return parts.compactMap { part -> String? in
            let type = part["type"] as? String
            guard part["thought"] as? Bool != true,
                  type == "text" || outputParts && type == "output_text" || untypedParts && type == nil else { return nil }
            return part["text"] as? String
        }.joined()
    }

    static func leadingBlock(_ text: String, tag: String) -> (body: Substring, remainder: Substring)? {
        let start = text.drop(while: \.isWhitespace)
        let opening = "<\(tag)>"
        guard start.hasPrefix(opening) else { return nil }
        let body = start.dropFirst(opening.count)
        guard let closing = body.range(of: "</\(tag)>") else { return nil }
        return (body[..<closing.lowerBound], body[closing.upperBound...])
    }

    fileprivate static func userText(_ text: String?, origin: HistoryOrigin?, firstPrompt: Bool) -> String? {
        // 续接标记只证明首条用户消息可能带有 elink 注入的历史。
        guard let text, origin != nil, firstPrompt,
              let block = leadingBlock(text, tag: "elink-history") else { return text }
        return String(block.remainder.drop(while: { $0 == "\n" || $0 == "\r\n" }))
    }

    private enum ClaudeDecision: Error { case automated }

    static func claude(_ file: URL, origin: OriginLookup) throws -> HistoryDraft? {
        var draft = HistoryDraft(id: file.deletingPathExtension().lastPathComponent)
        var entrypoint: String?
        var recordedID: String?
        var seen = Set<String>()
        var expectsCommandOutput = false
        do {
            try lines(file, containing: ["\"user\"", "\"assistant\"", "\"custom-title\""]) { record in
                let type = record["type"] as? String
                if type == "custom-title" {
                    draft.title = record["customTitle"] as? String ?? draft.title
                }
                guard let type, let role = HistoryMessage.Role(rawValue: type) else { return }
                if let id = record["sessionId"] as? String {
                    if let recordedID, recordedID != id { return }
                    recordedID = id
                    draft.id = id
                }
                if entrypoint == nil, let first = record["entrypoint"] as? String {
                    entrypoint = first
                    if first.hasPrefix("sdk-"), origin(draft.id) == nil { throw ClaudeDecision.automated }
                }
                guard record["isSidechain"] as? Bool != true, let message = record["message"] as? Object else { return }
                if let uuid = record["uuid"] as? String, !seen.insert(uuid).inserted { return }
                let body = text(message["content"])
                if record["isMeta"] as? Bool == true {
                    if role == .user, let body, wholeBlock(body, tag: "local-command-caveat") {
                        expectsCommandOutput = true
                    }
                    return
                }
                guard record["isCompactSummary"] as? Bool != true,
                      record["isVisibleInTranscriptOnly"] as? Bool != true else { return }
                draft.directory = draft.directory ?? AgentSession.localDirectory(record["cwd"] as? String)
                if let model = message["model"] as? String, model != "<synthetic>" { draft.model = model }
                let date = StatusService.timestamp(record["timestamp"])
                if role == .user {
                    let kind = (record["origin"] as? Object)?["kind"] as? String
                    if kind == "task-notification" { return }
                    if let body {
                        if kind == nil, wholeBlock(body, tag: "task-notification") { return }
                        if entireBlocks(body, tags: ["bash-input", "bash-stdout", "bash-stderr"]) != nil { return }
                        if let command = claudeCommand(body) {
                            draft.appendUser(command, at: date, origin: origin(draft.id))
                            return
                        }
                    }
                    // 本地命令结果紧随 CLI 的提示或命令描述，单独出现的同名用户标签仍保留。
                    if let body, expectsCommandOutput,
                       ["local-command-stdout", "local-command-stderr"].contains(where: { wholeBlock(body, tag: $0) }) {
                        expectsCommandOutput = false
                        return
                    }
                    if let body, !body.allSatisfy(\.isWhitespace) { expectsCommandOutput = false }
                    draft.appendUser(body, at: date, origin: origin(draft.id))
                } else {
                    draft.append(role, body, at: date)
                }
            }
        } catch ClaudeDecision.automated {
            return nil
        }
        return draft
    }

    private static func wholeBlock(_ text: String, tag: String) -> Bool {
        leadingBlock(text, tag: tag)?.remainder.allSatisfy(\.isWhitespace) == true
    }

    private static func entireBlocks(_ text: String, tags: [String]) -> [(tag: String, body: Substring)]? {
        var rest = text
        var blocks: [(String, Substring)] = []
        while !rest.allSatisfy(\.isWhitespace) {
            guard let match = tags.lazy.compactMap({ tag in
                leadingBlock(rest, tag: tag).map { (tag, $0) }
            }).first else { return nil }
            blocks.append((match.0, match.1.body))
            rest = String(match.1.remainder)
        }
        return blocks.isEmpty ? nil : blocks
    }

    private static func claudeCommand(_ text: String) -> String? {
        guard let blocks = entireBlocks(text, tags: ["command-name", "command-message", "command-args"]),
              Set(blocks.map(\.tag)).count == blocks.count,
              let name = blocks.first(where: { $0.tag == "command-name" })?.body,
              let message = blocks.first(where: { $0.tag == "command-message" })?.body,
              name.hasPrefix("/"), name.dropFirst() == message.drop(while: { $0 == "/" }) else { return nil }
        let args = blocks.first { $0.tag == "command-args" }?.body
        guard let args, !args.allSatisfy(\.isWhitespace) else { return "" }
        return String(name) + " " + args
    }

    static func antigravity(_ file: URL, id: String, origin: OriginLookup) throws -> HistoryDraft {
        var draft = HistoryDraft(id: id)
        draft.directory = AntigravityWorkspace.directory(for: file)
        try lines(file, containing: ["\"USER_INPUT\"", "\"PLANNER_RESPONSE\""]) { record in
            guard record["source"] as? String != "SYSTEM",
                  let content = record["content"] as? String else { return }
            let date = StatusService.timestamp(record["created_at"])
            switch record["type"] as? String {
            case "USER_INPUT":
                // 用户输入有外层边界，里面的标签可以是用户正在讨论的代码。
                let start = content.drop(while: \.isWhitespace)
                guard start.hasPrefix("<USER_REQUEST>") else { return }
                guard let closing = start.range(of: "</USER_REQUEST>", options: .backwards) else {
                    // 完整日志也可能含截断的请求。来源明确时保留现存原文和未配对标签。
                    if record["source"] as? String == "USER_EXPLICIT" {
                        draft.appendUser(content, at: date, origin: origin(id))
                    }
                    return
                }
                let wrapped = start.dropFirst("<USER_REQUEST>".count)[..<closing.lowerBound]
                let body = unwrapLines(wrapped)
                let request = body.dropFirst("/plan ".count)
                let cleaned = body.hasPrefix("/plan ") && !request.allSatisfy(\.isWhitespace) ? String(request) : body
                draft.appendUser(cleaned, at: date, origin: origin(id))
            case "PLANNER_RESPONSE":
                draft.model = record["model"] as? String ?? draft.model
                draft.append(.assistant, content, at: date)
            default: break
            }
        }
        return draft
    }

    private static func unwrapLines(_ body: Substring) -> String {
        var body = body
        if body.first?.isNewline == true { body = body.dropFirst() }
        if body.last?.isNewline == true { body = body.dropLast() }
        return String(body)
    }

    static func gemini(_ file: URL, projectFile: URL, origin: OriginLookup) throws -> HistoryDraft {
        var records: [Object] = []
        var isDamaged = false
        if file.pathExtension == "json" {
            var root = try object(Data(contentsOf: file))
            // 补齐旧 .json 未提供的消息 ID，保留顺序并使用同一套重放规则。
            if let messages = root["messages"] as? [Object] {
                root["messages"] = messages.map { message in
                    guard message["id"] == nil else { return message }
                    var message = message
                    message["id"] = UUID().uuidString
                    return message
                }
            }
            root["sessionId"] = root["sessionId"] as? String ?? file.deletingPathExtension().lastPathComponent
            records = [root]
        } else {
            try JSONLines.read(file) { data, complete in
                if complete, let record = try? object(data) { records.append(record) } else { isDamaged = true }
            }
        }
        let (meta, messages) = SessionScanner.replayGeminiLog(records)
        let id = meta["sessionId"] as? String ?? file.deletingPathExtension().lastPathComponent
        var draft = HistoryDraft(id: id)
        draft.isDamaged = isDamaged
        draft.title = meta["summary"] as? String ?? meta["title"] as? String
        draft.startedAt = StatusService.timestamp(meta["startTime"])
        draft.updatedAt = StatusService.timestamp(meta["lastUpdated"])
        if let directories = meta["directories"] as? [String], directories.count == 1 {
            draft.directory = AgentSession.localDirectory(directories.first)
        }
        if draft.directory == nil, let directory = try? String(contentsOf: projectFile, encoding: .utf8) {
            draft.directory = AgentSession.localDirectory(directory.trimmingCharacters(in: .newlines))
        }
        for message in messages {
            let date = StatusService.timestamp(message["timestamp"])
            switch message["type"] as? String {
            case "user":
                let body = text(message["displayContent"], untypedParts: true) ?? geminiUserText(message["content"])
                draft.appendUser(body, at: date, origin: origin(id))
            case "gemini":
                draft.model = message["model"] as? String ?? draft.model
                draft.append(.assistant, text(message["content"], untypedParts: true), at: date)
            default: break
            }
        }
        return draft
    }

    private static func geminiUserText(_ content: Any?) -> String? {
        func withoutEnvironment(_ text: String) -> String {
            // 这段固定前言来自 CLI 的环境快照，用户单独写的同名标签仍是正文。
            guard let block = leadingBlock(text, tag: "session_context"),
                  block.body.drop(while: \.isWhitespace)
                    .hasPrefix("This is the Gemini CLI. We are setting up the context for our chat.") else { return text }
            return String(block.remainder)
        }
        guard let parts = content as? [Object] else { return (content as? String).map(withoutEnvironment) }
        return parts.enumerated().compactMap { index, part in
            guard let value = text([part], untypedParts: true) else { return nil }
            // BeforeAgent hook 由 CLI 作为独立段追加在用户输入后面。
            if index > 0, leadingBlock(value, tag: "hook_context")?.remainder.allSatisfy(\.isWhitespace) == true {
                return nil
            }
            return withoutEnvironment(value)
        }.joined()
    }

    private struct GrokText: Hashable {
        let role: HistoryMessage.Role
        let text: String

        init(_ role: HistoryMessage.Role, _ text: String) {
            self.role = role
            self.text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func grokUpdateDates(_ file: URL, sessionID: String) -> [GrokText: [Date]] {
        var dates: [GrokText: [Date]] = [:]
        var assistant: (prompt: String, chunk: String?, text: String, date: Date?)?
        func flush() {
            if let assistant, let date = assistant.date, !assistant.text.isEmpty {
                dates[GrokText(.assistant, assistant.text), default: []].append(date)
            }
            assistant = nil
        }

        // ACP 的正文片段由 promptId/chunkId 标识。仅合并连续片段，再按完整正文唯一匹配。
        try? lines(file) { record in
            guard let params = record["params"] as? Object, params["sessionId"] as? String == sessionID,
                  let update = params["update"] as? Object,
                  let body = update["content"] as? Object, body["type"] as? String == "text",
                  let text = body["text"] as? String else { flush(); return }
            let date: Date?
            if let micros = record["timestamp_us"] as? Double, micros > 0 {
                date = Date(timeIntervalSince1970: micros / 1_000_000)
            } else {
                date = (record["timestamp"] as? Double).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
            }
            switch update["sessionUpdate"] as? String {
            case "user_message_chunk":
                flush()
                if let date { dates[GrokText(.user, text), default: []].append(date) }
            case "agent_message_chunk":
                let meta = params["_meta"] as? Object
                guard let prompt = meta?["promptId"] as? String else { flush(); return }
                let chunk = meta?["chunkId"] as? String
                if let current = assistant, current.prompt == prompt, current.chunk == chunk, chunk != nil {
                    assistant?.text += text
                } else {
                    flush()
                    assistant = (prompt, chunk, text, date)
                }
            default: flush()
            }
        }
        flush()
        return dates
    }

    /// 真人提问的正文；不是提问时返回 nil，没写完整的提问返回空字符串。
    static func grokQuery(_ content: String) -> String? {
        let query = (leadingBlock(content, tag: "timestamp").map { String($0.remainder) } ?? content)
            .drop(while: \.isWhitespace)
        // 真人提问的标签各占一行。CLI 注入的后续指令写在同一行，环境说明没有这个标签。
        let opening = "<user_query>\n", closing = "\n</user_query>"
        guard query.hasPrefix(opening) else { return nil }
        let body = query.dropFirst(opening.count)
        // 提问里可以有同名标签，因此取最后一个结束标记。后面附有技能正文等内容时，取紧跟着附件的那个。
        guard let last = body.range(of: closing, options: .backwards) else { return "" }
        let end = body[last.upperBound...].allSatisfy(\.isWhitespace) ? last
            : body.range(of: closing + "\n<manually_attached_skills>") ?? body.range(of: closing + "\n<") ?? last
        return String(body[..<end.lowerBound])
    }

    /// Grok 2 的会话：正文在 agent-transcripts，标题、目录和时间在 agent-host/sessions/<ID>。
    static func grokHost(_ file: URL, session: URL, origin: OriginLookup) throws -> HistoryDraft {
        func value(_ name: String) -> String? {
            (try? String(contentsOf: session.appendingPathComponent(name), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func date(_ milliseconds: Any?) -> Date? {
            (milliseconds as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        }
        let meta = try? object(Data(contentsOf: session.appendingPathComponent("meta.json")))
        let id = session.lastPathComponent
        var draft = HistoryDraft(id: id)
        draft.title = meta?["title"] as? String
        draft.directory = AgentSession.localDirectory((meta?["workspacePaths"] as? [String])?.first)
        draft.model = value("grok-session-model")
        draft.startedAt = StatusService.timestamp(value("grok-imported-created-at")) ?? date(meta?["createdAtMs"])
        draft.updatedAt = date(meta?["updatedAtMs"])
        draft.isDamaged = meta?["origin"] as? String != "host-native"

        let sent = DateFormatter()
        sent.locale = Locale(identifier: "en_US_POSIX")
        sent.dateFormat = "EEEE, MMM d, yyyy, h:mm a (O)"
        var lastQuery: String?
        var afterContext = false
        try JSONLines.read(file) { data, complete in
            guard complete, let record = try? object(data), record["role"] is String,
                  let message = record["message"] as? Object else { draft.isDamaged = true; return }
            guard let content = text(message["content"]) else { return }
            guard record["role"] as? String == "user" else {
                if record["role"] as? String == "assistant" { draft.append(.assistant, content, at: nil) }
                afterContext = false
                return
            }
            let stamp = leadingBlock(content, tag: "timestamp")
            guard let query = grokQuery(content) else { afterContext = stamp == nil; return }
            defer { lastQuery = content; afterContext = false }
            // 压缩上下文后，CLI 在环境说明后面重写一遍当前提问。
            if afterContext, content == lastQuery { return }
            draft.appendUser(query,
                             at: stamp.flatMap { sent.date(from: $0.body.replacingOccurrences(of: "UTC", with: "GMT")) },
                             origin: origin(id))
        }
        return draft
    }

    static func grok(_ file: URL, summary: URL, origin: OriginLookup) throws -> HistoryDraft {
        let meta = try? object(Data(contentsOf: summary))
        let info = meta?["info"] as? Object
        let id = info?["id"] as? String ?? file.deletingLastPathComponent().lastPathComponent
        var draft = HistoryDraft(id: id)
        draft.title = meta?["generated_title"] as? String
        draft.directory = AgentSession.localDirectory(info?["cwd"] as? String)
        draft.model = meta?["current_model_id"] as? String
        draft.startedAt = StatusService.timestamp(meta?["created_at"])
        draft.updatedAt = StatusService.timestamp(meta?["updated_at"])
        var messages: [(HistoryMessage.Role, String, Date?)] = []
        try lines(file, containing: ["\"user\"", "\"user_query\"", "\"assistant\""]) { record in
            guard record["synthetic_reason"] == nil || record["synthetic_reason"] is NSNull,
                  let content = text(record["content"]) else { return }
            let date = StatusService.timestamp(record["timestamp"])
            switch record["type"] as? String {
            case "user", "user_query":
                guard leadingBlock(content, tag: "user_info") == nil else { return }
                let start = content.drop(while: \.isWhitespace)
                if start.hasPrefix("<user_query>"),
                   let closing = start.range(of: "</user_query>", options: .backwards) {
                    let body = start.dropFirst("<user_query>".count)[..<closing.lowerBound]
                    messages.append((.user, unwrapLines(body), date))
                } else {
                    messages.append((.user, content, date))
                }
            case "assistant":
                draft.model = record["model_id"] as? String ?? draft.model
                messages.append((.assistant, content, date))
            default: break
            }
        }
        let counts = Dictionary(grouping: messages) { GrokText($0.0, $0.1) }
        let updates = file.deletingLastPathComponent().appendingPathComponent("updates.jsonl")
        let dates = grokUpdateDates(updates, sessionID: id)
        for (role, body, timestamp) in messages {
            let key = GrokText(role, body)
            let matches = dates[key]
            let date = timestamp ?? (counts[key]?.count == 1 && matches?.count == 1 ? matches?.first : nil)
            if role == .user { draft.appendUser(body, at: date, origin: origin(id)) }
            else { draft.append(role, body, at: date) }
        }
        return draft
    }
}
