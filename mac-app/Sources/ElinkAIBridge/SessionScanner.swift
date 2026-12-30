import Foundation

struct AntigravitySubagentMeta: Equatable {
    let nickname: String?
    let killed: Bool
}

final class SessionScanner {
    var recentInterval: TimeInterval = 6 * 3600
    private let fm = FileManager.default
    private let claudeRoot: URL
    private let codexRoot: URL
    let geminiRoot: URL
    let antigravityRoots: [URL]
    let grokHome: URL
    /// 按文件缓存的 `tailInfo` 结果，键为路径，大小或 mtime 变了才重读。
    ///
    /// 每轮 poll 都要重新判活，但活跃会话之外的 transcript 大多一个字节都没动，
    /// 以前仍每 3～5 秒各读一遍 128KB 尾部并逐行 JSON 解析。结果里的
    /// activity/rate 都来自文件内容，busy 在读取时才拿它和当前时间比，所以
    /// 内容不变就可以原样复用。只在所属监视器的串行队列上访问。
    private typealias TailInfo = (snippet: String, model: String, prompt: String,
                                  transcript: [TranscriptEntry], activity: Date?, rate: Double?,
                                  metrics: SessionMetrics, directory: String?, turn: (running: Bool, at: Date?)?)
    private var tailCache: [String: (size: Int, mtime: Date, pricing: [String: ModelPricing], info: TailInfo)] = [:]
    /// Gemini 会话文件的解析结果，同样按大小、mtime 与定价表复用。Gemini CLI 的 `.json`
    /// 会话是整份对话，长会话可达数 MB，不能每轮 poll 都整份重读。
    typealias GeminiInfo = (title: String, sessionID: String, model: String,
                                    snippet: String, activity: Date?, rate: Double?,
                                    metrics: SessionMetrics, transcript: [TranscriptEntry], directory: String?,
                                    subagents: [String: AntigravitySubagentMeta])
    var geminiCache: [String: (size: Int, mtime: Date, workspaceModified: Date?,
                                       pricing: [String: ModelPricing], info: GeminiInfo)] = [:]
    var grokCache: [String: (version: [HistorySource?], info: GrokInfo)] = [:]
    /// Codex 文件首行写下后不再变化，解析成功一次就够了。
    private var codexMetaCache: [String: (number: UInt64, size: UInt64, meta: CodexMeta)] = [:]
    var antigravitySubagentCache: [String: (size: Int, mtime: Date,
                                                    subagents: [String: AntigravitySubagentMeta])] = [:]
    var touchedSubagents = Set<String>()
    /// Antigravity 纯文本回复没有独立结束时间戳：在步骤落盘于文件末尾时记下
    /// 其 `mtime`，后续用户继续对话追加 `USER_INPUT` 后仍能保留已测样本。
    /// 由 `stateLock` 保护，供后台轮询队列与独立的详情解析队列安全共享。
    let stateLock = NSLock()
    var antigravityStepEnds: [String: [Int: Date]] = [:]
    /// 单会话按需详情缓存（仅在打开 SessionDetailView 时写入，关闭或切换时由上层丢弃）
    /// 打开着的 Claude 会话的解析进度，日志变长时只读新增部分。与详情缓存一起丢弃。
    var claudeProgress: ClaudeProgress?
    var inspectionCache: (path: String, size: Int, mtime: Date,
                                  pricing: [String: ModelPricing], value: SessionInspection)?
    /// 本轮 scan 用到的路径；scan 结束时据此丢掉已不再扫描的文件
    var touched = Set<String>()

    init(claudeRoot: URL = FileManager.default.homeDirectoryForCurrentUser
             .appendingPathComponent(".claude/projects"),
         codexRoot: URL = FileManager.default.homeDirectoryForCurrentUser
             .appendingPathComponent(".codex/sessions"),
         geminiRoot: URL = FileManager.default.homeDirectoryForCurrentUser
             .appendingPathComponent(".gemini/tmp"),
         antigravityRoots: [URL] = StatusService.antigravityBrainRoots,
         grokHome: URL = GrokUsage.defaultHome) {
        self.claudeRoot = claudeRoot
        self.codexRoot = codexRoot
        self.geminiRoot = geminiRoot
        self.antigravityRoots = antigravityRoots
        self.grokHome = grokHome
    }

    /// `live` = 运行中进程持有的 transcript 路径集合；
    /// `claudeCwdCounts` = 编码项目目录 → 该 cwd 下的 claude 进程数
    /// （claude 不持有 transcript fd 时的回退）；`geminiCwdCounts` = 进程 cwd →
    /// Gemini CLI 进程数；`antigravityLive` = Antigravity 进程数。它们是判活的唯一依据。
    func scan(live: Set<String>, claudeCwdCounts: [String: Int],
              geminiCwdCounts: [String: Int] = [:], antigravityLive: Int = 0,
              claudeSessions: [String: SessionTurn?] = [:], grokSessions: Set<String> = [],
              pricing: [String: ModelPricing] = Pricing.table()) -> [AgentSession] {
        let recent: (AgentSession) -> Bool = { $0.isLive || Date().timeIntervalSince($0.lastModified) < self.recentInterval }
        touched = []
        touchedSubagents = []
        var sessions = scanClaude(live: live, cwdCounts: claudeCwdCounts,
                                  registered: claudeSessions, pricing: pricing).filter(recent)
            + groupCodex(scanCodex(live: live, pricing: pricing).filter(recent))
            + scanGemini(live: live, cwdCounts: geminiCwdCounts,
                         antigravityLive: antigravityLive, pricing: pricing).filter(recent)
            + scanGrok(live: grokSessions)
        tailCache = tailCache.filter { touched.contains($0.key) }
        codexMetaCache = codexMetaCache.filter { touched.contains($0.key) }
        geminiCache = geminiCache.filter { touched.contains($0.key) }
        grokCache = grokCache.filter { touched.contains($0.key) }
        antigravitySubagentCache = antigravitySubagentCache.filter { touchedSubagents.contains($0.key) }
        stateLock.lock()
        antigravityStepEnds = antigravityStepEnds.filter { touched.contains($0.key) }
        stateLock.unlock()
        sessions.sort(by: AgentSession.listOrder)
        return sessions
    }

    /// 把 Codex 子代理 rollout 折叠为根线程的 children。
    private func groupCodex(_ nodes: [AgentSession]) -> [AgentSession] {
        let byID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.threadID, $0) })
        func rootKey(_ n: AgentSession) -> String {
            var cur = n, hops = 0
            while let p = cur.parentID, hops < 10 {
                guard let parent = byID[p] else { return p }  // 父已过期：仍按其 id 分组
                cur = parent; hops += 1
            }
            return cur.threadID
        }
        var groups: [String: [AgentSession]] = [:]
        for n in nodes { groups[rootKey(n), default: []].append(n) }
        var out: [AgentSession] = []
        for (key, members) in groups {
            var parent = byID[key] ?? members.sorted { $0.lastModified > $1.lastModified }[0]
            var kids = members.filter { $0.threadID != parent.threadID }
            kids.sort { $0.lastModified > $1.lastModified }
            // 一个 codex 进程服务整个线程组，但只持有最近打开的 rollout fd ——
            // 组内任一成员判活即整组存活
            if parent.isLive || kids.contains(where: { $0.isLive }) {
                parent.isLive = true
                for i in kids.indices { kids[i].isLive = true }
            }
            parent.children = kids
            out.append(parent)
        }
        return out
    }

    private func scanClaude(live: Set<String>, cwdCounts: [String: Int], registered: [String: SessionTurn?],
                            pricing: [String: ModelPricing]) -> [AgentSession] {
        var out: [AgentSession] = []
        guard let projects = try? fm.contentsOfDirectory(at: claudeRoot, includingPropertiesForKeys: nil) else { return out }
        for proj in projects {
            guard let files = try? fm.contentsOfDirectory(at: proj, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            var dated: [(URL, Date)] = files.compactMap { f in
                guard f.pathExtension == "jsonl",
                      let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { return nil }
                return (f, m)
            }
            dated.sort { $0.1 > $1.1 }
            // cwd 回退：该项目目录下有 N 个 claude 进程，则最新 N 个 transcript
            // 判活（claude 不持有 transcript fd）
            var liveByCwd = cwdCounts[proj.lastPathComponent] ?? 0
            for (f, mtime) in dated {
                let turn = registered[f.deletingPathExtension().lastPathComponent]
                var isLive = live.contains(f.path) || turn != nil
                // 已确定归属的会话不占 cwd 回退的名额
                if !isLive, liveByCwd > 0 {
                    isLive = true
                    liveByCwd -= 1
                }
                // 与 scan() 的过滤条件一致：反正会被丢弃的旧文件不读内容
                if !isLive && Date().timeIntervalSince(mtime) >= recentInterval { continue }
                let projName = proj.lastPathComponent.split(separator: "-").last.map(String.init) ?? proj.lastPathComponent
                let info = cachedTailInfo(of: f, kind: .claude, mtime: mtime, pricing: pricing)
                var sess = AgentSession(id: f.path, kind: .claude, title: projName,
                                        snippet: info.snippet, model: info.model, lastModified: mtime)
                sess.projectDirectory = info.directory
                sess.prompt = info.prompt
                sess.transcript = info.transcript
                sess.lastActivity = info.activity
                sess.tokensPerSecond = info.rate
                sess.metrics = info.metrics
                sess.isLive = isLive
                sess.turn = turn ?? nil
                sess.children = claudeSubagents(sessionFile: f, parentLive: sess.isLive, pricing: pricing)
                out.append(sess)
            }
        }
        return out
    }

    private func scanCodex(live: Set<String>, pricing: [String: ModelPricing]) -> [AgentSession] {
        var out: [AgentSession] = []
        guard let en = fm.enumerator(at: codexRoot, includingPropertiesForKeys: [.contentModificationDateKey]) else { return out }
        for case let f as URL in en where f.pathExtension == "jsonl" {
            guard let mtime = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate else { continue }
            // 旧文件提前跳过，避免读内容
            if !live.contains(f.path) && Date().timeIntervalSince(mtime) > recentInterval { continue }
            let meta = codexMeta(of: f)
            let info = cachedTailInfo(of: f, kind: .codex, mtime: mtime, pricing: pricing)
            var sess = AgentSession(id: f.path, kind: .codex, title: meta.title,
                                    snippet: info.snippet, model: info.model, lastModified: mtime)
            sess.prompt = info.prompt
            sess.transcript = info.transcript
            sess.tokensPerSecond = info.rate
            sess.metrics = info.metrics
            sess.isLive = live.contains(f.path)
            // 轮次中途被杀的会话恢复后，结尾仍是未结束的轮次，静默太久就不再当作运行中
            // 等批准时日志与执行中完全一样，所以 Codex 分不出 needsYou
            sess.turn = info.turn.map {
                $0.running && Date().timeIntervalSince($0.at ?? mtime) < Self.maxTurnSilence ? .working : .idle
            }
            sess.projectDirectory = meta.directory
            sess.threadID = meta.id
            sess.parentID = meta.parentID
            sess.nickname = meta.nickname
            out.append(sess)
        }
        return out
    }

    /// Claude Code 子代理 transcript 位于 <proj>/<session-uuid>/subagents/agent-*.jsonl
    private func claudeSubagents(sessionFile f: URL, parentLive: Bool,
                                 pricing: [String: ModelPricing]) -> [AgentSession] {
        let dir = f.deletingPathExtension().appendingPathComponent("subagents")
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { return [] }
        var kids: [AgentSession] = []
        for c in files where c.pathExtension == "jsonl" {
            guard let mtime = (try? c.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  Date().timeIntervalSince(mtime) < recentInterval else { continue }
            let info = cachedTailInfo(of: c, kind: .claude, mtime: mtime, pricing: pricing)
            var kid = AgentSession(id: c.path, kind: .claude, title: "subagent",
                                   snippet: info.snippet, model: info.model, lastModified: mtime)
            // 这里没有昵称 —— 用它接到的任务做标签
            kid.nickname = info.prompt.isEmpty ? "subagent" : String(info.prompt.prefix(40))
            kid.projectDirectory = info.directory
            kid.transcript = info.transcript
            // 子代理共享父进程 —— 存活继承父会话，忙碌看写入
            kid.isLive = parentLive
            kid.lastActivity = info.activity
            kid.tokensPerSecond = info.rate
            kid.metrics = info.metrics
            kids.append(kid)
        }
        return kids.sorted { $0.lastModified > $1.lastModified }
    }

    private typealias CodexMeta = (title: String, id: String, parentID: String?, nickname: String?, directory: String?)

    private func codexMeta(of file: URL) -> CodexMeta {
        let identity = JSONLines.identity(of: file)
        if let hit = codexMetaCache[file.path], let identity,
           hit.number == identity.number, identity.size >= hit.size { return hit.meta }
        guard let fh = try? FileHandle(forReadingFrom: file) else { return ("Codex", file.path, nil, nil, nil) }
        defer { try? fh.close() }
        let head = fh.readData(ofLength: 262_144)
        guard let line = head.split(separator: 0x0A, maxSplits: 1).first,
              let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return ("Codex", file.path, nil, nil, nil) }
        let directory = AgentSession.localDirectory(payload["cwd"] as? String)
        let title = directory.map { ($0 as NSString).lastPathComponent } ?? "Codex"
        let id = (payload["id"] as? String) ?? file.path
        let parentID = payload["parent_thread_id"] as? String
        let nickname = (((payload["source"] as? [String: Any])?["subagent"] as? [String: Any])?["thread_spawn"] as? [String: Any])?["agent_nickname"] as? String
        let meta = (title, id, parentID, nickname, directory)
        if let identity { codexMetaCache[file.path] = (identity.number, identity.size, meta) }
        return meta
    }

    private static let isoParser: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// 展开区最多保留的条目数。
    static let maxTranscriptEntries = 40
    /// 从文件末尾往前读多少。通常第一档就够；一条带图片的记录就可能有几百 KB，
    /// 会把对话全挤出去，凑不够条目时才读下一档。
    static let tailWindows: [UInt64] = [131_072, 1 << 20, 8 << 20]
    /// SessionDetailView 最多保留的最近步骤数，避免超长会话撑爆 UI 与内存。
    static let maxInspectionSteps = 80

    /// 实测 Codex 轮次内最长静默不到 10 分钟，留三倍余量。
    static let maxTurnSilence: TimeInterval = 30 * 60

    /// Codex 每轮开始和结束各写一条标记，最后一条决定当前是否在跑。长轮次的开始
    /// 标记可能在几 MB 之前（实测最长 6.3 MB），所以窗口逐级放大，仍找不到就算未知。
    /// `at` 是最后一条对话记录的时间：恢复会话时追加的设置记录不代表本轮还活着。
    static func codexTurn(in fh: FileHandle, size: UInt64) -> (running: Bool, at: Date?)? {
        let markers = ["task_started", "task_complete", "turn_aborted"].map { Data("\"type\":\"\($0)\"".utf8) }
        func object(_ line: Data) -> [String: Any]? {
            try? JSONSerialization.jsonObject(with: line) as? [String: Any]
        }
        func payloadType(_ object: [String: Any]) -> String? { (object["payload"] as? [String: Any])?["type"] as? String }
        for window: UInt64 in [131_072, 1 << 20, 8 << 20] {
            try? fh.seek(toOffset: size - min(size, window))
            guard let data = try? fh.readToEnd() else { return nil }
            var at: Date?
            for line in data.split(separator: 0x0A).reversed() {
                if at == nil, let record = object(line), payloadType(record) != "thread_settings_applied" {
                    at = (record["timestamp"] as? String).flatMap(isoParser.date)
                }
                guard markers.contains(where: { line.range(of: $0) != nil }), let record = object(line),
                      record["type"] as? String == "event_msg" else { continue }
                switch payloadType(record) {
                case "task_started": return (true, at)
                case "task_complete", "turn_aborted": return (false, at)
                default: continue
                }
            }
            if size <= window { return nil }
        }
        return nil
    }

    private func cachedTailInfo(of file: URL, kind: AgentKind, mtime: Date,
                                pricing: [String: ModelPricing]) -> TailInfo {
        let path = file.path
        touched.insert(path)
        let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
        if let hit = tailCache[path], hit.size == size, hit.mtime == mtime,
           hit.pricing == pricing { return hit.info }
        // 首轮要读几十个文件，每个读完就释放临时内存
        let info = autoreleasepool { tailInfo(of: file, kind: kind, pricing: pricing) }
        tailCache[path] = (size, mtime, pricing, info)
        return info
    }

    /// 读 jsonl transcript 末尾：最后一段可读文本 + 模型名 + 最后一条
    /// 对话（user/assistant）条目的时间戳，以及展开区滚动用的条目列表。
    func tailInfo(of file: URL, kind: AgentKind = .claude,
                  pricing: [String: ModelPricing] = Pricing.builtIn)
        -> (snippet: String, model: String, prompt: String,
            transcript: [TranscriptEntry], activity: Date?, rate: Double?,
            metrics: SessionMetrics, directory: String?, turn: (running: Bool, at: Date?)?) {
        var directory: String?
        let empty = ("", "", "", [TranscriptEntry](), Date?.none, Double?.none, SessionMetrics(), String?.none, (running: Bool, at: Date?)?.none)
        guard let fh = try? FileHandle(forReadingFrom: file) else { return empty }
        defer { try? fh.close() }
        let size = (try? fh.seekToEnd()) ?? 0
        let readLen: UInt64 = min(size, Self.tailWindows[0])
        let turn = kind == .codex ? Self.codexTurn(in: fh, size: size) : nil
        var snippet = "", model = "", prompt = ""
        var transcript: [TranscriptEntry] = []
        var activity: Date?
        // 指标和速率只看第一档
        var lines: [Substring] = []
        for window in Self.tailWindows {
            // 各档都读到同一个末尾，不管期间有没有新内容写入
            try? fh.seek(toOffset: size - min(size, window))
            guard let data = try? fh.read(upToCount: Int(min(size, window))) else { return empty }
            // 窗口可能切在多字节字符中间，严格解码会让整段变空
            let tail = String(decoding: data, as: UTF8.self).split(separator: "\n")
            if lines.isEmpty { lines = tail }
            transcript = []
            // 倒着读，输出总是先于它对应的调用出现
            var toolOutputs: [String: String] = [:]
            for line in tail.reversed() {
                if model.isEmpty, let r = line.range(of: #""model":"([^"]+)""#, options: .regularExpression) {
                    model = String(line[r].dropFirst(9).dropLast(1))
                    model = model.replacingOccurrences(of: "claude-", with: "")
                }
                if snippet.isEmpty || prompt.isEmpty || activity == nil
                    || transcript.count < Self.maxTranscriptEntries,
                   let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] {
                    if kind == .claude, directory == nil {
                        directory = AgentSession.localDirectory(obj["cwd"] as? String)
                    }
                    if snippet.isEmpty, let s = extractText(obj) { snippet = s }
                    if prompt.isEmpty, let p = extractUserPrompt(obj) { prompt = p }
                    if transcript.count < Self.maxTranscriptEntries {
                        transcript.insert(contentsOf: transcriptRows(obj, outputs: &toolOutputs), at: 0)
                    }
                    // "system" 条目（away_summary、压缩记录等）是内部维护，不算活动
                    if activity == nil, let ty = obj["type"] as? String,
                       ty == "user" || ty == "assistant",
                       let ts = obj["timestamp"] as? String {
                        activity = Self.isoParser.date(from: ts)
                    }
                }
                if !snippet.isEmpty && !model.isEmpty && !prompt.isEmpty && activity != nil
                    && transcript.count >= Self.maxTranscriptEntries { break }
            }
            if transcript.count >= Self.maxTranscriptEntries || size <= window { break }
        }
        transcript = Array(transcript.suffix(Self.maxTranscriptEntries))
        transcript = Self.identified(transcript)
        if model.isEmpty, size > readLen {
            // 长 transcript 里模型名可能只出现在开头 —— 补查文件头
            try? fh.seek(toOffset: 0)
            if let head = try? fh.read(upToCount: 65_536),
               let headText = String(data: head, encoding: .utf8),
               let r = headText.range(of: #""model":"([^"]+)""#, options: .regularExpression) {
                model = String(headText[r].dropFirst(9).dropLast(1))
                    .replacingOccurrences(of: "claude-", with: "")
            }
        }
        let isPartial = size > readLen
        var metrics: SessionMetrics
        if kind == .codex {
            let parsed = Self.parseCodexSteps(lines, pricing: pricing, fallbackModel: model,
                                              isPartialTail: isPartial)
            metrics = Self.summarizeMetrics(steps: parsed.steps, fallbackModel: model,
                                            explicitContextWindow: parsed.contextWindow,
                                            hasUnpricedModels: !parsed.unpriced.isEmpty)
        } else {
            let parsed = Self.parseClaudeSteps(lines, pricing: pricing)
            metrics = Self.summarizeMetrics(steps: parsed.steps, fallbackModel: model,
                                            explicitContextWindow: nil,
                                            hasUnpricedModels: !parsed.unpriced.isEmpty)
        }
        metrics.isPartialWindow = isPartial
        return (snippet, model, prompt, transcript, activity, outputRate(lines), metrics, directory,
                turn)
    }

    // MARK: - 会话指标与按需步骤明细

    /// 参与速率计算的最近响应数。
    static let rateSamples = 10

    /// 最近几次模型响应的输出速率（output tokens / 秒），按 token 数加权。
    /// transcript 没有逐 token 的时间，只能拿「响应前最后一条输入（用户消息或
    /// 工具结果）→ 响应最后一块落盘」当耗时，因此包含首 token 延迟 —— 这正是
    /// 用户感受到的快慢。
    func outputRate(_ lines: [Substring]) -> Double? {
        var samples: [(tokens: Int, seconds: TimeInterval)] = []
        var lastInput: Date?
        // Claude：一条 message 按内容块拆成多行，且边流式输出边执行工具时
        // tool_result 会插在块之间，所以按 message.id 聚合，遇到 user 行不能断开
        var claude: [String: (start: Date?, end: Date, tokens: Int, final: Bool)] = [:]
        var claudeOrder: [String] = []
        // Codex：一次响应以 token_usage_record 收尾；起点取它第一条输出之前的
        // 最后一条输入，响应中途回填的工具结果不算
        var codexStart: Date?, inCodexResponse = false
        for line in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            // ISO 解析不便宜，只给用得上的行做
            func time() -> Date? { (obj["timestamp"] as? String).flatMap(Self.isoParser.date(from:)) }
            let type = obj["type"] as? String
            if let payload = obj["payload"] as? [String: Any] {
                let ptype = payload["type"] as? String ?? ""
                if type == "token_usage_record" {
                    if inCodexResponse, let start = codexStart, let ts = time(),
                       let out = (payload["usage"] as? [String: Any])?["output_tokens"] as? Int {
                        samples.append((out, ts.timeIntervalSince(start)))
                    }
                    codexStart = nil
                    inCodexResponse = false
                } else if type == "response_item" {
                    if ptype.hasSuffix("_output")
                        || (ptype == "message" && payload["role"] as? String != "assistant") {
                        lastInput = time()
                    } else if !inCodexResponse {
                        inCodexResponse = true
                        codexStart = lastInput
                    }
                }
                continue
            }
            if type == "user" {
                lastInput = time()
            } else if type == "assistant", let msg = obj["message"] as? [String: Any],
                      let id = msg["id"] as? String,
                      msg["model"] as? String != "<synthetic>", let ts = time() {
                let out = (msg["usage"] as? [String: Any])?["output_tokens"] as? Int ?? 0
                // 旧版 Claude Code 记下的是流式中途的 usage（stop_reason 为 null，
                // output_tokens 只有个位数），只有带 stop_reason 的才是最终值
                let final = msg["stop_reason"] is String
                if var m = claude[id] {
                    m.end = ts
                    m.tokens = max(m.tokens, out)
                    m.final = m.final || final
                    claude[id] = m
                } else {
                    claude[id] = (lastInput, ts, out, final)
                    claudeOrder.append(id)
                }
            }
        }
        for id in claudeOrder {
            guard let m = claude[id], m.final, let start = m.start else { continue }
            samples.append((m.tokens, m.end.timeIntervalSince(start)))
        }
        let recent = samples.filter { $0.seconds > 0 }.suffix(Self.rateSamples)
        let tokens = recent.reduce(0) { $0 + $1.tokens }
        let seconds = recent.reduce(0) { $0 + $1.seconds }
        return tokens > 0 ? Double(tokens) / seconds : nil
    }

    /// Codex 对话正文。旧版是 `user_message`/`agent_message` 的 `message` 字符串，
    /// 新版是 `item_completed`，正文在 `item.content` 的各段 `text` 里。
    /// 子 Agent 之间的加密消息也叫 `agent_message`，但没有 `message` 字段。
    private static func codexMessage(_ payload: [String: Any]) -> (role: TranscriptEntry.Role, text: String)? {
        let item = payload["item"] as? [String: Any]
        let role: TranscriptEntry.Role
        switch (payload["type"] as? String, item?["type"] as? String) {
        case ("user_message", _), ("item_completed", "UserMessage"): role = .user
        case ("agent_message", _), ("item_completed", "AgentMessage"): role = .assistant
        default: return nil
        }
        let parts = (item?["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
        guard let text = payload["message"] as? String ?? parts?.joined() else { return nil }
        return (role, role == .user ? questionReply(text) ?? text : text)
    }

    /// 用户回答 Codex 的提问时，正文是标签包着的 JSON，只取其中的答案。
    static func questionReply(_ text: String) -> String? {
        let tag = "send_user_message_question_reply>"
        guard let open = text.range(of: "<" + tag),
              let close = text.range(of: "</" + tag, options: .backwards, range: open.upperBound..<text.endIndex),
              text[..<open.lowerBound].allSatisfy(\.isWhitespace),
              text[close.upperBound...].allSatisfy(\.isWhitespace),
              let replies = try? JSONSerialization.jsonObject(
                with: Data(text[open.upperBound..<close.lowerBound].utf8)) as? [[String: Any]]
        else { return nil }
        let answers = replies.compactMap { $0["answer"] as? String }.joined(separator: "\n")
        return answers.allSatisfy(\.isWhitespace) ? nil : answers
    }

    /// 若该行是用户消息则提取。
    private func extractUserPrompt(_ obj: [String: Any]) -> String? {
        if let payload = obj["payload"] as? [String: Any],
           let m = Self.codexMessage(payload), m.role == .user { return clean(m.text, skipMarkup: false) }
        // Claude: {"type":"user","message":{"content":"..." | [{"type":"text","text":...}]}}
        if obj["type"] as? String == "user", let msg = obj["message"] as? [String: Any] {
            if let c = msg["content"] as? String { return clean(c) }
            if let arr = msg["content"] as? [[String: Any]] {
                for part in arr where part["type"] as? String == "text" {
                    if let t = part["text"] as? String { return clean(t) }
                }
            }
        }
        return nil
    }

    /// 把一行 transcript 展开成滚动区里的若干行。一条 Claude assistant 条目
    /// 可以同时含文本块和工具块，因此返回数组而不是单条。
    /// 工具行的 id 用调用 id，其余留空，由 `tailInfo` 定位完最终顺序后统一编号。
    func transcriptRows(_ obj: [String: Any], outputs: inout [String: String],
                        skipMarkup: Bool = true) -> [TranscriptEntry] {
        func row(_ role: TranscriptEntry.Role, _ title: String, _ text: String) -> TranscriptEntry {
            TranscriptEntry(id: "", role: role, title: title, text: text)
        }
        // Codex 事件流
        if let payload = obj["payload"] as? [String: Any],
           let kind = payload["type"] as? String {
            if let m = Self.codexMessage(payload) {
                // Codex 已标明是谁说的话，正文可以就是 JSON 或 XML，不按开头字符滤掉
                return cleanLong(m.text, skipMarkup: false).map { [row(m.role, "", $0)] } ?? []
            }
            switch kind {
            case "custom_tool_call", "function_call":
                // exec 的 input 是一段 JS，arguments 是 JSON；两者都只取开头当摘要
                let name = (payload["name"] as? String) ?? "tool"
                let raw = (payload["input"] as? String) ?? (payload["arguments"] as? String) ?? ""
                let id = payload["call_id"] as? String ?? ""
                return [TranscriptEntry(id: id, role: .tool, title: name, text: oneLine(raw),
                                        detail: Self.toolDetail(raw, output: outputs.removeValue(forKey: id)))]
            case "custom_tool_call_output", "function_call_output":
                if let id = payload["call_id"] as? String { outputs[id] = Self.toolOutput(payload["output"]) }
            default:
                return []
            }
            return []
        }
        // Claude 条目
        guard let ty = obj["type"] as? String, let msg = obj["message"] as? [String: Any] else {
            return []
        }
        if ty == "user" {
            if let c = msg["content"] as? String, let t = cleanLong(c, skipMarkup: skipMarkup) { return [row(.user, "", t)] }
            // tool_result 是工具回填给模型的，不是用户说的话
            if let arr = msg["content"] as? [[String: Any]] {
                for part in arr where part["type"] as? String == "tool_result" {
                    if let id = part["tool_use_id"] as? String { outputs[id] = Self.toolOutput(part["content"]) }
                }
                return arr.compactMap { part in
                    guard part["type"] as? String == "text",
                          let s = part["text"] as? String, let t = cleanLong(s) else { return nil }
                    return row(.user, "", t)
                }
            }
            return []
        }
        guard ty == "assistant" else { return [] }
        if let c = msg["content"] as? String, let t = cleanLong(c, skipMarkup: skipMarkup) { return [row(.assistant, "", t)] }
        guard let arr = msg["content"] as? [[String: Any]] else { return [] }
        // thinking 块不进滚动区：它是内部推理，且长到会淹没真正的输出
        return arr.compactMap { part in
            switch part["type"] as? String {
            case "text":
                guard let s = part["text"] as? String, let t = cleanLong(s, skipMarkup: skipMarkup) else { return nil }
                return row(.assistant, "", t)
            case "tool_use":
                let name = (part["name"] as? String) ?? "tool"
                let id = part["id"] as? String ?? "", input = part["input"] as? [String: Any] ?? [:]
                return TranscriptEntry(id: id, role: .tool, title: name, text: toolSummary(input),
                                       detail: Self.toolDetail(Self.toolInput(input), output: outputs.removeValue(forKey: id)))
            default:
                return nil
            }
        }
    }

    /// 滚动和展开状态都靠 id 定位，同一条在两次 poll 之间必须拿到同一个 id。
    /// 恢复会话会把同一次调用再写一遍，从最新的一条往前编号，旧的滑出窗口时新的不受影响。
    static func identified(_ rows: [TranscriptEntry]) -> [TranscriptEntry] {
        var seen: [String: Int] = [:]
        return Array(rows.enumerated().reversed().map { i, e in
            var id = "\(i)|\(e.role)|\(e.title)|\(e.text.prefix(24))"
            if !e.id.isEmpty {
                let copies = seen[e.id, default: 0]
                seen[e.id] = copies + 1
                id = copies == 0 ? e.id : "\(e.id)#\(copies)"
            }
            return TranscriptEntry(id: id, role: e.role, title: e.title, text: e.text, detail: e.detail)
        }.reversed())
    }

    /// 命令原样显示，其他工具逐项列出参数。
    static func toolInput(_ input: [String: Any]) -> String {
        if let command = (input["command"] ?? input["CommandLine"]) as? String { return command }
        return input.sorted { $0.key < $1.key }.map { key, value in
            let json = value is String ? nil : try? JSONSerialization.data(
                withJSONObject: value, options: [.fragmentsAllowed, .withoutEscapingSlashes])
            return "\(key): \(json.map { String(decoding: $0, as: UTF8.self) } ?? "\(value)")"
        }.joined(separator: "\n")
    }

    static func toolOutput(_ value: Any?) -> String {
        if let text = value as? String { return text }
        return (value as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    static func toolDetail(_ input: String, output: String?) -> String? {
        let parts = [input, output ?? ""].map { part -> String in
            let text = part.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.count > 2000 ? String(text.prefix(2000)) + "…" : text
        }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: "\n\n")
    }

    /// 工具行只有一行宽度，挑参数里最有信息量的那个。未知工具退回第一个字符串参数，
    /// 这样新增工具不会显示成空白行。
    func toolSummary(_ input: [String: Any]) -> String {
        if let p = input["file_path"] as? String, !p.isEmpty {
            return (p as NSString).lastPathComponent
        }
        for key in ["description", "pattern", "command", "path", "query", "url", "prompt"] {
            if let v = input[key] as? String, !v.isEmpty { return oneLine(v) }
        }
        for key in input.keys.sorted() {
            if let v = input[key] as? String, !v.isEmpty { return oneLine(v) }
        }
        return ""
    }

    func oneLine(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count > 100 { t = String(t.prefix(100)) + "…" }
        return t
    }

    private func extractText(_ obj: [String: Any]) -> String? {
        // Claude: {"message": {"content": [{"type":"text","text":...}] | "..."}}
        var content: Any? = nil
        if let msg = obj["message"] as? [String: Any] { content = msg["content"] }
        // Codex: {"payload": {"content": [...]}} 或嵌套 message
        if content == nil, let payload = obj["payload"] as? [String: Any] {
            content = payload["content"] ?? (payload["message"] as? [String: Any])?["content"]
        }
        if let s = content as? String { return clean(s) }
        if let arr = content as? [[String: Any]] {
            for part in arr.reversed() {
                if let t = part["text"] as? String { return clean(t) }
            }
        }
        return nil
    }

    private func clean(_ s: String, skipMarkup: Bool = true) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || skipMarkup && (t.hasPrefix("<") || t.hasPrefix("{")) { return nil }  // 跳过 system-reminder / 工具 json
        t = t.replacingOccurrences(of: "\n", with: " ")
        if t.count > 90 { t = String(t.prefix(90)) + "…" }
        return t
    }

    /// 与 `clean` 同样跳过 system-reminder 与工具 JSON，但保留换行、放宽长度：
    /// 展开视图是用来读正文的，压成 90 字符单行就等于没展开。
    private func cleanLong(_ s: String, skipMarkup: Bool = true) -> String? {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || skipMarkup && (t.hasPrefix("<") || t.hasPrefix("{")) { return nil }
        if t.count > 600 { t = String(t.prefix(600)) + "…" }
        return t
    }
}

// MARK: - 存活跟踪
