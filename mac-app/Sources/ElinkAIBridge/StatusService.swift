import Foundation

final class StatusService {
    private struct HookState {
        let state: String
        let at: Date
    }

    private let usage: UsageFetcher
    private let store: UsageStore?
    private weak var cluster: ClusterManager?
    private let lock = NSLock()
    /// 只保护日志解析与其缓存（`cached`、Claude 偏移量、Codex 逐文件缓存）。
    /// 与 `lock` 分开：解析可能要几百毫秒，期间 hook 事件和主线程的
    /// `updateSessions` 不该跟着排队。先取 logsLock 再取 lock，顺序固定。
    private let logsLock = NSLock()
    private var cached: BridgeSnapshot?
    private var cachedAt = Date.distantPast
    private var hooks: [String: HookState] = [:]
    private var needsInput: [String: Date] = [:]
    /// 有会话正停在批准或提问上的 provider，每轮会话扫描整体替换
    private var waitingProviders = Set<String>()
    private var currentSessions: [BridgeSessionSummary] = []
    private var recentEvents: [BridgeRecentEvent] = []
    private var historyMaintenanceRetryPending = false
    /// Claude transcript 的增量读取状态：每个文件已经解析到第几个字节，以及跨轮
    /// 保留的累加器。
    ///
    /// 以前每轮都把当天的 transcript 从第 0 字节整个重读一遍。这份工作量正比于
    /// 「今天写了多少」，而它每 5 秒发生一次：实测 13.5MB 要 680ms，一天下来越攒
    /// 越慢——一个只是在后台报数的菜单栏应用，稳定占掉一个核的 15%，傍晚更高。
    ///
    /// 累加器按 message id 去重、同一 id 取较大值，所以只喂新追加的字节，结果与
    /// 全量重放一致。
    private var claudeOffsets: [String: UInt64] = [:]
    private var claudeAccumulator = ClaudeUsageAccumulator()
    private var claudeAccumulatorKey = ""
    /// Codex 的解析器跨行有状态（从累计值算增量），不适合切成片段喂。这里只做
    /// 「文件没动过就不重解析」，随时间变化的 state 仍然每轮重算。
    private var codexCache: (latest: Date?, day: String, timeZoneID: String, status: AgentStatus)?
    /// 逐文件的 Codex 解析结果，大小或 mtime 变了才整份重读该文件。
    ///
    /// 以前任一文件变化就把当天所有文件整批重读（实测 11 个文件 5.5MB），而通常
    /// 只有正在跑的那一两个会话在追加。事件与时区无关，按天/小时分桶每轮现做。
    /// 仍是整份文件解析而非续读：跨行状态见 `codexUsageEvents`，截断续读会重复计数。
    private var codexFiles: [String: (size: Int, mtime: Date, usage: CodexFileUsage)] = [:]
    private var geminiCache: (latest: Date?, day: String, timeZoneID: String, status: AgentStatus)?
    private var geminiFiles: [String: (size: Int, mtime: Date, events: [(date: Date, model: String, tokens: Int, categories: [String: Int])])] = [:]

    private var grokFiles: [String: (size: Int, mtime: Date, turns: [GrokUsage.Turn])] = [:]

    private static let claudeRoot = URL(
        fileURLWithPath: ("~/.claude/projects" as NSString).expandingTildeInPath)
    static let codexRoot = URL(
        fileURLWithPath: ("~/.codex/sessions" as NSString).expandingTildeInPath)
    private static let geminiRoot = URL(
        fileURLWithPath: ("~/.gemini/tmp" as NSString).expandingTildeInPath)
    static let antigravityBrainRoots = [
        URL(fileURLWithPath: ("~/.gemini/antigravity-cli/brain" as NSString).expandingTildeInPath),
        URL(fileURLWithPath: ("~/.gemini/antigravity/brain" as NSString).expandingTildeInPath),
    ]

    init(usage: UsageFetcher, store: UsageStore? = nil, cluster: ClusterManager? = nil) {
        self.usage = usage
        self.store = store
        self.cluster = cluster
    }

    func snapshot() -> BridgeSnapshot {
        let local = localSnapshotForSync()
        guard let cluster else { return local }
        return cluster.aggregate(
            local: local,
            localEmailHints: usage.localEmailHints { identity in
                cluster.protectedQuotaID(identity)
            }
        )
    }

    func localSnapshotForSync() -> BridgeSnapshot {
        let value = logsLock.holding { () -> BridgeSnapshot in
            if let cached, Date().timeIntervalSince(cachedAt) < 5 { return cached }
            let value = readLogs()
            cached = value
            cachedAt = Date()
            return value
        }
        return applyingQuota(to: value)
    }

    func applyingQuota(to input: BridgeSnapshot) -> BridgeSnapshot {
        var value = input
        return lock.holding {
            value.generatedAt = Date()
            value.claude = overlay(value.claude, provider: "claude", usages: [usage.claude])
            value.codex = overlay(value.codex, provider: "codex", usages: [usage.codex])
            value.gemini = overlay(value.gemini, provider: "gemini", usages: usage.geminiUsages)
            if let grok = usage.grok { value.grok = overlay(value.grok, provider: "grok", usages: [grok]) }
            value.usageFetchedAt = Self.latestUsageFetchedAt(
                claude: value.claude.usageFetchedAt,
                codex: value.codex.usageFetchedAt,
                gemini: value.gemini.usageFetchedAt
            )
            value.currentSessions = currentSessions
            value.recentEvents = recentEvents.filter {
                Date().timeIntervalSince($0.occurredAt) < 6 * 3600
            }
            return value
        }
    }

    static func latestUsageFetchedAt(claude: Date?, codex: Date?, gemini: Date? = nil) -> Date? {
        [claude, codex, gemini].compactMap { $0 }.max()
    }

    func recordEvent(agent: String, event: String, message: String?) {
        guard ["claude", "codex", "gemini"].contains(agent) else { return }
        lock.holding {
            let now = Date()
            if ["PermissionRequest", "Elicitation"].contains(event)
                || (event == "Notification" && isPermission(message)) {
                if !waitingProviders.contains(agent),
                   !Self.attentionIsCurrent(previousAt: needsInput[agent], now: now) {
                    appendRecentEvent(provider: agent, kind: "needs_input", at: now)
                }
                needsInput[agent] = now
                return
            }
            let working = ["UserPromptSubmit", "PreToolUse", "PostToolUse", "SubagentStart",
                           "SubagentStop", "PreCompact", "PostCompact", "WorktreeCreate"]
            let idle = ["Stop", "SessionEnd", "SessionStart"]
            let state: String
            if working.contains(event) { state = "working" }
            else if idle.contains(event) { state = "idle" }
            else { return }
            let sameCurrentState = Self.stateIsCurrent(
                previousState: hooks[agent]?.state, previousAt: hooks[agent]?.at,
                state: state, now: now
            )
            if !sameCurrentState {
                appendRecentEvent(provider: agent, kind: state, at: now)
            }
            hooks[agent] = HookState(state: state, at: now)
            needsInput.removeValue(forKey: agent)
        }
    }

    func updateSessions(_ sessions: [AgentSession]) {
        let waiting = Set(sessions.filter(\.anyNeedsYou).map { Self.providerKey($0.kind) })
        lock.holding {
            currentSessions = Self.sessionSummaries(sessions)
            let now = Date()
            for provider in waiting.subtracting(waitingProviders).sorted()
            where !Self.attentionIsCurrent(previousAt: needsInput[provider], now: now) {
                appendRecentEvent(provider: provider, kind: "needs_input", at: now)
            }
            waitingProviders = waiting
        }
    }

    private static func providerKey(_ kind: AgentKind) -> String {
        switch kind {
        case .claude: return "claude"
        case .codex: return "codex"
        case .gemini: return "gemini"
        case .grok: return "grok"
        }
    }

    static func sessionSummaries(_ sessions: [AgentSession]) -> [BridgeSessionSummary] {
        // 只有三个位置，按活动时间取：等待状态已由 needs_input 单独上报，
        // 沿用界面的置顶顺序会挤掉正在运行的会话
        // 设备端不认识 Grok，会丢掉这一条，不能让它占掉位置
        sessions.filter { $0.anyLive && $0.kind != .grok }.sorted { $0.effectiveActivity > $1.effectiveActivity }.prefix(3).map { session in
            let rawID = session.threadID.isEmpty
                ? URL(fileURLWithPath: session.id).deletingPathExtension().lastPathComponent
                : session.threadID
            return BridgeSessionSummary(
                id: protocolText(rawID, limit: 128),
                provider: providerKey(session.kind),
                project: protocolText(session.title, limit: 80),
                model: protocolText(session.model, limit: 80),
                state: session.anyBusy ? "working" : "idle",
                updatedAt: session.lastActivity ?? session.effectiveLastModified
            )
        }
    }

    static func attentionIsCurrent(previousAt: Date?, now: Date) -> Bool {
        previousAt.map { now.timeIntervalSince($0) < 300 } ?? false
    }

    static func stateIsCurrent(previousState: String?, previousAt: Date?,
                               state: String, now: Date) -> Bool {
        guard previousState == state, let previousAt else { return false }
        let activeFor: TimeInterval = state == "working" ? 600 : 60
        return now.timeIntervalSince(previousAt) < activeFor
    }

    private func appendRecentEvent(provider: String, kind: String, at: Date) {
        recentEvents.insert(BridgeRecentEvent(
            id: "\(provider)-\(kind)-\(Int(at.timeIntervalSince1970))",
            provider: provider,
            kind: kind,
            occurredAt: at
        ), at: 0)
        if recentEvents.count > 3 { recentEvents.removeLast(recentEvents.count - 3) }
    }

    private static func protocolText(_ value: String, limit: Int) -> String {
        let printable = value.components(separatedBy: .controlCharacters).joined(separator: " ")
        return String(printable.prefix(limit))
    }

    private func overlay(_ input: AgentStatus, provider: String, usages: @autoclosure () -> [ProviderUsage]) -> AgentStatus {
        var value = input
        if self.usage.accountsInvalid {
            value.quota = ProviderUsage(error: tr("accounts.json 配置无效", "Invalid accounts.json"))
        } else if let accounts = self.usage.accounts(for: provider) {
            // An unavailable named pool must not enable automatic discovery or inherit log windows.
            value.accounts = accounts.isEmpty ? nil : accounts
            value.quota = accounts.first?.usage ?? ProviderUsage()
        } else {
            let observations = usages()
            let accounts = observations.compactMap { usage -> QuotaAccount? in
                if observations.count > 1, usage.quotaOwnerID == nil {
                    let product = usage.quotaSource?.hasPrefix("gemini-code-assist:") == true ? "Gemini CLI" : "Antigravity"
                    return QuotaIdentity.node(cluster?.nodeID ?? "local", name: product, usage: usage)
                }
                return QuotaIdentity.automatic(usage) { identity in
                    cluster?.protectedQuotaID(identity) ?? ClusterCrypto.protectedQuotaID(identity)
                }
            }
            value.accounts = accounts.isEmpty ? nil : accounts
            // Logs may belong to a previous login. Keep each observation whole,
            // including its timestamp, even when the current owner is unknown.
            let usage = observations.first ?? ProviderUsage()
            if let first = accounts.first {
                value.quota = first.usage
            } else if usage.hasWindows {
                value.quota = usage
            } else {
                // No identified account or quota: keep the log snapshot as-is.
                value.error = usage.error
            }
        }
        if let hook = hooks[provider] {
            let age = Date().timeIntervalSince(hook.at)
            if hook.state == "working", age < 600 { value.state = "working" }
            if hook.state == "idle", age < 60, value.state == "working" { value.state = "idle" }
        }
        value.needsInput = waitingProviders.contains(provider)
            || (needsInput[provider].map { Date().timeIntervalSince($0) < 300 } ?? false)
        return value
    }

    private func readLogs() -> BridgeSnapshot {
        let timeZone = Self.aggregationCalendar.timeZone
        // 两家 provider 共用一次定价表读取：它要落一次盘，读两遍是白读的
        let prices = Pricing.table()
        let grok = readGrok()
        return BridgeSnapshot(
            claude: readClaude(in: timeZone, prices: prices),
            codex: readCodex(in: timeZone, prices: prices),
            gemini: readGemini(in: timeZone, prices: prices),
            grok: grok.status,
            grokDays: grok.days,
            generatedAt: Date(),
            usageFetchedAt: nil
        )
    }

    private func readClaude(in timeZone: TimeZone,
                            prices: [String: ModelPricing]) -> AgentStatus {
        let files = Self.jsonlFiles(at: Self.claudeRoot) ?? []
        let latest = latestModification(files)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: Date())
        let dayKey = Self.dayKeyMaker(timeZone)
        // 只回写今日：今天修改过的文件可能包含更早的行，但早前日期的数据在此并不完整
        let today = dayKey(Date())
        // 跨天或改时区就重来：累加器只该装当天、且按当前时区分桶的数据
        let key = "\(today)\u{1f}\(timeZone.identifier)"
        if claudeAccumulatorKey != key {
            claudeAccumulator = ClaudeUsageAccumulator()
            claudeOffsets = [:]
            claudeAccumulatorKey = key
        }
        let accumulator = claudeAccumulator
        for file in files where (modification(file) ?? .distantPast) >= start {
            appendNewClaudeLines(of: file, into: accumulator)
        }
        let totals = accumulator.dailyTotals(dayKey: dayKey)[today] ?? [:]
        store?.record(
            day: today, provider: "claude", models: totals,
            expectedBucketTimeZone: timeZone.identifier, preservingResidue: true
        )
        store?.recordHourly(
            day: today, provider: "claude",
            hours: Self.hourBuckets(
                from: accumulator.dailyTotals(dayKey: Self.hourKeyMaker(timeZone)), day: today),
            expectedBucketTimeZone: timeZone.identifier
        )
        store?.recordCategories(
            day: today, provider: "claude",
            categories: accumulator.dailyCategoryTotals(dayKey: dayKey)[today] ?? [:],
            expectedBucketTimeZone: timeZone.identifier
        )
        let modelCategories = accumulator.dailyModelCategoryTotals(dayKey: dayKey)[today] ?? [:]
        store?.recordModelCategories(
            day: today, provider: "claude",
            usage: modelCategories,
            expectedBucketTimeZone: timeZone.identifier
        )
        let models = Self.sorted(totals)
        let cost = Self.todayCost(modelCategories, prices: prices)
        return AgentStatus(
            state: state(latest),
            tokensToday: models.reduce(0) { $0 + $1.tokens },
            modelUsageToday: models,
            costToday: cost.cost,
            unpricedModels: cost.unpriced
        )
    }

    /// 今日用量的 API 等价成本。取的是刚解析出来的 模型×分类 明细，与并排显示的
    /// token 数出自同一次解析——当天还没落盘时两个数也已经对得上。
    ///
    /// 一条明细都没有时返回 nil 而不是 0：「今天没用」和「算不出来」在屏幕上
    /// 必须长得不一样。
    static func todayCost(_ usage: [String: [String: Int]],
                          prices: [String: ModelPricing]) -> (cost: Double?, unpriced: [String]) {
        guard !usage.isEmpty else { return (nil, []) }
        let rows = usage.flatMap { model, categories in
            categories.map {
                ModelCategoryUsage(day: "", provider: "", model: model,
                                   category: $0.key, tokens: $0.value)
            }
        }
        let result = Pricing.total(rows: rows, table: prices)
        return (result.cost, result.unpriced.sorted())
    }

    /// 只把上次之后追加的字节喂给累加器。
    ///
    /// 停在最后一个换行符：JSONL 是一边写一边读的，最后一行很可能只写了一半，
    /// 解析半行只会得到一条解不开的记录，而下一轮它就完整了。
    /// 这一轮该从哪个字节读起；nil 表示没有新内容，连打开文件都不必。
    ///
    /// 比记下的偏移量还短，说明文件被截断或整个换掉了（会话重写、日志轮换），
    /// 这时旧偏移量指向的位置已经不是原来那行，只能从头再来。累加器按 message id
    /// 去重，重放一遍不会把用量算两次。
    static func resumeOffset(size: UInt64, recorded: UInt64) -> UInt64? {
        let from = size < recorded ? 0 : recorded
        return size > from ? from : nil
    }

    private func appendNewClaudeLines(of file: URL, into accumulator: ClaudeUsageAccumulator) {
        let path = file.path
        guard let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize else { return }
        let total = UInt64(size)
        guard let from = Self.resumeOffset(size: total, recorded: claudeOffsets[path] ?? 0) else {
            return
        }
        // 中途读失败时不推进偏移量，下一轮重读；累加器会去重
        guard let end = try? JSONLines.read(file, from: from, containing: ClaudeUsageAccumulator.needles, { line, complete in
            if complete { accumulator.add(line: line) }
        }) else { return }
        claudeOffsets[path] = end
    }

    func readCodex(in timeZone: TimeZone,
                   prices: [String: ModelPricing],
                   root: URL = StatusService.codexRoot,
                   now: Date = Date()) -> AgentStatus {
        let files = Self.jsonlFiles(at: root) ?? []
        let latest = latestModification(files)
        let dayKey = Self.dayKeyMaker(timeZone)
        let today = dayKey(now)
        // 文件一个字节都没动过，重解析一遍必然得到同样的数字。唯独 state 要重算：
        // 它是拿最后写入时间和此刻比出来的，同一份文件放着不动也会从「工作中」
        // 变成「空闲」。
        if let cache = codexCache,
           cache.latest == latest,
           cache.day == today,
           cache.timeZoneID == timeZone.identifier {
            var status = cache.status
            status.state = state(latest)
            return status
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: now)
        let hourKey = Self.hourKeyMaker(timeZone)
        var daily: [String: [String: Int]] = [:]
        var hourlyKeyed: [String: [String: Int]] = [:]
        var dailyCategories: [String: [String: Int]] = [:]
        var dailyModelCategories: [String: [String: [String: Int]]] = [:]
        var latestRateLimits: [String: Any]?
        var latestRateLimitsTimestamp = ""
        var seen = Set<String>()
        for file in files {
            guard let mtime = modification(file), mtime >= start else { continue }
            let path = file.path
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
            let usage: CodexFileUsage
            if let hit = codexFiles[path], hit.size == size, hit.mtime == mtime {
                usage = hit.usage
            } else {
                guard let parsed = autoreleasepool(invoking: {
                    (try? Self.codexUsageLines(of: file)).map(Self.codexFileUsage(lines:))
                }) else { continue }
                usage = parsed
                codexFiles[path] = (size, mtime, usage)
            }
            seen.insert(path)
            // 事件解析一次，按天/按小时/按分类/按模型×分类各分桶一遍
            let events = usage.events
            Self.merge(Self.bucketCodexEvents(events, dayKey: dayKey), into: &daily)
            Self.merge(Self.bucketCodexEvents(events, dayKey: hourKey), into: &hourlyKeyed)
            Self.merge(Self.bucketCodexCategories(events, dayKey: dayKey), into: &dailyCategories)
            Self.merge(Self.bucketCodexModelCategories(events, dayKey: dayKey),
                       into: &dailyModelCategories)
            if let limits = usage.rateLimits, usage.rateLimitsTimestamp >= latestRateLimitsTimestamp {
                latestRateLimitsTimestamp = usage.rateLimitsTimestamp
                latestRateLimits = limits
            }
        }
        // 跨天后昨天的文件不再参与，缓存随之清掉
        codexFiles = codexFiles.filter { seen.contains($0.key) }
        let totals = daily[today] ?? [:]
        store?.record(
            day: today, provider: "codex", models: totals,
            expectedBucketTimeZone: timeZone.identifier, preservingResidue: true
        )
        store?.recordHourly(
            day: today, provider: "codex",
            hours: Self.hourBuckets(from: hourlyKeyed, day: today),
            expectedBucketTimeZone: timeZone.identifier
        )
        store?.recordModelCategories(
            day: today, provider: "codex",
            usage: dailyModelCategories[today] ?? [:],
            expectedBucketTimeZone: timeZone.identifier
        )
        store?.recordCategories(
            day: today, provider: "codex",
            categories: dailyCategories[today] ?? [:],
            expectedBucketTimeZone: timeZone.identifier
        )
        let models = Self.sorted(totals)
        let windows = latestRateLimits.map(UsageFetcher.codexLogWindows)
        let rateLimitDate = Self.timestamp(latestRateLimitsTimestamp)
        let cost = Self.todayCost(dailyModelCategories[today] ?? [:], prices: prices)
        let status = AgentStatus(
            state: state(latest),
            tokensToday: models.reduce(0) { $0 + $1.tokens },
            modelUsageToday: models,
            primary: windows?.primary ?? UsageWindow(),
            weekly: windows?.weekly ?? UsageWindow(),
            costToday: cost.cost,
            unpricedModels: cost.unpriced,
            usageFetchedAt: rateLimitDate,
            usageCached: windows != nil
        )
        codexCache = (latest, today, timeZone.identifier, status)
        return status
    }

    /// 费用直接用 xAI 记在日志里的数，不经过定价表，也不进用量库。Grok 2 不记费用，按未定价显示。
    private func readGrok() -> (status: AgentStatus, days: GrokUsage.Days) {
        guard let home = usage.grokHome else { return (AgentStatus(), [:]) }
        let now = Date()
        let monthStart = GrokUsage.monthStart(now)
        let files = GrokUsage.sessionFiles(in: home)
        var recent: [String: (size: Int, mtime: Date, turns: [GrokUsage.Turn])] = [:]
        for file in files {
            guard let mtime = modification(file), mtime >= monthStart else { continue }
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
            if let hit = grokFiles[file.path], hit.size == size, hit.mtime == mtime {
                recent[file.path] = hit
            } else if let turns = GrokUsage.turns(in: file) {
                recent[file.path] = (size, mtime, turns)
            }
        }
        grokFiles = recent
        let days = GrokUsage.days(GrokUsage.unique(recent.values.flatMap(\.turns)), since: monthStart)
        let cost = GrokUsage.costSummary(days, now: now)
        return (AgentStatus(
            state: state(latestModification(files)),
            tokensToday: cost.todayTokens,
            modelUsageToday: Self.sorted((days[Self.dayKey(now)] ?? [:]).mapValues(\.tokens)),
            costToday: cost.todayTokens > 0 ? cost.todayCost : nil,
            unpricedModels: cost.unpricedModels
        ), days)
    }

    private func readGemini(in timeZone: TimeZone,
                            prices: [String: ModelPricing]) -> AgentStatus {
        let files = Self.geminiChatFiles(at: Self.geminiRoot) ?? []
        let latest = latestModification(files)
        let dayKey = Self.dayKeyMaker(timeZone)
        let today = dayKey(Date())
        if let cache = geminiCache,
           cache.latest == latest,
           cache.day == today,
           cache.timeZoneID == timeZone.identifier {
            var status = cache.status
            status.state = state(latest)
            return status
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let start = calendar.startOfDay(for: Date())
        let hourKey = Self.hourKeyMaker(timeZone)
        var daily: [String: [String: Int]] = [:]
        var hourlyKeyed: [String: [String: Int]] = [:]
        var dailyCategories: [String: [String: Int]] = [:]
        var dailyModelCategories: [String: [String: [String: Int]]] = [:]
        var seen = Set<String>()
        for file in files {
            guard let mtime = modification(file), mtime >= start else { continue }
            let path = file.path
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? -1
            let events: [(date: Date, model: String, tokens: Int, categories: [String: Int])]
            if let hit = geminiFiles[path], hit.size == size, hit.mtime == mtime {
                events = hit.events
            } else if let data = try? Data(contentsOf: file),
                      let parsed = Self.geminiUsageEvents(data: data, isJSONL: file.pathExtension == "jsonl") {
                events = parsed
                geminiFiles[path] = (size, mtime, events)
            } else if let hit = geminiFiles[path] {
                events = hit.events
            } else {
                continue
            }
            seen.insert(path)
            Self.merge(Self.bucketCodexEvents(events, dayKey: dayKey), into: &daily)
            Self.merge(Self.bucketCodexEvents(events, dayKey: hourKey), into: &hourlyKeyed)
            Self.merge(Self.bucketCodexCategories(events, dayKey: dayKey), into: &dailyCategories)
            Self.merge(Self.bucketCodexModelCategories(events, dayKey: dayKey),
                       into: &dailyModelCategories)
        }
        geminiFiles = geminiFiles.filter { seen.contains($0.key) }
        let totals = daily[today] ?? [:]
        store?.record(
            day: today, provider: "gemini", models: totals,
            expectedBucketTimeZone: timeZone.identifier, preservingResidue: true
        )
        store?.recordHourly(
            day: today, provider: "gemini",
            hours: Self.hourBuckets(from: hourlyKeyed, day: today),
            expectedBucketTimeZone: timeZone.identifier
        )
        store?.recordModelCategories(
            day: today, provider: "gemini",
            usage: dailyModelCategories[today] ?? [:],
            expectedBucketTimeZone: timeZone.identifier
        )
        store?.recordCategories(
            day: today, provider: "gemini",
            categories: dailyCategories[today] ?? [:],
            expectedBucketTimeZone: timeZone.identifier
        )
        let models = Self.sorted(totals)
        let cost = Self.todayCost(dailyModelCategories[today] ?? [:], prices: prices)
        let status = AgentStatus(
            state: state(latest),
            tokensToday: models.reduce(0) { $0 + $1.tokens },
            modelUsageToday: models,
            costToday: cost.cost,
            unpricedModels: cost.unpriced
        )
        geminiCache = (latest, today, timeZone.identifier, status)
        return status
    }

    static func geminiChatFiles(
        at root: URL,
        antigravityRoots: [URL] = antigravityBrainRoots
    ) -> [URL]? {
        let fm = FileManager.default
        var result: [URL] = []
        if fm.fileExists(atPath: root.path),
           let projects = try? fm.contentsOfDirectory(
               at: root,
               includingPropertiesForKeys: [.isDirectoryKey]
           ) {
            for project in projects {
                let chatsDir = project.appendingPathComponent("chats", isDirectory: true)
                guard let files = try? fm.contentsOfDirectory(
                    at: chatsDir,
                    includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey]
                ) else { continue }
                for url in files {
                    let name = url.lastPathComponent
                    guard name.hasPrefix("session-"),
                          url.pathExtension == "json" || url.pathExtension == "jsonl" else { continue }
                    result.append(url)
                }
            }
        }
        for brainRoot in antigravityRoots where fm.fileExists(atPath: brainRoot.path) {
            guard let conversations = try? fm.contentsOfDirectory(
                at: brainRoot,
                includingPropertiesForKeys: [.isDirectoryKey]
            ) else { continue }
            for conv in conversations {
                let transcript = conv
                    .appendingPathComponent(".system_generated/logs/transcript.jsonl")
                if fm.fileExists(atPath: transcript.path) {
                    result.append(transcript)
                }
            }
        }
        return result
    }

    /// 规范化 Gemini 模型名：去掉 Antigravity 附加的 effort/tier 后缀（如 `-medium`、
    /// `-high`、`-tiered`），便于合并统计并命中官方 API 定价表。
    static func normalizedGeminiModel(_ raw: String?) -> String {
        var name = normalizedModel(raw)
        for suffix in ["-xhigh", "-medium", "-high", "-low", "-max", "-tiered"] {
            if name.hasSuffix(suffix) {
                name = String(name.dropLast(suffix.count))
                break
            }
        }
        return name
    }

    /// 一条 Gemini 会话记录里的消息。Gemini CLI 的 `.jsonl` 是追加式操作日志：
    /// 消息行自带 `id`，`$set.messages` 整体替换消息列表，元数据行与 `.json`
    /// 整包也可能内嵌 `messages`。用量按消息 id 去重，所以把这些来源都摊平即可；
    /// `$rewindTo` 回退掉的消息 token 已经花出去了，照样计入。`$patch` 只改内容，
    /// 不带 token，原样返回后会被跳过。
    static func geminiRecordMessages(_ obj: [String: Any]) -> [[String: Any]] {
        if let set = obj["$set"] as? [String: Any] {
            return set["messages"] as? [[String: Any]] ?? []
        }
        if let messages = obj["messages"] as? [[String: Any]] { return messages }
        return [obj]
    }

    /// 解析单个 Gemini CLI 会话文件或 Antigravity `transcript.jsonl`（兼容 `.json`
    /// 整包与 `.jsonl` 流式格式）。`.json` 写入半截解析失败时返回 nil，调用方可保留缓存。
    static func geminiUsageEvents(
        data: Data,
        isJSONL: Bool = false
    ) -> [(date: Date, model: String, tokens: Int, categories: [String: Int])]? {
        var objects: [[String: Any]] = []
        if isJSONL {
            guard let text = String(data: data, encoding: .utf8) else { return nil }
            for line in text.split(separator: "\n") {
                guard let lineData = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                    continue
                }
                objects.append(contentsOf: geminiRecordMessages(obj))
            }
        } else {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            objects = geminiRecordMessages(root)
        }
        var byID: [String: (date: Date, model: String, tokens: Int, categories: [String: Int])] = [:]
        var idOrder: [String] = []
        var anonymous: [(date: Date, model: String, tokens: Int, categories: [String: Int])] = []
        for obj in objects {
            // 1. Gemini CLI 格式：{ timestamp, model, tokens: { input, cached, output, thoughts, tool, total } }
            if let tokens = obj["tokens"] as? [String: Any] {
                guard let date = timestamp(obj["timestamp"]) else { continue }
                let rawInput = max(0, (tokens["input"] as? NSNumber)?.intValue ?? 0)
                let cached = max(0, (tokens["cached"] as? NSNumber)?.intValue ?? 0)
                let output = max(0, (tokens["output"] as? NSNumber)?.intValue ?? 0)
                let thoughts = max(0, (tokens["thoughts"] as? NSNumber)?.intValue ?? 0)
                let tool = max(0, (tokens["tool"] as? NSNumber)?.intValue ?? 0)
                let rawTotal = max(0, (tokens["total"] as? NSNumber)?.intValue ?? 0)
                let nonCachedInput = max(0, rawInput - cached) + tool
                var categories: [String: Int] = [:]
                if nonCachedInput > 0 { categories["input"] = nonCachedInput }
                if output > 0 { categories["output"] = output }
                if cached > 0 { categories["cache_read"] = cached }
                if thoughts > 0 { categories["reasoning"] = thoughts }
                let sum = nonCachedInput + output + cached + thoughts
                let total = rawTotal > 0 ? rawTotal : sum
                guard total > 0 else { continue }
                let model = normalizedGeminiModel(obj["model"] as? String)
                let event = (date: date, model: model, tokens: total, categories: categories)
                if let id = obj["id"] as? String, !id.isEmpty {
                    if byID[id] == nil { idOrder.append(id) }
                    byID[id] = event
                } else {
                    anonymous.append(event)
                }
                continue
            }

            // 2. Antigravity transcript.jsonl 格式：
            // { step_index, created_at, model, input_tokens, cache_read_tokens, output_tokens }
            if let rawModel = obj["model"] as? String,
               rawModel.lowercased().contains("gemini"),
               let date = timestamp(obj["created_at"]) {
                let input = max(0, (obj["input_tokens"] as? NSNumber)?.intValue ?? 0)
                let cacheRead = max(0, (obj["cache_read_tokens"] as? NSNumber)?.intValue ?? 0)
                let output = max(0, (obj["output_tokens"] as? NSNumber)?.intValue ?? 0)
                let total = input + cacheRead + output
                guard total > 0 else { continue }
                var categories: [String: Int] = [:]
                if input > 0 { categories["input"] = input }
                if cacheRead > 0 { categories["cache_read"] = cacheRead }
                if output > 0 { categories["output"] = output }
                let model = normalizedGeminiModel(rawModel)
                let event = (date: date, model: model, tokens: total, categories: categories)
                if let step = (obj["step_index"] as? NSNumber)?.intValue {
                    let key = "step:\(step)"
                    if byID[key] == nil { idOrder.append(key) }
                    byID[key] = event
                } else {
                    anonymous.append(event)
                }
            }
        }
        return idOrder.compactMap { byID[$0] } + anonymous
    }

    /// 一次读取日志，再按一个或多个固定时区分桶。迁移时旧/新时区必须共用
    /// 同一份文件内容，否则两遍读取之间的追加或删除会伪造历史残差。
    /// `scannedCategories` 带回金额折算所需的 模型×分类 明细：时区 -> provider ->
    /// day -> model -> category -> tokens。与 token 总量出自同一次解析，不重复读盘。
    private func computeDailyTotals(
        in timeZones: [TimeZone],
        scannedCategories: inout [String: [String: DayModelCategories]]
    ) -> [String: UsageHistoryTotals]? {
        guard !timeZones.isEmpty else { return [:] }
        var dayKeys: [String: (Date) -> String] = [:]
        var cutoff = Date.distantFuture
        for timeZone in timeZones {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let candidate = calendar.date(
                byAdding: .day, value: -366, to: calendar.startOfDay(for: Date())
            ) ?? .distantPast
            cutoff = min(cutoff, candidate)
            dayKeys[timeZone.identifier] = Self.dayKeyMaker(timeZone)
        }
        let accumulator = ClaudeUsageAccumulator()
        guard let claudeFiles = Self.jsonlFiles(at: Self.claudeRoot),
              let codexFiles = Self.jsonlFiles(at: Self.codexRoot),
              let geminiFiles = Self.geminiChatFiles(at: Self.geminiRoot) else {
            Log.warning("usage maintenance could not enumerate history", category: "storage")
            return nil
        }
        for file in claudeFiles {
            guard let modified = modification(file) else {
                Log.warning("usage maintenance could not stat \(file.path)", category: "storage")
                return nil
            }
            guard modified >= cutoff else { continue }
            guard (try? JSONLines.read(file, containing: ClaudeUsageAccumulator.needles, { line, _ in
                _ = try JSONLines.text(line)
                accumulator.add(line: line)
            })) != nil else {
                Log.warning("usage maintenance could not read \(file.path)", category: "storage")
                return nil
            }
        }
        var codexDaily: [String: DailyUsageTotals] = [:]
        var codexCategories: [String: DayModelCategories] = [:]
        for file in codexFiles {
            guard let modified = modification(file) else {
                Log.warning("usage maintenance could not stat \(file.path)", category: "storage")
                return nil
            }
            guard modified >= cutoff else { continue }
            // 每个文件只做一次 JSON 解析，再按各时区分桶，迁移时不重复解析
            guard let events = autoreleasepool(invoking: {
                (try? Self.codexUsageLines(of: file)).map(Self.codexUsageEvents(lines:))
            }) else {
                Log.warning("usage maintenance could not read \(file.path)", category: "storage")
                return nil
            }
            for (identifier, dayKey) in dayKeys {
                var totals = codexDaily[identifier] ?? [:]
                Self.merge(Self.bucketCodexEvents(events, dayKey: dayKey), into: &totals)
                codexDaily[identifier] = totals
                // 分类明细出自同一批已解析的事件，不额外读盘
                var categories = codexCategories[identifier] ?? [:]
                Self.merge(Self.bucketCodexModelCategories(events, dayKey: dayKey),
                           into: &categories)
                codexCategories[identifier] = categories
            }
        }
        var geminiDaily: [String: DailyUsageTotals] = [:]
        var geminiCategories: [String: DayModelCategories] = [:]
        for file in geminiFiles {
            guard let modified = modification(file) else {
                Log.warning("usage maintenance could not stat \(file.path)", category: "storage")
                return nil
            }
            guard modified >= cutoff else { continue }
            guard let events = autoreleasepool(invoking: {
                (try? Data(contentsOf: file)).map {
                    Self.geminiUsageEvents(data: $0, isJSONL: file.pathExtension == "jsonl") ?? []
                }
            }) else {
                Log.warning("usage maintenance could not read \(file.path)", category: "storage")
                return nil
            }
            for (identifier, dayKey) in dayKeys {
                var totals = geminiDaily[identifier] ?? [:]
                Self.merge(Self.bucketCodexEvents(events, dayKey: dayKey), into: &totals)
                geminiDaily[identifier] = totals
                var categories = geminiCategories[identifier] ?? [:]
                Self.merge(Self.bucketCodexModelCategories(events, dayKey: dayKey),
                           into: &categories)
                geminiCategories[identifier] = categories
            }
        }
        var result: [String: UsageHistoryTotals] = [:]
        for (identifier, dayKey) in dayKeys {
            result[identifier] = UsageHistoryTotals(
                claude: accumulator.dailyTotals(dayKey: dayKey),
                codex: codexDaily[identifier] ?? [:],
                gemini: geminiDaily[identifier] ?? [:]
            )
            // accumulator 已经持有全部消息，再分一次桶同样不需要重新读文件
            scannedCategories[identifier] = [
                "claude": accumulator.dailyModelCategoryTotals(dayKey: dayKey),
                "codex": codexCategories[identifier] ?? [:],
                "gemini": geminiCategories[identifier] ?? [:],
            ]
        }
        return result
    }

    /// 读取不完整时整次失败，不能把暂时读不到的日志误当成“已删除历史”。
    private func computeDailyTotals(in timeZone: TimeZone) -> UsageHistoryTotals? {
        var ignored: [String: [String: DayModelCategories]] = [:]
        return computeDailyTotals(in: [timeZone], scannedCategories: &ignored)?[timeZone.identifier]
    }

    /// 解析行为变化时递增：触发一次精确重建，清洗旧解析器写入的错误归因。
    /// v2：subagent 文件里模型声明前的 token_count 归属文件首个声明的模型。
    /// v3：分类明细的历史回填。解析没变，但已经装过前一版的库里，集群表缺这份
    /// 数据——金额读的正是集群表，不重跑一次，本机当天没用过的 provider 会在所有
    /// 区间里都没有金额。
    /// v4：接入 Gemini / Antigravity transcript 历史回填。
    static let usageParserVersion = "4"

    /// 启动时后台回填近一年历史，让统计页首次打开就有周/月/年数据
    @discardableResult
    func backfillHistory(in timeZone: TimeZone? = nil, exact: Bool = false) -> Bool {
        guard let store else { return false }
        let capturedTimeZone = timeZone ?? Self.aggregationCalendar.timeZone
        var scannedCategories: [String: [String: DayModelCategories]] = [:]
        guard let totals = computeDailyTotals(
            in: [capturedTimeZone], scannedCategories: &scannedCategories
        )?[capturedTimeZone.identifier] else {
            Log.warning("usage backfill skipped because history scan was incomplete", category: "storage")
            return false
        }
        guard store.mergeBackfillTotals(
            expectedTimeZone: capturedTimeZone.identifier, totals: totals,
            exact: exact,
            recordingParserVersion: exact ? Self.usageParserVersion : nil
        ) else {
            Log.warning("usage backfill failed; stored history was left unchanged", category: "storage")
            return false
        }
        if exact {
            Log.info("usage history rebuilt for parser v\(Self.usageParserVersion)")
        }
        // token 总量回填了、分类没回填的话，周/月/年的金额会只覆盖最近几天
        if let categories = scannedCategories[capturedTimeZone.identifier] {
            store.backfillModelCategories(
                expectedTimeZone: capturedTimeZone.identifier, usage: categories
            )
        }
        Log.info("usage backfill: claude \(totals.claude.count) days, codex \(totals.codex.count) days, gemini \(totals.gemini.count) days")
        return true
    }

    /// 旧开发版本曾把标记写到 UserDefaults；SQLite 元数据现在是唯一真源。
    static let appliedBucketTimeZoneKey = "elink_usage_bucket_timezone_v1"

    func usageMaintenanceNeeded() -> Bool {
        guard let store else { return false }
        return Self.shouldRunUsageMaintenance(
            applied: store.usageBucketTimeZone(),
            current: Self.aggregationCalendar.timeZone.identifier,
            retryPending: lock.holding { historyMaintenanceRetryPending },
            parserOutdated: store.usageParserVersion() != Self.usageParserVersion
        )
    }

    static func shouldRunUsageMaintenance(applied: String?, current: String,
                                          retryPending: Bool,
                                          parserOutdated: Bool = false) -> Bool {
        // Foundation 会把 "UTC" 这类别名规范化成 "GMT"；比较必须在规范化后进行，
        // 否则同一时区的不同写法会造成永不收敛的迁移循环
        retryPending || parserOutdated
            || applied.flatMap(TimeZone.init(identifier:))?.identifier != current
    }

    func retryUsageMaintenanceIfNeeded() {
        guard usageMaintenanceNeeded() else { return }
        runUsageMaintenance()
    }

    /// 启动和时区变化后的统一入口（须在同一条串行队列上执行）：
    /// 日用量、本机快照和时区标记由 UsageStore 在同一个事务中迁移。
    func runUsageMaintenance() {
        guard let store else { return }
        let target = Self.aggregationCalendar.timeZone
        let current = target.identifier
        let applied = store.usageBucketTimeZone()
        // 与 shouldRunUsageMaintenance 相同的规范化比较，别名时区不触发迁移
        if applied.flatMap(TimeZone.init(identifier:))?.identifier == current {
            // 解析器升级后先做一次精确重建，清洗旧解析器的错误归因；
            // 时区迁移与版本升级同时发生时，迁移先行，下一轮维护再精确重建
            let exact = store.usageParserVersion() != Self.usageParserVersion
            let succeeded = backfillHistory(in: target, exact: exact)
            lock.holding { historyMaintenanceRetryPending = !succeeded }
            UserDefaults.standard.removeObject(forKey: Self.appliedBucketTimeZoneKey)
            return
        }

        let result: UsageBucketMigrationResult
        var migrationCategories: [String: [String: DayModelCategories]] = [:]
        if let applied {
            guard let previous = TimeZone(identifier: applied),
                  let totalsByTimeZone = computeDailyTotals(
                      in: [target, previous], scannedCategories: &migrationCategories
                  ),
                  let targetTotals = totalsByTimeZone[current],
                  let oldTotals = totalsByTimeZone[previous.identifier] else {
                Log.warning("usage bucket source timezone is invalid or unreadable: \(applied)",
                            category: "storage")
                return
            }
            result = store.applyBucketMigration(
                expectedSource: applied,
                target: current,
                oldExplained: oldTotals,
                targetTotals: targetTotals
            )
        } else {
            // 老数据库没有来源时区，准确日期不可恢复；UsageStore 会守恒总量，并将
            // 现存日志按目标时区重建、不可解释残差稳定留在原日期。
            guard let targetTotals = computeDailyTotals(
                in: [target], scannedCategories: &migrationCategories
            )?[current] else {
                Log.warning("usage maintenance skipped because history scan was incomplete",
                            category: "storage")
                return
            }
            result = store.applyBucketMigration(
                expectedSource: nil,
                target: current,
                oldExplained: nil,
                targetTotals: targetTotals
            )
        }

        switch result {
        case .applied:
            lock.holding { historyMaintenanceRetryPending = false }
            // 分类也得按新时区重堆一遍，否则跨零点的那批 token 仍挂在旧的日期上，
            // 金额与它上方的 token 数会对不上
            if let categories = migrationCategories[current] {
                store.backfillModelCategories(expectedTimeZone: current, usage: categories)
            }
            if store.usageBucketHasLegacyUnknownData(), applied == nil {
                Log.warning("legacy usage buckets normalized with unknown historical timezone",
                            category: "storage")
            } else {
                Log.info("usage history rebucketed \(applied ?? "legacy") -> \(current)")
            }
            UserDefaults.standard.removeObject(forKey: Self.appliedBucketTimeZoneKey)
        case .alreadyCurrent:
            lock.holding { historyMaintenanceRetryPending = false }
            UserDefaults.standard.removeObject(forKey: Self.appliedBucketTimeZoneKey)
        case .sourceChanged:
            lock.holding { historyMaintenanceRetryPending = true }
            Log.info("usage maintenance superseded by a newer timezone change", category: "storage")
        case .failed:
            lock.holding { historyMaintenanceRetryPending = true }
            Log.warning("usage bucket migration failed; previous timezone remains active",
                        category: "storage")
        }
    }

    static func dayKeyMaker(_ timeZone: TimeZone) -> (Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = timeZone
        return { formatter.string(from: $0) }
    }

    /// "yyyy-MM-dd HH"，与 dayKeyMaker 相同的固定时区捕获语义，供小时分桶
    static func hourKeyMaker(_ timeZone: TimeZone) -> (Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd HH"
        formatter.timeZone = timeZone
        return { formatter.string(from: $0) }
    }

    /// 从 hourKey 分桶结果中取出指定 day 的各小时桶（0..23）
    static func hourBuckets(from keyed: [String: [String: Int]],
                            day: String) -> [Int: [String: Int]] {
        var buckets: [Int: [String: Int]] = [:]
        let prefix = day + " "
        for (key, models) in keyed where key.hasPrefix(prefix) {
            guard let hour = Int(key.dropFirst(prefix.count)), (0..<24).contains(hour) else { continue }
            buckets[hour] = models
        }
        return buckets
    }

    /// Claude usage 字段 -> 统一分类键；四类互不重叠，加和即消息总量
    private static let claudeCategoryFields = [
        ("input_tokens", "input"),
        ("output_tokens", "output"),
        ("cache_creation_input_tokens", "cache_write"),
        ("cache_read_input_tokens", "cache_read"),
    ]

    /// Claude 会话行解析：消息按 id 去重（流式更新/会话续写会跨行、跨文件重复），按天聚合
    final class ClaudeUsageAccumulator {
        // 保存原始时间戳而非 day key，分桶推迟到 dailyTotals，支持按指定时区重分桶
        private var messages:
            [String: (date: Date, model: String, tokens: Int, categories: [String: Int])] = [:]

        /// 不含这个片段的行不会有用量，读日志时直接跳过。
        static let needles = ["\"usage\""]

        func add(lines: [String]) {
            for line in lines { add(line: Data(line.utf8)) }
        }

        func add(line: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let message = object["message"] as? [String: Any],
                  let usage = message["usage"] as? [String: Any],
                  let timestamp = StatusService.timestamp(object["timestamp"]) else { return }
            var categories: [String: Int] = [:]
            var tokens = 0
            for (field, category) in StatusService.claudeCategoryFields {
                let value = (usage[field] as? NSNumber)?.intValue ?? 0
                tokens += value
                if value > 0 { categories[category] = value }
            }
            guard tokens > 0 else { return }
            let identifier = (message["id"] as? String) ?? (object["uuid"] as? String) ?? String(decoding: line, as: UTF8.self)
            if tokens > (messages[identifier]?.tokens ?? -1) {
                messages[identifier] = (timestamp,
                                        StatusService.normalizedModel(message["model"]),
                                        tokens, categories)
            }
        }

        func dailyTotals(dayKey: (Date) -> String = StatusService.dayKey) -> [String: [String: Int]] {
            var totals: [String: [String: Int]] = [:]
            for value in messages.values {
                totals[dayKey(value.date), default: [:]][value.model, default: 0] += value.tokens
            }
            return totals
        }

        /// 按天聚合的 token 分类用量，键为 input/output/cache_write/cache_read
        func dailyCategoryTotals(
            dayKey: (Date) -> String = StatusService.dayKey
        ) -> [String: [String: Int]] {
            var totals: [String: [String: Int]] = [:]
            for value in messages.values {
                for (category, tokens) in value.categories {
                    totals[dayKey(value.date), default: [:]][category, default: 0] += tokens
                }
            }
            return totals
        }

        /// 按天聚合的 模型×分类 用量：[day: [model: [category: tokens]]]。
        /// 解析时两维都在手上，只是上面两个方法各自丢掉了一维；算钱要两维同时在。
        func dailyModelCategoryTotals(
            dayKey: (Date) -> String = StatusService.dayKey
        ) -> [String: [String: [String: Int]]] {
            var totals: [String: [String: [String: Int]]] = [:]
            for value in messages.values {
                for (category, tokens) in value.categories {
                    totals[dayKey(value.date), default: [:]][value.model, default: [:]][
                        category, default: 0] += tokens
                }
            }
            return totals
        }
    }

    typealias CodexUsageEvent = (date: Date, model: String, tokens: Int, categories: [String: Int])

    /// 单个 Codex 会话文件解析一次得到的全部结果：用量事件，以及文件里时间戳
    /// 最大的那条 rate_limits（同一时间戳取较后出现的）。
    struct CodexFileUsage {
        var events: [CodexUsageEvent]
        var rateLimits: [String: Any]?
        var rateLimitsTimestamp = ""
    }

    /// 只取用量解析会用到的行：声明模型的，和累计用量的。
    static func codexUsageLines(of file: URL) throws -> [String] {
        var lines: [String] = []
        try JSONLines.read(file, containing: ["\"token_count\"", "\"model\""]) { line, _ in
            lines.append(try JSONLines.text(line))
        }
        return lines
    }

    static func codexFileUsage(lines: [String]) -> CodexFileUsage {
        var usage = CodexFileUsage(events: codexUsageEvents(lines: lines))
        for line in lines where line.contains("\"token_count\"") {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = object["payload"] as? [String: Any],
                  payload["type"] as? String == "token_count",
                  let limits = payload["rate_limits"] as? [String: Any] else { continue }
            let timestamp = object["timestamp"] as? String ?? ""
            if timestamp >= usage.rateLimitsTimestamp {
                usage.rateLimitsTimestamp = timestamp
                usage.rateLimits = limits
            }
        }
        return usage
    }

    /// 单个 Codex 会话文件的行 -> (时间戳, 模型, token 增量, 分类增量) 事件序列。
    /// 增量计算与分桶时区无关，解析一次即可按多个时区分桶。
    /// subagent 会话会先写 token_count、之后才声明模型；模型声明前的事件
    /// 归属文件首个声明的模型，文件从头到尾没有模型时才落到 "unknown"。
    static func codexUsageEvents(
        lines: [String]
    ) -> [(date: Date, model: String, tokens: Int, categories: [String: Int])] {
        var events: [(date: Date, model: String?, tokens: Int, categories: [String: Int])] = []
        var model: String?
        var firstModel: String?
        var previousTotal: Int?
        var previousFields: [String: Int] = [:]
        for line in lines {
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let payload = object["payload"] as? [String: Any] else { continue }
            if let value = payload["model"] as? String, !value.isEmpty {
                model = value
                if firstModel == nil { firstModel = value }
            }
            guard payload["type"] as? String == "token_count",
                  let info = payload["info"] as? [String: Any],
                  let total = info["total_token_usage"] as? [String: Any],
                  let cumulative = (total["total_tokens"] as? NSNumber)?.intValue else { continue }

            let lastUsage = info["last_token_usage"] as? [String: Any]
            let last = lastUsage.flatMap { ($0["total_tokens"] as? NSNumber)?.intValue }
            let cumulativeFields = codexCategoryFieldValues(total)
            let delta: Int
            let deltaFields: [String: Int]
            if let previousTotal, cumulative == previousTotal {
                delta = 0
                deltaFields = [:]
            } else if let last {
                delta = last
                deltaFields = lastUsage.map(codexCategoryFieldValues) ?? [:]
            } else if let previousTotal {
                delta = max(0, cumulative - previousTotal)
                deltaFields = cumulativeFields.reduce(into: [:]) { result, entry in
                    result[entry.key] = max(0, entry.value - (previousFields[entry.key] ?? 0))
                }
            } else {
                delta = cumulative
                deltaFields = cumulativeFields
            }
            previousTotal = cumulative
            previousFields = cumulativeFields

            guard delta > 0, let date = timestamp(object["timestamp"]) else { continue }
            events.append((date, model, delta, codexDisjointCategories(deltaFields)))
        }
        return events.map { (date: $0.date, model: normalizedModel($0.model ?? firstModel),
                             tokens: $0.tokens, categories: $0.categories) }
    }

    /// Codex token_count 用量字典中与分类相关的原始字段值
    private static func codexCategoryFieldValues(_ usage: [String: Any]) -> [String: Int] {
        var values: [String: Int] = [:]
        for field in ["input_tokens", "cached_input_tokens",
                      "output_tokens", "reasoning_output_tokens"] {
            values[field] = (usage[field] as? NSNumber)?.intValue ?? 0
        }
        return values
    }

    /// Codex 的 cached ⊆ input、reasoning ⊆ output，扣除重叠后各分类互不相交
    static func codexDisjointCategories(_ fields: [String: Int]) -> [String: Int] {
        let cached = max(0, fields["cached_input_tokens"] ?? 0)
        let reasoning = max(0, fields["reasoning_output_tokens"] ?? 0)
        var categories: [String: Int] = [:]
        let input = max(0, (fields["input_tokens"] ?? 0) - cached)
        let output = max(0, (fields["output_tokens"] ?? 0) - reasoning)
        if input > 0 { categories["input"] = input }
        if output > 0 { categories["output"] = output }
        if cached > 0 { categories["cache_read"] = cached }
        if reasoning > 0 { categories["reasoning"] = reasoning }
        return categories
    }

    static func bucketCodexEvents(
        _ events: [(date: Date, model: String, tokens: Int, categories: [String: Int])],
        dayKey: (Date) -> String
    ) -> [String: [String: Int]] {
        var totals: [String: [String: Int]] = [:]
        for event in events {
            totals[dayKey(event.date), default: [:]][event.model, default: 0] += event.tokens
        }
        return totals
    }

    static func bucketCodexCategories(
        _ events: [(date: Date, model: String, tokens: Int, categories: [String: Int])],
        dayKey: (Date) -> String
    ) -> [String: [String: Int]] {
        var totals: [String: [String: Int]] = [:]
        for event in events {
            for (category, tokens) in event.categories {
                totals[dayKey(event.date), default: [:]][category, default: 0] += tokens
            }
        }
        return totals
    }

    /// Codex 侧的 模型×分类 交叉分桶，与 Claude 的 `dailyModelCategoryTotals` 同形
    static func bucketCodexModelCategories(
        _ events: [(date: Date, model: String, tokens: Int, categories: [String: Int])],
        dayKey: (Date) -> String
    ) -> [String: [String: [String: Int]]] {
        var totals: [String: [String: [String: Int]]] = [:]
        for event in events {
            for (category, tokens) in event.categories {
                totals[dayKey(event.date), default: [:]][event.model, default: [:]][
                    category, default: 0] += tokens
            }
        }
        return totals
    }

    /// 单个 Codex 会话文件的行 -> 按天/模型的 token 增量
    static func codexDailyUsage(lines: [String],
                                dayKey: (Date) -> String = StatusService.dayKey) -> [String: [String: Int]] {
        bucketCodexEvents(codexUsageEvents(lines: lines), dayKey: dayKey)
    }

    static func merge(_ addition: [String: [String: Int]], into totals: inout [String: [String: Int]]) {
        for (day, models) in addition {
            for (model, tokens) in models {
                totals[day, default: [:]][model, default: 0] += tokens
            }
        }
    }

    /// 模型×分类 的三层合并，Codex 逐文件解析后汇总用
    static func merge(_ addition: [String: [String: [String: Int]]],
                      into totals: inout [String: [String: [String: Int]]]) {
        for (day, models) in addition {
            for (model, categories) in models {
                for (category, tokens) in categories {
                    totals[day, default: [:]][model, default: [:]][category, default: 0] += tokens
                }
            }
        }
    }

    static func dayKey(_ date: Date) -> String {
        dayFormatterLock.holding { dayFormatter.string(from: date) }
    }

    static func startOfAggregationDay(_ date: Date) -> Date {
        aggregationCalendar.startOfDay(for: date)
    }

    /// 集群聚合时区下的 Calendar，日期加减、数据键和显示标签必须共用它
    static var aggregationCalendar: Calendar {
        dayFormatterLock.holding { aggregationCalendarStorage }
    }

    static func setAggregationTimeZone(_ identifier: String?) {
        let timeZone = identifier.flatMap(TimeZone.init(identifier:)) ?? .current
        dayFormatterLock.holding {
            dayFormatter.timeZone = timeZone
            aggregationCalendarStorage.timeZone = timeZone
        }
    }

    private static let dayFormatterLock = NSLock()

    private static let dayFormatter: DateFormatter = {
        let value = DateFormatter()
        value.calendar = Calendar(identifier: .gregorian)
        value.dateFormat = "yyyy-MM-dd"
        value.timeZone = .current
        return value
    }()

    private static var aggregationCalendarStorage: Calendar = {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = .current
        return value
    }()

    private static func sorted(_ totals: [String: Int]) -> [ModelUsage] {
        totals.map { ModelUsage(model: $0.key, tokens: $0.value) }
            .sorted { $0.tokens == $1.tokens ? $0.model < $1.model : $0.tokens > $1.tokens }
    }

    private static func normalizedModel(_ value: Any?) -> String {
        guard let model = value as? String else { return "unknown" }
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "unknown" : trimmed
    }

    static func timestamp(_ value: Any?) -> Date? {
        guard let value = value as? String else { return nil }
        return utcTimestamp(value) ?? fractionalTimestamp.date(from: value) ?? basicTimestamp.date(from: value)
    }

    /// 日志里几乎全是 `2026-12-24T03:19:25.123Z`。系统解析器占历史回填的四成时间，
    /// 这种固定格式直接换算；其他写法返回 nil，交给系统解析器。
    static func utcTimestamp(_ value: String) -> Date? {
        let bytes = Array(value.utf8)
        guard bytes.count == 24, bytes[4] == 0x2D, bytes[7] == 0x2D, bytes[10] == 0x54, bytes[13] == 0x3A,
              bytes[16] == 0x3A, bytes[19] == 0x2E, bytes[23] == 0x5A else { return nil }
        func number(_ range: Range<Int>) -> Int? {
            var result = 0
            for byte in bytes[range] {
                guard (0x30...0x39).contains(byte) else { return nil }
                result = result * 10 + Int(byte - 0x30)
            }
            return result
        }
        guard let year = number(0..<4), let month = number(5..<7), let day = number(8..<10),
              let hour = number(11..<13), let minute = number(14..<16), let second = number(17..<19),
              let millisecond = number(20..<23),
              year >= 1970, (1...12).contains(month), (1...28).contains(day) || validDay(day, month, year),
              hour < 24, minute < 60, second < 60 else { return nil }
        // 公历日期换算成 1970 年以来的天数，一年从三月算起，闰日落在年末
        let y = month > 2 ? year : year - 1
        let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
        let days = y * 365 + y / 4 - y / 100 + y / 400 + dayOfYear - 719_468
        let seconds = days * 86_400 + hour * 3600 + minute * 60 + second
        return Date(timeIntervalSince1970: Double(seconds) + Double(millisecond) / 1000)
    }

    private static func validDay(_ day: Int, _ month: Int, _ year: Int) -> Bool {
        let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return (1...[31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]).contains(day)
    }

    private static let fractionalTimestamp: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let basicTimestamp = ISO8601DateFormatter()

    static func jsonlFiles(at root: URL) -> [URL]? {
        let values: URLResourceValues
        do {
            values = try root.resourceValues(forKeys: [.isDirectoryKey])
        } catch {
            let value = error as NSError
            if value.domain == NSCocoaErrorDomain,
               [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(value.code) {
                return []
            }
            Log.warning("usage history root is inaccessible: \(error.localizedDescription)",
                        category: "storage")
            return nil
        }
        guard values.isDirectory == true else { return nil }
        var traversalError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles],
            errorHandler: { _, error in
                traversalError = error
                return false
            }
        ) else { return nil }
        let files = enumerator.compactMap { $0 as? URL }
            .filter { $0.pathExtension == "jsonl" }
        if let traversalError {
            Log.warning("usage history enumeration failed: \(traversalError.localizedDescription)",
                        category: "storage")
            return nil
        }
        return files
    }

    private func latestModification(_ files: [URL]) -> Date? { files.compactMap(modification).max() }
    private func modification(_ file: URL) -> Date? {
        try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }
    private func state(_ date: Date?) -> String {
        guard let age = date.map({ Date().timeIntervalSince($0) }) else { return "offline" }
        if age < 20 { return "working" }
        if age < 1800 { return "idle" }
        return "offline"
    }
    private func isPermission(_ message: String?) -> Bool {
        guard let text = message?.lowercased() else { return false }
        return text.contains("permission") || text.contains("approve") || text.contains("approval")
    }
}
