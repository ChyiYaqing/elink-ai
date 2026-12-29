import Foundation

/// Grok 登记的打开着的会话 `~/.grok/active_sessions.json`。一个进程可以同时开着几个会话。
/// 这是未公开的内部格式，读不懂就当没有。
struct GrokSessionRecord: Equatable {
    let sessionID: String
    let pid: Int
    let cwd: String?

    static func load(home: URL = GrokUsage.defaultHome) -> [Self] {
        guard let data = try? Data(contentsOf: home.appendingPathComponent("active_sessions.json")),
              let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let id = row["session_id"] as? String, let pid = row["pid"] as? Int else { return nil }
            return Self(sessionID: id, pid: pid, cwd: AgentSession.localDirectory(row["cwd"] as? String))
        }
    }
}

extension SessionScanner {
    struct GrokInfo {
        var directory: String?
        var model = ""
        var prompt = ""
        var snippet = ""
        var transcript: [TranscriptEntry] = []
        var metrics = SessionMetrics()
        /// 最近一轮结束的时间，来自 `usage.json`
        var turnEnded: Date?
        /// 子代理的日志以 `turn_ended` 收尾，主会话没有这一行
        var finished = false
        /// 最后一行是不带工具调用的回答；一轮总是这样收尾。一行都没读到时，多半是回答长过了读取窗口
        var replied = true
    }

    /// 会话正文在 `projects/<项目>/agent-transcripts/<ID>/<ID>.jsonl`，模型、目录和用量在 `sessions/<ID>`。
    /// 云端会话在本机没有正文，不列出。
    static func grokTranscripts(home: URL) -> [URL] {
        func children(_ url: URL) -> [URL] {
            (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil,
                                                          options: .skipsHiddenFiles)) ?? []
        }
        return children(home.appendingPathComponent("agent-host/projects")).flatMap {
            children($0.appendingPathComponent("agent-transcripts"))
        }.map { $0.appendingPathComponent($0.lastPathComponent + ".jsonl") }
    }

    /// `live` 是 Grok 登记过、且进程仍在的会话 ID。
    func scanGrok(live: Set<String>) -> [AgentSession] {
        Self.grokTranscripts(home: grokHome).compactMap { file in
            let id = file.deletingPathExtension().lastPathComponent, isLive = live.contains(id)
            guard let modified = Self.modified(file),
                  isLive || Date().timeIntervalSince(modified) < recentInterval else { return nil }
            let info = grokInfo(file, session: grokHome.appendingPathComponent("agent-host/sessions/\(id)"))
            guard isLive || !info.transcript.isEmpty else { return nil }
            var session = AgentSession(id: file.path, kind: .grok,
                                       title: info.directory.map { ($0 as NSString).lastPathComponent } ?? "Grok",
                                       snippet: info.snippet, model: info.model, lastModified: modified)
            session.projectDirectory = info.directory
            session.prompt = info.prompt
            session.transcript = info.transcript
            session.metrics = info.metrics
            session.isLive = isLive
            // 每轮先记结束时间，约半秒后写完最后的回答。比这更新，就是下一轮已经开始。
            // 中途被杀的一轮没有结束时间，静默太久就不再当作运行中。
            let running = info.turnEnded.map { modified.timeIntervalSince($0) > (info.replied ? 3 : 0) } ?? true
            session.turn = running && Date().timeIntervalSince(modified) < Self.maxTurnSilence ? .working : .idle
            session.children = grokSubagents(of: file, parent: session)
            return session
        }
    }

    private func grokSubagents(of file: URL, parent: AgentSession) -> [AgentSession] {
        let directory = file.deletingLastPathComponent().appendingPathComponent("subagents")
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.compactMap { file in
            guard file.pathExtension == "jsonl", let modified = Self.modified(file),
                  Date().timeIntervalSince(modified) < recentInterval else { return nil }
            let info = grokInfo(file, session: nil)
            // 没能启动的子代理只留下一行错误
            guard !info.transcript.isEmpty else { return nil }
            var child = AgentSession(id: file.path, kind: .grok, title: "subagent", snippet: info.snippet,
                                     model: "", lastModified: modified)
            child.nickname = info.prompt.isEmpty ? "subagent" : String(info.prompt.prefix(40))
            child.projectDirectory = parent.projectDirectory
            child.transcript = info.transcript
            child.isLive = parent.isLive
            child.turn = !info.finished && Date().timeIntervalSince(modified) < Self.maxTurnSilence ? .working : .idle
            return child
        }.sorted { $0.lastModified > $1.lastModified }
    }

    private static func modified(_ file: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    private func grokInfo(_ file: URL, session: URL?) -> GrokInfo {
        let version = [file, session?.appendingPathComponent("usage.json"), session?.appendingPathComponent("meta.json"),
                       session?.appendingPathComponent("grok-session-model")].map { $0.flatMap(HistorySource.read) }
        touched.insert(file.path)
        if let hit = grokCache[file.path], hit.version == version { return hit.info }
        let info = autoreleasepool { readGrok(file, session: session) }
        grokCache[file.path] = (version, info)
        return info
    }

    private func readGrok(_ file: URL, session: URL?) -> GrokInfo {
        var info = GrokInfo()
        if let session {
            let meta = (try? Data(contentsOf: session.appendingPathComponent("meta.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            info.directory = AgentSession.localDirectory((meta?["workspacePaths"] as? [String])?.first)
            info.model = (try? String(contentsOf: session.appendingPathComponent("grok-session-model"), encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let usage = Self.grokUsage(session)
            info.metrics = usage.metrics
            info.turnEnded = usage.turnEnded
        }
        guard let handle = try? FileHandle(forReadingFrom: file) else { return info }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size - min(size, 131_072))
        let lines = ((try? handle.readToEnd()) ?? Data()).split(separator: 0x0A)
        var outputs: [String: String] = [:]
        var lastQuery: String?
        var afterContext = false
        for line in lines {
            guard var record = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            info.finished = record["type"] as? String == "turn_ended"
            guard let role = record["role"] as? String, let message = record["message"] as? [String: Any] else { continue }
            // 换成 Claude 的行格式，沿用同一套展示规则
            record["type"] = role
            if role == "user" {
                // 环境说明等由 CLI 插入的内容没有提问标签；子代理接到的任务是纯文本
                guard let text = HistoryExtractors.text(message["content"]) else { continue }
                guard let query = HistoryExtractors.grokQuery(text) ?? (session == nil ? text : nil) else {
                    // 带时间戳的是子代理状态之类的通知，不是环境说明
                    afterContext = HistoryExtractors.leadingBlock(text, tag: "timestamp") == nil
                    continue
                }
                // 压缩上下文后，CLI 在环境说明后面重写一遍当前提问
                let repeated = afterContext && text == lastQuery
                (lastQuery, afterContext) = (text, false)
                if repeated { continue }
                record["message"] = ["content": query]
            }
            if role == "assistant" { afterContext = false }
            let parts = message["content"] as? [[String: Any]] ?? []
            info.replied = role == "assistant" && !parts.contains { $0["type"] as? String == "tool_use" }
            // 已经标明是谁说的话，正文可以就是 JSON 或 XML
            let rows = transcriptRows(record, outputs: &outputs, skipMarkup: false)
            if let row = rows.last(where: { $0.role == .user }) { info.prompt = oneLine(row.text) }
            if let row = rows.last(where: { $0.role == .assistant }) { info.snippet = oneLine(row.text) }
            info.transcript += rows
        }
        info.transcript = Self.identified(Array(info.transcript.suffix(Self.maxTranscriptEntries)))
        return info
    }

    /// 只有会话累计和每轮合计，没有单次请求的明细，所以不给上下文占用和输出速率。
    static func grokUsage(_ session: URL) -> (metrics: SessionMetrics, turnEnded: Date?) {
        var metrics = SessionMetrics()
        guard let data = try? Data(contentsOf: session.appendingPathComponent("usage.json")),
              let usage = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (metrics, nil) }
        if let total = usage["session"] as? [String: Any] {
            func count(_ key: String) -> Int { min(max((total[key] as? NSNumber)?.intValue ?? 0, 0), 1 << 50) }
            metrics.totalTokens = count("totalTokens")
            // 输入已经包含缓存读取
            let input = count("inputTokens"), cached = count("cachedReadTokens")
            if input > 0, cached <= input { metrics.cacheHitRate = Double(cached) / Double(input) }
            metrics.hasUnpricedModels = metrics.totalTokens > 0
        }
        let ended = (usage["turns"] as? [[String: Any]])?.last?["endedAt"] as? String
        return (metrics, ended.flatMap(UsageFetcher.isoDate))
    }
}
