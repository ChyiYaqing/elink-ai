import Foundation

enum AgentSessionsCard {
    /// 展开区跟随新条目的触发键。不能用条数：窗口满 40 条后新条目替换最旧的一条，
    /// 条数不再变化。id 只含正文前 24 字，连续的同名工具调用可能整窗 id 不变，
    /// 因此带上完整正文：键不变时窗口内容也完全相同，无需滚动。
    static func scrollFollowKey(_ transcript: [TranscriptEntry]) -> [String] {
        transcript.map { "\($0.id)\n\($0.text)" }
    }

    /// 只有真的有正文可读时才把摘要行变成可展开的按钮。
    static func hasTranscript(_ session: AgentSession) -> Bool {
        !session.transcript.isEmpty
    }

    static func tagText(_ session: AgentSession, now: Date = Date()) -> String {
        let name = session.model.isEmpty ? session.title : session.model
        let rate = session.tokensPerSecond.map { String(format: " · %.0f tok/s", $0) } ?? ""
        // 与列表排序键同源：子任务刚有活动的父会话显示子任务的时间
        return "\(name)\(rate) · \(relativeTime(session.effectiveActivity, now: now))"
    }

    /// 会话行下方紧凑的实时监控摘要：上下文占用 · 缓存命中 · 等价成本。
    /// 超过 128 KiB 的长日志仅扫描尾部样本，此时明确标出「近期」，与详情页全量成本区分。
    static func metricsSummaryText(_ metrics: SessionMetrics) -> String? {
        var parts: [String] = []
        if let ctx = metrics.contextTokens {
            if let ratio = metrics.contextRatio {
                parts.append("ctx \(UsageFormat.tokens(ctx)) (\(Int((ratio * 100).rounded()))%)")
            } else {
                parts.append("ctx \(UsageFormat.tokens(ctx))")
            }
        }
        var windowParts: [String] = []
        if let hit = metrics.cacheHitRate {
            windowParts.append("cache \(Int((hit * 100).rounded()))%")
        }
        if let cost = metrics.sessionCost, cost > 0 {
            let formatted = UsageFormat.money(cost)
            windowParts.append(metrics.hasUnpricedModels ? "\(formatted)+" : formatted)
        }
        if !windowParts.isEmpty {
            let joined = windowParts.joined(separator: " · ")
            parts.append(metrics.isPartialWindow ? "\(tr("近期", "recent")) \(joined)" : joined)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    static func subtitle(sessions: [AgentSession], now: Date = Date()) -> String {
        let count = tr("\(sessions.count) 个会话",
                       sessions.count == 1 ? "1 session" : "\(sessions.count) sessions")
        guard let latest = sessions.map(\.effectiveActivity).max() else {
            return count
        }
        let ago = relativeTime(latest, now: now)
        return count + tr(" · 最近 \(ago)", " · last active \(ago)")
    }

    static func relativeTime(_ date: Date, now: Date = Date()) -> String {
        let seconds = Int(now.timeIntervalSince(date))
        if seconds < 60 { return tr("刚刚", "now") }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86_400)d"
    }
}
