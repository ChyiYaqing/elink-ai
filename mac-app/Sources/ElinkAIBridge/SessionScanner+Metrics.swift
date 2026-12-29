import Foundation

extension SessionScanner {
    /// 仅返回明确可确认的上下文窗口上限（显式 `[1m]` 标记或已确认上限的 Gemini 系列）；
    /// 其他未知模型或变体返回 nil，UI 仅展示绝对 token 数，避免误报占用率与告警颜色。
    static func modelContextWindow(for rawModel: String) -> Int? {
        let m = rawModel.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !m.isEmpty else { return nil }
        if m.contains("[1m]") { return 1_000_000 }
        if m.hasPrefix("gemini-1.5-pro") { return 2_000_000 }
        if m.hasPrefix("gemini-1.5-flash")
            || m.hasPrefix("gemini-2.5-")
            || m.hasPrefix("gemini-3-")
            || m.hasPrefix("gemini-3.5-")
            || m.hasPrefix("gemini-3.8-")
            || m.hasPrefix("gemini-4-") {
            return 1_000_000
        }
        return nil
    }

    /// 按需读取单个会话文件并解析最近 80 步明细（仅在打开 SessionDetailView 时调用，
    /// 线程安全：可在独立的详情队列上执行，不阻塞后台存活轮询）。
    func inspect(session: AgentSession,
                 pricing: [String: ModelPricing] = Pricing.table()) -> SessionInspection {
        let file = URL(fileURLWithPath: session.id)
        // Grok 没有单次请求的明细。用量不在正文文件里，不能按正文缓存
        if session.kind == .grok { return Self.inspectGrok(file, model: session.model) }
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let size = values?.fileSize ?? -1
        let mtime = values?.contentModificationDate ?? session.lastModified
        stateLock.lock()
        let cachedHit = inspectionCache
        let observedEnds = antigravityStepEnds[session.id] ?? [:]
        stateLock.unlock()
        if let hit = cachedHit, hit.path == session.id, hit.size == size,
           hit.mtime == mtime, hit.pricing == pricing {
            return hit.value
        }
        let result: SessionInspection
        var progress: ClaudeProgress?
        if session.kind == .claude {
            stateLock.lock()
            progress = claudeProgress.flatMap { $0.path == session.id ? $0 : nil }
            stateLock.unlock()
            (result, progress) = Self.inspectClaude(file, resuming: progress, fallbackModel: session.model, pricing: pricing)
        } else {
            result = Self.inspectFile(file, kind: session.kind, fallbackModel: session.model,
                                      mtime: mtime,
                                      observedEnds: observedEnds,
                                      pricing: pricing)
        }
        stateLock.lock()
        claudeProgress = progress
        inspectionCache = (session.id, size, mtime, pricing, result)
        stateLock.unlock()
        return result
    }

    private static func inspectGrok(_ file: URL, model: String) -> SessionInspection {
        // projects/<项目>/agent-transcripts/<ID>/<ID>.jsonl → sessions/<ID>
        let host = (0..<5).reduce(file) { url, _ in url.deletingLastPathComponent() }
        let id = file.deletingPathExtension().lastPathComponent
        let metrics = grokUsage(host.appendingPathComponent("sessions/\(id)")).metrics
        return SessionInspection(metrics: metrics, steps: [],
                                 unpricedModels: metrics.hasUnpricedModels && !model.isEmpty ? [model] : [])
    }

    func clearInspectionCache() {
        stateLock.lock()
        inspectionCache = nil
        claudeProgress = nil
        stateLock.unlock()
    }

    struct ClaudeProgress {
        let path: String
        var fileNumber: UInt64 = 0
        var offset: UInt64 = 0
        /// `offset` 之前的最后几个字节。对不上说明文件被改写过，只能从头读。
        var mark = Data()
        var parser = ClaudeStepParser()
    }

    /// 与整份解析结果相同，但只读上次之后新增的行。
    static func inspectClaude(_ file: URL, resuming previous: ClaudeProgress? = nil, fallbackModel: String = "",
                              pricing: [String: ModelPricing]) -> (SessionInspection, ClaudeProgress?) {
        // 只有同一个文件变长了才续读；改过却没变长，说明旧内容被改写
        let identity = JSONLines.identity(of: file)
        var progress = previous.flatMap {
            identity?.number == $0.fileNumber && (identity?.size ?? 0) > $0.offset
                && mark(in: file, before: $0.offset) == $0.mark ? $0 : nil
        } ?? ClaudeProgress(path: file.path, fileNumber: identity?.number ?? 0)
        var tail: Data?
        guard let end = try? JSONLines.read(file, from: progress.offset, { line, complete in
            if complete { progress.parser.add(line) } else { tail = line }
        }) else { return (SessionInspection(metrics: SessionMetrics(), steps: []), nil) }
        progress.offset = end
        progress.mark = mark(in: file, before: end) ?? Data()
        // 没写完的最后一行只算进这次的结果，写完后再正式计入
        var parser = progress.parser
        if let tail { parser.add(tail) }
        let parsed = parser.result(pricing: pricing)
        return (inspection(steps: parsed.steps, unpriced: parsed.unpriced, fallbackModel: fallbackModel), progress)
    }

    private static func mark(in file: URL, before offset: UInt64) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let count = min(offset, 256)
        guard (try? handle.seek(toOffset: offset - count)) != nil else { return nil }
        return count == 0 ? Data() : (try? handle.read(upToCount: Int(count))) ?? nil
    }

    private static func inspection(steps: [SessionStep], unpriced: Set<String>, fallbackModel: String,
                                   explicitContextWindow: Int? = nil, currentContextOverride: Int? = nil,
                                   currentModelOverride: String? = nil,
                                   hasCurrentContextOverride: Bool = false) -> SessionInspection {
        var steps = steps
        annotateAnomalies(&steps)
        let metrics = summarizeMetrics(steps: steps, fallbackModel: fallbackModel,
                                       explicitContextWindow: explicitContextWindow,
                                       hasUnpricedModels: !unpriced.isEmpty,
                                       currentContextOverride: currentContextOverride,
                                       currentModelOverride: currentModelOverride,
                                       hasCurrentContextOverride: hasCurrentContextOverride)
        return SessionInspection(metrics: metrics, steps: Array(steps.suffix(maxInspectionSteps).reversed()),
                                 unpricedModels: unpriced.sorted(),
                                 totalStepCount: steps.count)
    }

    static func inspectFile(_ file: URL, kind: AgentKind, fallbackModel: String = "",
                            mtime: Date? = nil, observedEnds: [Int: Date] = [:],
                            pricing: [String: ModelPricing] = Pricing.table()) -> SessionInspection {
        if kind == .claude { return inspectClaude(file, fallbackModel: fallbackModel, pricing: pricing).0 }
        guard let data = try? Data(contentsOf: file) else {
            return SessionInspection(metrics: SessionMetrics(), steps: [])
        }
        let afterRead = try? URL(fileURLWithPath: file.path)
            .resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        let stableMtime: Date? = {
            guard let mtime, afterRead?.contentModificationDate == mtime,
                  afterRead?.fileSize == data.count else { return nil }
            return mtime
        }()
        var steps: [SessionStep] = []
        var unpriced = Set<String>()
        var explicitWindow: Int?
        var currentContextOverride: Int?
        var currentModelOverride: String?
        var hasCurrentContextOverride = false
        switch kind {
        case .claude, .grok:
            break
        case .codex:
            if let text = String(data: data, encoding: .utf8) {
                let parsed = parseCodexSteps(text.split(separator: "\n"), pricing: pricing,
                                             fallbackModel: fallbackModel)
                steps = parsed.steps
                unpriced = parsed.unpriced
                explicitWindow = parsed.contextWindow
            }
        case .gemini:
            let antigravity = isAntigravityTranscript(file)
            var activeMessages: [[String: Any]] = []
            var usageMessages: [[String: Any]] = []
            if file.pathExtension == "json" {
                let root = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
                activeMessages = root["messages"] as? [[String: Any]] ?? []
                usageMessages = activeMessages
            } else if let text = String(data: data, encoding: .utf8) {
                let records = text.split(separator: "\n").compactMap {
                    try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
                }
                if antigravity {
                    activeMessages = records
                    usageMessages = records
                } else {
                    activeMessages = replayGeminiLog(records).messages
                    usageMessages = allGeminiUsageMessages(from: records)
                }
            }
            let parsed = parseGeminiSteps(usageMessages, antigravity: antigravity,
                                          fileModified: stableMtime, observedEnds: observedEnds,
                                          pricing: pricing)
            steps = parsed.steps
            unpriced = parsed.unpriced
            if !antigravity {
                let activeParsed = parseGeminiSteps(activeMessages, antigravity: false,
                                                    fileModified: stableMtime, observedEnds: observedEnds,
                                                    pricing: pricing)
                currentContextOverride = activeParsed.steps.last?.contextTokens
                currentModelOverride = activeParsed.steps.last(where: { !$0.model.isEmpty })?.model
                hasCurrentContextOverride = true
            }
        }
        return inspection(steps: steps, unpriced: unpriced, fallbackModel: fallbackModel,
                          explicitContextWindow: explicitWindow,
                          currentContextOverride: currentContextOverride,
                          currentModelOverride: currentModelOverride,
                          hasCurrentContextOverride: hasCurrentContextOverride)
    }

    static func summarizeMetrics(steps: [SessionStep], fallbackModel: String,
                                 explicitContextWindow: Int?,
                                 hasUnpricedModels: Bool = false,
                                 currentContextOverride: Int? = nil,
                                 currentModelOverride: String? = nil,
                                 hasCurrentContextOverride: Bool = false) -> SessionMetrics {
        guard !steps.isEmpty else { return SessionMetrics() }
        // 以最新一步（或回退后的当前活跃分支最新一步）为准：缺少可靠的单步上下文时
        // 留空显示未知，不回退更早步骤的旧值冒充当前上下文；窗口上限也取活跃分支模型。
        let latestContext = hasCurrentContextOverride ? currentContextOverride : steps.last?.contextTokens
        let latestModel = hasCurrentContextOverride
            ? (currentModelOverride ?? fallbackModel)
            : (steps.last(where: { !$0.model.isEmpty })?.model ?? fallbackModel)
        var window = explicitContextWindow ?? modelContextWindow(for: latestModel)
        if let ctx = latestContext, let win = window, ctx > win {
            window = nil
        }
        let totalPrompt = steps.reduce(0) { $0 + $1.totalPromptTokens }
        let totalCacheRead = steps.reduce(0) { $0 + $1.cacheReadTokens }
        let cacheHitRate = totalPrompt > 0 ? Double(totalCacheRead) / Double(totalPrompt) : nil
        let pricedCosts = steps.compactMap(\.cost)
        let sessionCost = pricedCosts.isEmpty ? nil : pricedCosts.reduce(0, +)
        let totalTokens = steps.reduce(0) { $0 + $1.totalTokens }
        return SessionMetrics(contextTokens: latestContext,
                              contextWindow: window,
                              cacheHitRate: cacheHitRate,
                              sessionCost: sessionCost,
                              totalTokens: totalTokens,
                              hasUnpricedModels: hasUnpricedModels)
    }

    /// 确定性异常标记：低缓存（输入+缓存 ≥ 10K 且命中 < 50%）、慢响应（≥ 30s）、
    /// 上下文压缩（较上一步下降 > 30% 且降幅 ≥ 10K）。
    static func annotateAnomalies(_ steps: inout [SessionStep]) {
        var previousContext: Int?
        for i in steps.indices {
            var flags: [StepAnomaly] = []
            if steps[i].totalPromptTokens >= 10_000,
               let hit = steps[i].cacheHitRate, hit < 0.5 {
                flags.append(.lowCache)
            }
            if let duration = steps[i].durationSeconds, duration >= 30.0 {
                flags.append(.slowResponse)
            }
            if let cur = steps[i].contextTokens {
                if let prev = previousContext, prev > 0,
                   prev - cur >= 10_000,
                   Double(cur) / Double(prev) < 0.7 {
                    flags.append(.compaction)
                }
                previousContext = cur
            }
            steps[i].anomalies = flags
        }
    }

    private static func pricingModelKey(_ rawModel: String, kind: AgentKind,
                                        pricing: [String: ModelPricing]) -> String {
        switch kind {
        case .gemini:
            return StatusService.normalizedGeminiModel(rawModel)
        case .claude:
            let normalized = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
            if pricing[normalized] != nil { return normalized }
            let prefixed = normalized.hasPrefix("claude-") ? normalized : "claude-\(normalized)"
            return pricing[prefixed] != nil ? prefixed : normalized
        case .codex, .grok:
            return rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func stepCost(rawModel: String, kind: AgentKind,
                                 input: Int, cacheRead: Int, cacheWrite: Int,
                                 output: Int, reasoning: Int,
                                 pricing: [String: ModelPricing],
                                 unpriced: inout Set<String>) -> Double? {
        var categories: [String: Int] = [:]
        if input > 0 { categories["input"] = input }
        if cacheRead > 0 { categories["cache_read"] = cacheRead }
        if cacheWrite > 0 { categories["cache_write"] = cacheWrite }
        if output > 0 { categories["output"] = output }
        if reasoning > 0 { categories["reasoning"] = reasoning }
        guard !categories.isEmpty else { return nil }
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            unpriced.insert("unknown")
            return nil
        }
        let key = pricingModelKey(trimmed, kind: kind, pricing: pricing)
        if let cost = Pricing.cost(model: key, categories: categories, table: pricing) {
            return cost
        }
        unpriced.insert(key)
        return nil
    }

    static func parseClaudeSteps(_ lines: [Substring], pricing: [String: ModelPricing])
        -> (steps: [SessionStep], unpriced: Set<String>) {
        var parser = ClaudeStepParser()
        for line in lines { parser.add(Data(line.utf8)) }
        return parser.result(pricing: pricing)
    }

    /// 逐行累加，可以在上次停下的地方接着读。
    struct ClaudeStepParser {
        private struct Entry {
            var start: Date?
            var end: Date?
            var model: String
            var input: Int
            var cacheRead: Int
            var cacheWrite: Int
            var output: Int
            var final: Bool
        }
        private var lastInput: Date?
        private var byID: [String: Entry] = [:]
        private var order: [String] = []

        mutating func add(_ line: Data) {
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
            let type = obj["type"] as? String
            let ts = (obj["timestamp"] as? String).flatMap(StatusService.timestamp)
            if type == "user" {
                lastInput = ts
            } else if type == "assistant", let msg = obj["message"] as? [String: Any],
                      let id = msg["id"] as? String,
                      let rawModel = msg["model"] as? String,
                      rawModel != "<synthetic>" {
                let usage = msg["usage"] as? [String: Any]
                let input = max(0, (usage?["input_tokens"] as? NSNumber)?.intValue ?? 0)
                let cacheRead = max(0, (usage?["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0)
                let cacheWrite = max(0, (usage?["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0)
                let output = max(0, (usage?["output_tokens"] as? NSNumber)?.intValue ?? 0)
                let final = msg["stop_reason"] is String
                if var e = byID[id] {
                    if let ts { e.end = ts }
                    e.input = max(e.input, input)
                    e.cacheRead = max(e.cacheRead, cacheRead)
                    e.cacheWrite = max(e.cacheWrite, cacheWrite)
                    e.output = max(e.output, output)
                    e.final = e.final || final
                    byID[id] = e
                } else {
                    byID[id] = Entry(start: lastInput, end: ts, model: rawModel,
                                     input: input, cacheRead: cacheRead,
                                     cacheWrite: cacheWrite, output: output, final: final)
                    order.append(id)
                }
            }
        }

        func result(pricing: [String: ModelPricing]) -> (steps: [SessionStep], unpriced: Set<String>) {
            var steps: [SessionStep] = []
            var unpriced = Set<String>()
            for id in order {
                guard let e = byID[id] else { continue }
                let prompt = e.input + e.cacheRead + e.cacheWrite
                guard prompt + e.output > 0 else { continue }
                let duration: TimeInterval? = {
                    guard e.final, let start = e.start, let end = e.end else { return nil }
                    let dt = end.timeIntervalSince(start)
                    return dt > 0 ? dt : nil
                }()
                let cost = SessionScanner.stepCost(rawModel: e.model, kind: .claude,
                                    input: e.input, cacheRead: e.cacheRead, cacheWrite: e.cacheWrite,
                                    output: e.output, reasoning: 0,
                                    pricing: pricing, unpriced: &unpriced)
                let displayModel = e.model.replacingOccurrences(of: "claude-", with: "")
                steps.append(SessionStep(
                    id: "claude:\(id)",
                    index: steps.count + 1,
                    timestamp: e.end,
                    model: displayModel,
                    inputTokens: e.input,
                    cacheReadTokens: e.cacheRead,
                    cacheWriteTokens: e.cacheWrite,
                    outputTokens: e.output,
                    reasoningTokens: 0,
                    contextTokens: prompt > 0 ? prompt : nil,
                    durationSeconds: duration,
                    cost: cost
                ))
            }
            return (steps, unpriced)
        }
    }

    static func parseCodexSteps(_ lines: [Substring], pricing: [String: ModelPricing],
                                fallbackModel: String,
                                isPartialTail: Bool = false)
        -> (steps: [SessionStep], unpriced: Set<String>, contextWindow: Int?) {
        struct RawCodexStep {
            var id: String
            var timestamp: Date?
            var model: String?
            var input: Int
            var cached: Int
            var output: Int
            var reasoning: Int
            var uncategorizedTotal: Int
            var contextTokens: Int?
            var duration: TimeInterval?
            var rawInput: Int
            var rawOutput: Int
        }
        var rawSteps: [RawCodexStep] = []
        var currentModel: String?
        var firstModel: String?
        var contextWindow: Int?
        var lastInput: Date?
        var codexStart: Date?
        var inResponse = false
        var previousTotal: Int?
        var previousFields: [String: Int] = [:]
        // 真实 Codex 日志会为同一次调用先后写 token_usage_record 与 token_count：
        // 记录刚追加的 token_usage_record 索引，遇到紧随其后的配对 token_count 时合并而非双计。
        var pendingRecordIndex: Int?

        func makeStep(ts: Date?, fields: [String: Int], totalOnly: Int, hasLastUsage: Bool,
                      suffix: String, index: Int) -> RawCodexStep? {
            let rawInput = max(0, fields["input_tokens"] ?? 0)
            let cached = max(0, fields["cached_input_tokens"] ?? 0)
            let rawOutput = max(0, fields["output_tokens"] ?? 0)
            let reasoning = max(0, fields["reasoning_output_tokens"] ?? 0)
            let nonCachedInput = max(0, rawInput - cached)
            let nonReasoningOutput = max(0, rawOutput - reasoning)
            let categorized = nonCachedInput + cached + nonReasoningOutput + reasoning
            let uncategorized = categorized > 0 ? 0 : max(0, totalOnly)
            guard categorized + uncategorized > 0 else { return nil }
            let duration: TimeInterval? = {
                guard inResponse, let start = codexStart, let ts else { return nil }
                let dt = ts.timeIntervalSince(start)
                return dt > 0 ? dt : nil
            }()
            // Codex 只有在存在单步 last_token_usage 时才能可靠得出上下文长度，
            // 绝不拿会话累计 total_token_usage 冒充当前上下文。
            let contextTokens = (hasLastUsage && rawInput > 0) ? rawInput : nil
            return RawCodexStep(
                id: "codex:\(index):\(suffix)",
                timestamp: ts,
                model: currentModel,
                input: nonCachedInput,
                cached: cached,
                output: nonReasoningOutput,
                reasoning: reasoning,
                uncategorizedTotal: uncategorized,
                contextTokens: contextTokens,
                duration: duration,
                rawInput: rawInput,
                rawOutput: rawOutput
            )
        }

        for line in lines {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let payload = obj["payload"] as? [String: Any] else { continue }
            if let m = payload["model"] as? String, !m.isEmpty {
                currentModel = m
                if firstModel == nil { firstModel = m }
            }
            let type = obj["type"] as? String
            let ptype = payload["type"] as? String ?? ""
            let ts = (obj["timestamp"] as? String).flatMap(StatusService.timestamp)
            if type == "token_usage_record", let usage = payload["usage"] as? [String: Any] {
                let fields = [
                    "input_tokens": (usage["input_tokens"] as? NSNumber)?.intValue ?? 0,
                    "cached_input_tokens": (usage["cached_input_tokens"] as? NSNumber)?.intValue ?? 0,
                    "output_tokens": (usage["output_tokens"] as? NSNumber)?.intValue ?? 0,
                    "reasoning_output_tokens": (usage["reasoning_output_tokens"] as? NSNumber)?.intValue ?? 0,
                ]
                let totalOnly = (usage["total_tokens"] as? NSNumber)?.intValue ?? 0
                if let step = makeStep(ts: ts, fields: fields, totalOnly: totalOnly,
                                       hasLastUsage: (fields["input_tokens"] ?? 0) > 0,
                                       suffix: "rec", index: rawSteps.count + 1) {
                    pendingRecordIndex = rawSteps.count
                    rawSteps.append(step)
                }
                codexStart = nil
                inResponse = false
            } else if ptype == "token_count", let info = payload["info"] as? [String: Any] {
                if let win = (info["model_context_window"] as? NSNumber)?.intValue, win > 0 {
                    contextWindow = win
                }
                guard let total = info["total_token_usage"] as? [String: Any],
                      let cumulative = (total["total_tokens"] as? NSNumber)?.intValue else { continue }
                let lastUsage = info["last_token_usage"] as? [String: Any]
                func extract(_ dict: [String: Any]) -> [String: Int] {
                    [
                        "input_tokens": (dict["input_tokens"] as? NSNumber)?.intValue ?? 0,
                        "cached_input_tokens": (dict["cached_input_tokens"] as? NSNumber)?.intValue ?? 0,
                        "output_tokens": (dict["output_tokens"] as? NSNumber)?.intValue ?? 0,
                        "reasoning_output_tokens": (dict["reasoning_output_tokens"] as? NSNumber)?.intValue ?? 0,
                    ]
                }
                let cumulativeFields = extract(total)
                // 尾部采样（>128 KiB）若首条 token_count 只有累计值且没有 last_token_usage，
                // 无法得知截断点之前的增量基线，只能记为基线并跳过，不能把历史累计当近期新调用。
                if isPartialTail, previousTotal == nil, lastUsage == nil {
                    previousTotal = cumulative
                    previousFields = cumulativeFields
                    pendingRecordIndex = nil
                    continue
                }
                let deltaFields: [String: Int]
                let deltaTotal: Int
                if let previousTotal, cumulative == previousTotal {
                    deltaFields = [:]
                    deltaTotal = 0
                } else if let lastUsage {
                    deltaFields = extract(lastUsage)
                    deltaTotal = max(0, (lastUsage["total_tokens"] as? NSNumber)?.intValue ?? 0)
                } else if let previousTotal {
                    deltaFields = cumulativeFields.reduce(into: [:]) { acc, entry in
                        acc[entry.key] = max(0, entry.value - (previousFields[entry.key] ?? 0))
                    }
                    deltaTotal = max(0, cumulative - previousTotal)
                } else {
                    deltaFields = cumulativeFields
                    deltaTotal = max(0, cumulative)
                }
                previousTotal = cumulative
                previousFields = cumulativeFields
                guard !deltaFields.isEmpty || deltaTotal > 0 else { continue }
                if let idx = pendingRecordIndex, rawSteps.indices.contains(idx) {
                    // 合并配对的 token_count 到刚记录的 token_usage_record：
                    // 仅当后续记录实际提供了分类字段时覆盖，避免只有 total_tokens 的记录把已有分类清零。
                    let prev = rawSteps[idx]
                    let rawIn = max(0, deltaFields["input_tokens"] ?? 0)
                    let cached = max(0, deltaFields["cached_input_tokens"] ?? 0)
                    let rawOut = max(0, deltaFields["output_tokens"] ?? 0)
                    let reasoning = max(0, deltaFields["reasoning_output_tokens"] ?? 0)
                    let nonCachedIn = max(0, rawIn - cached)
                    let nonReasoningOut = max(0, rawOut - reasoning)
                    let hasNewCategories = (nonCachedIn + cached + nonReasoningOut + reasoning) > 0
                    let prevCategorized = prev.input + prev.cached + prev.output + prev.reasoning
                    rawSteps[idx] = RawCodexStep(
                        id: prev.id,
                        timestamp: ts ?? prev.timestamp,
                        model: prev.model ?? currentModel,
                        input: hasNewCategories ? nonCachedIn : prev.input,
                        cached: hasNewCategories ? cached : prev.cached,
                        output: hasNewCategories ? nonReasoningOut : prev.output,
                        reasoning: hasNewCategories ? reasoning : prev.reasoning,
                        uncategorizedTotal: (hasNewCategories || prevCategorized > 0)
                            ? 0 : max(deltaTotal, prev.uncategorizedTotal),
                        contextTokens: (lastUsage != nil && rawIn > 0) ? rawIn : prev.contextTokens,
                        duration: prev.duration,
                        rawInput: hasNewCategories ? rawIn : prev.rawInput,
                        rawOutput: hasNewCategories ? rawOut : prev.rawOutput
                    )
                    pendingRecordIndex = nil
                } else if let step = makeStep(ts: ts, fields: deltaFields, totalOnly: deltaTotal,
                                              hasLastUsage: lastUsage != nil,
                                              suffix: "cnt", index: rawSteps.count + 1) {
                    rawSteps.append(step)
                    codexStart = nil
                    inResponse = false
                }
            } else if type == "response_item" {
                pendingRecordIndex = nil
                if ptype.hasSuffix("_output")
                    || (ptype == "message" && payload["role"] as? String != "assistant") {
                    lastInput = ts
                } else if !inResponse {
                    inResponse = true
                    codexStart = lastInput
                }
            } else if type == "event_msg", ptype == "user_message" {
                pendingRecordIndex = nil
                lastInput = ts
            }
        }
        // 全量解析沿用 StatusService.codexUsageEvents：开头用量归属文件首个声明的模型；
        // 128 KiB 尾部采样无法得知截断点前是否切过模型，不把切换前的步骤错误归给后续新模型。
        let defaultModel = isPartialTail ? "" : (firstModel ?? fallbackModel)
        var steps: [SessionStep] = []
        var unpriced = Set<String>()
        for (idx, raw) in rawSteps.enumerated() {
            let resolvedModel = raw.model ?? defaultModel
            let cost = stepCost(rawModel: resolvedModel, kind: .codex,
                                input: raw.input, cacheRead: raw.cached, cacheWrite: 0,
                                output: raw.output, reasoning: raw.reasoning,
                                pricing: pricing, unpriced: &unpriced)
            steps.append(SessionStep(
                id: raw.id,
                index: idx + 1,
                timestamp: raw.timestamp,
                model: resolvedModel,
                inputTokens: raw.input,
                cacheReadTokens: raw.cached,
                cacheWriteTokens: 0,
                outputTokens: raw.output,
                reasoningTokens: raw.reasoning,
                contextTokens: raw.contextTokens,
                durationSeconds: raw.duration,
                cost: cost,
                uncategorizedTotalTokens: raw.uncategorizedTotal
            ))
        }
        return (steps, unpriced, contextWindow)
    }

    static func parseGeminiSteps(_ messages: [[String: Any]], antigravity: Bool,
                                 fileModified: Date? = nil, observedEnds: [Int: Date] = [:],
                                 pricing: [String: ModelPricing])
        -> (steps: [SessionStep], unpriced: Set<String>) {
        var steps: [SessionStep] = []
        var unpriced = Set<String>()
        if antigravity {
            // 与 StatusService.geminiUsageEvents 一致：按 step_index 去重保留最后一份有效 DONE 用量，
            // 同时避免同一步重复写入导致 SwiftUI ForEach 出现重复 id。
            var agyOrder: [String] = []
            var agyByKey: [String: (timestamp: Date?, model: String, input: Int, cacheRead: Int,
                                    output: Int, context: Int?, duration: TimeInterval?, cost: Double?)] = [:]
            for i in messages.indices {
                let msg = messages[i]
                guard msg["type"] as? String == "PLANNER_RESPONSE",
                      (msg["status"] as? String ?? "DONE") == "DONE" else { continue }
                let input = max(0, (msg["input_tokens"] as? NSNumber)?.intValue ?? 0)
                let cacheRead = max(0, (msg["cache_read_tokens"] as? NSNumber)?.intValue ?? 0)
                let output = max(0, (msg["output_tokens"] as? NSNumber)?.intValue ?? 0)
                guard input + cacheRead + output > 0 else { continue }
                let start = StatusService.timestamp(msg["created_at"])
                let stepIdx = (msg["step_index"] as? NSNumber)?.intValue
                let end: Date? = {
                    guard let start else { return nil }
                    if messages.indices.contains(i + 1) {
                        let next = messages[i + 1]
                        if next["type"] as? String != "USER_INPUT",
                           next["source"] as? String != "USER_EXPLICIT",
                           next["source"] as? String != "SYSTEM" {
                            return StatusService.timestamp(next["created_at"])
                        } else if let stepIdx {
                            return observedEnds[stepIdx]
                        }
                        return nil
                    } else if let stepIdx, let recorded = observedEnds[stepIdx] {
                        return recorded
                    } else if let mtime = fileModified, mtime.timeIntervalSince(start) <= 600 {
                        return mtime
                    }
                    return nil
                }()
                let duration: TimeInterval? = {
                    guard let start, let end else { return nil }
                    let dt = end.timeIntervalSince(start)
                    return dt > 0 ? dt : nil
                }()
                let rawModel = msg["model"] as? String ?? ""
                let cost = stepCost(rawModel: rawModel, kind: .gemini,
                                    input: input, cacheRead: cacheRead, cacheWrite: 0,
                                    output: output, reasoning: 0,
                                    pricing: pricing, unpriced: &unpriced)
                let context = input + cacheRead
                let key = stepIdx.map { "agy:\($0)" } ?? "agy:line:\(i)"
                if agyByKey[key] == nil { agyOrder.append(key) }
                agyByKey[key] = (end ?? start, rawModel, input, cacheRead, output,
                                 context > 0 ? context : nil, duration, cost)
            }
            for key in agyOrder {
                guard let item = agyByKey[key] else { continue }
                steps.append(SessionStep(
                    id: key,
                    index: steps.count + 1,
                    timestamp: item.timestamp,
                    model: item.model,
                    inputTokens: item.input,
                    cacheReadTokens: item.cacheRead,
                    cacheWriteTokens: 0,
                    outputTokens: item.output,
                    reasoningTokens: 0,
                    contextTokens: item.context,
                    durationSeconds: item.duration,
                    cost: item.cost
                ))
            }
        } else {
            var lastInput: Date?
            for (i, msg) in messages.enumerated() {
                let type = msg["type"] as? String
                if type == "user" {
                    lastInput = StatusService.timestamp(msg["timestamp"])
                } else if type == "gemini" {
                    let ts = StatusService.timestamp(msg["timestamp"])
                    if let tokens = msg["tokens"] as? [String: Any] {
                        let rawInput = max(0, (tokens["input"] as? NSNumber)?.intValue ?? 0)
                        let cached = max(0, (tokens["cached"] as? NSNumber)?.intValue ?? 0)
                        let output = max(0, (tokens["output"] as? NSNumber)?.intValue ?? 0)
                        let thoughts = max(0, (tokens["thoughts"] as? NSNumber)?.intValue ?? 0)
                        let tool = max(0, (tokens["tool"] as? NSNumber)?.intValue ?? 0)
                        let nonCachedInput = max(0, rawInput - cached) + tool
                        if nonCachedInput + cached + output + thoughts > 0 {
                            let duration: TimeInterval? = {
                                guard let start = lastInput, let end = ts else { return nil }
                                let dt = end.timeIntervalSince(start)
                                return dt > 0 ? dt : nil
                            }()
                            let rawModel = msg["model"] as? String ?? ""
                            let cost = stepCost(rawModel: rawModel, kind: .gemini,
                                                input: nonCachedInput, cacheRead: cached, cacheWrite: 0,
                                                output: output, reasoning: thoughts,
                                                pricing: pricing, unpriced: &unpriced)
                            let id = (msg["id"] as? String) ?? "\(i)"
                            steps.append(SessionStep(
                                id: "gemini:\(id)",
                                index: steps.count + 1,
                                timestamp: ts,
                                model: rawModel,
                                inputTokens: nonCachedInput,
                                cacheReadTokens: cached,
                                cacheWriteTokens: 0,
                                outputTokens: output,
                                reasoningTokens: thoughts,
                                contextTokens: rawInput > 0 ? rawInput : nil,
                                durationSeconds: duration,
                                cost: cost
                            ))
                        }
                    }
                    let toolEnd = (msg["toolCalls"] as? [[String: Any]])?
                        .compactMap { StatusService.timestamp($0["timestamp"]) }
                        .max()
                    if let nextStart = toolEnd ?? ts { lastInput = nextStart }
                }
            }
        }
        return (steps, unpriced)
    }
}
