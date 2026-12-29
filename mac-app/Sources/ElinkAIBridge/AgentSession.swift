import Foundation

enum AgentKind: String, Codable { case claude = "Claude Code", codex = "Codex", gemini = "Gemini CLI", grok = "Grok" }

func sanitizedClaudeProjectPath(_ path: String) -> String {
    path.replacingOccurrences(of: "[^a-zA-Z0-9]", with: "-", options: .regularExpression)
}

/// 展开会话时滚动区里的一行。transcript 里没有 token 级流式数据 —— 两家都是
/// 整条消息写完才追加一行 —— 所以「实时」的颗粒度就是这里的一条。
struct TranscriptEntry: Identifiable, Codable, Equatable {
    enum Role: String, Codable { case user, assistant, tool }
    let id: String
    let role: Role
    /// 工具行的工具名；对话行为空
    let title: String
    let text: String
    /// 工具行展开后的完整参数和输出。只在本机使用，云同步另建条目，不带它
    var detail: String? = nil
}

/// 单会话轻量实时监控摘要（随每 3 秒轮询缓存计算，不常驻全量步骤数组）。
struct SessionMetrics: Equatable, Codable {
    /// 最新一次模型调用的上下文长度（含输入 + 缓存读取 + 缓存写入）；无法可靠获取时为 nil
    var contextTokens: Int?
    /// 模型上下文窗口上限；未知模型时为 nil（UI 仅展示绝对 token 数）
    var contextWindow: Int?
    /// 缓存命中率（0...1），分母 = 非缓存输入 + 缓存读取 + 缓存写入
    var cacheHitRate: Double?
    /// 按官方 API 单价折算的等价成本（美元）；无定价模型或无用量时为 nil
    var sessionCost: Double?
    /// 统计窗口内的累计总 token
    var totalTokens: Int = 0
    /// 是否来自长日志的尾部采样窗口（>128 KiB 时列表只扫尾部，需与详情全量口径区分）
    var isPartialWindow: Bool = false
    /// 是否存在未定价模型（列表展示成本时需标明仅为部分估算）
    var hasUnpricedModels: Bool = false

    var contextRatio: Double? {
        guard let ctx = contextTokens, let limit = contextWindow, limit > 0, ctx <= limit else {
            return nil
        }
        return Double(ctx) / Double(limit)
    }
}

enum StepAnomaly: String, Hashable {
    case lowCache
    case slowResponse
    case compaction

    var label: String {
        switch self {
        case .lowCache: return tr("低缓存", "Low Cache")
        case .slowResponse: return tr("慢响应", "Slow")
        case .compaction: return tr("压缩", "Compaction")
        }
    }
}

/// 按需加载的单次模型调用步骤明细（仅在打开 SessionDetailView 时解析单文件最近 80 步）。
struct SessionStep: Identifiable, Equatable {
    let id: String
    let index: Int
    let timestamp: Date?
    let model: String
    let inputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    let outputTokens: Int
    let reasoningTokens: Int
    /// 该步上下文长度；Codex 缺少单步 last_token_usage 时为 nil
    let contextTokens: Int?
    let durationSeconds: TimeInterval?
    let cost: Double?
    /// 仅提供 total_tokens、缺少分类字段的 Codex 日志保留总量，不丢弃整步
    var uncategorizedTotalTokens: Int = 0
    var anomalies: [StepAnomaly] = []

    var totalPromptTokens: Int { inputTokens + cacheReadTokens + cacheWriteTokens }
    var totalGeneratedTokens: Int { outputTokens + reasoningTokens }
    var totalTokens: Int {
        let categorized = totalPromptTokens + totalGeneratedTokens
        return categorized > 0 ? categorized : uncategorizedTotalTokens
    }

    var cacheHitRate: Double? {
        guard totalPromptTokens > 0 else { return nil }
        return Double(cacheReadTokens) / Double(totalPromptTokens)
    }

    var tokensPerSecond: Double? {
        guard let duration = durationSeconds, duration > 0, totalGeneratedTokens > 0 else { return nil }
        return Double(totalGeneratedTokens) / duration
    }
}

/// 打开 SessionDetailView 时按需加载的单会话完整监控快照。
struct SessionInspection: Equatable {
    var metrics: SessionMetrics
    /// 最近若干步明细，按时间倒序（最新步骤在顶部）
    var steps: [SessionStep]
    var unpricedModels: [String] = []
    var totalStepCount: Int = 0
}

enum SessionTurn: String {
    case working, needsYou, idle
}

/// 会话页的分组，按显示顺序排列。子代理随父会话归组。
enum SessionGroup: CaseIterable {
    case needsYou, working, open, recent

    var title: String {
        switch self {
        case .needsYou: return tr("等你", "Needs you")
        case .working: return tr("运行中", "Working")
        case .open: return tr("空闲", "Idle")
        case .recent: return tr("最近", "Recent")
        }
    }
}

struct AgentSession: Identifiable {
    let id: String
    let kind: AgentKind
    let title: String
    let snippet: String
    let model: String
    let lastModified: Date
    var prompt: String = ""
    // 展开会话时滚动显示的最近若干条正文与工具活动，按时间正序
    var transcript: [TranscriptEntry] = []
    var threadID: String = ""
    var parentID: String?
    var nickname: String?
    var children: [AgentSession] = []
    var isLive: Bool = false  // 进程存活（来自 discovery，绝非 mtime）
    // 最后一条 user/assistant 条目 —— away_summary 等系统写入会更新 mtime，
    // 但不能算作活动
    var lastActivity: Date?
    // 最近几次模型响应的输出速率；transcript 里拿不到可靠 usage 时为 nil
    var tokensPerSecond: Double?
    // 实时监控轻量摘要（上下文占用、缓存命中率、会话等价成本）
    var metrics: SessionMetrics = SessionMetrics()
    var projectDirectory: String?
    var isAntigravity = false
    var remoteDevice: String?
    var pid: pid_t?
    var isRemote: Bool { remoteDevice != nil }
    var deviceLabel: String { remoteDevice ?? tr("本机", "This Mac") }
    var agentName: String { isAntigravity ? "Antigravity" : kind.rawValue }

    static func localDirectory(_ value: String?) -> String? {
        guard let value, value.hasPrefix("/"), !value.hasPrefix("//"),
              value.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return value
    }

    /// 只有能确定归属的会话才有进程号。没匹配到进程的成员沿用组内唯一的进程；
    /// 有多个进程，或有成员同时开在两个终端里时不猜。
    mutating func resolveProcess(from snapshots: [ProcessDiscovery.Snapshot]) {
        guard anyLive else { return }
        let matches = ([self] + children).map { member in
            let name = URL(fileURLWithPath: member.id).deletingPathExtension().lastPathComponent
            return snapshots.first {
                $0.kind == member.kind
                    && (($0.claudeRecord?.sessionID ?? $0.grokSessionID).map { $0 == name } ?? ($0.transcriptPath == member.id))
            }
        }
        let owners = Set(matches.compactMap { $0 }.map(\.pid))
        let shared = owners.count == 1 ? owners.first ?? nil : nil
        pid = matches[0]?.pid ?? shared
        for index in children.indices { children[index].pid = matches[index + 1]?.pid ?? shared }
    }

    mutating func resolveDirectory(from snapshots: [ProcessDiscovery.Snapshot]) {
        guard projectDirectory == nil else { return }
        let matches = snapshots.filter { $0.kind == kind && $0.transcriptPath == id }
        let paths = Set(matches.compactMap { Self.localDirectory($0.cwd) })
        if paths.count == 1 { projectDirectory = paths.first }
    }

    /// CLI 自己记录的本轮状态，nil 表示没有记录。
    var turn: SessionTurn?
    /// 有记录就以记录为准：长命令执行期间不写 transcript，按写入时间会误判为空闲。
    /// 没有记录时才退回“30 秒内有对话”的推测。
    var isBusy: Bool {
        isLive && (turn.map { $0 == .working } ?? (Date().timeIntervalSince(lastActivity ?? lastModified) < 30))
    }
    /// 停在批准或提问上，不处理就不会继续
    var needsYou: Bool { isLive && turn == .needsYou }
    var anyNeedsYou: Bool { needsYou || children.contains { $0.needsYou } }
    var anyLive: Bool { isLive || children.contains { $0.isLive } }
    var anyBusy: Bool { isBusy || children.contains { $0.isBusy } }
    var effectiveLastModified: Date { children.reduce(lastModified) { max($0, $1.lastModified) } }
    /// 列表排序键：与行尾显示的时间同源（最近一次对话活动），子任务更新时父会话随之上浮
    var effectiveActivity: Date {
        children.reduce(lastActivity ?? lastModified) { max($0, $1.lastActivity ?? $1.lastModified) }
    }

    var group: SessionGroup {
        anyNeedsYou ? .needsYou : anyBusy ? .working : anyLive ? .open : .recent
    }

    /// 列表顺序：等你处理的在前，其余按最近活动
    static func listOrder(_ a: AgentSession, _ b: AgentSession) -> Bool {
        a.anyNeedsYou == b.anyNeedsYou ? a.effectiveActivity > b.effectiveActivity : a.anyNeedsYou
    }
}

// MARK: - 进程发现
