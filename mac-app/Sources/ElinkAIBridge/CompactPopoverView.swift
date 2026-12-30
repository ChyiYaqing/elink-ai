import AppKit
import SwiftUI

struct CompactPopoverView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var operations: AsyncOperationStore
    @ObservedObject private var cloud: CloudAccount
    @ObservedObject var mesh: MeshMonitor
    @ObservedObject var kiwi: KiwiVMMonitor
    @Environment(\.colorScheme) private var scheme
    @AppStorage(AppTheme.Appearance.defaultsKey) private var appearance = AppTheme.Appearance.auto
    var onPopOut: ((WorkspaceDestination?) -> Void)?

    init(model: PanelModel, operations: AsyncOperationStore, cluster: ClusterManager, mesh: MeshMonitor, kiwi: KiwiVMMonitor,
         onPopOut: ((WorkspaceDestination?) -> Void)? = nil) {
        self.model = model
        self.operations = operations
        self.cloud = cluster.cloud
        self.mesh = mesh
        self.kiwi = kiwi
        self.onPopOut = onPopOut
    }

    static func compactSessions(from roots: [AgentSession], limit: Int = 3) -> [AgentSession] {
        guard limit > 0 else { return [] }
        let live = roots.flatMap { [$0] + $0.children }.filter(\.isLive)
        let candidates = live.isEmpty ? roots : live
        return Array(candidates.sorted {
            if $0.needsYou != $1.needsYou { return $0.needsYou }
            let lhs = $0.effectiveActivity, rhs = $1.effectiveActivity
            return lhs == rhs ? $0.lastModified > $1.lastModified : lhs > rhs
        }.prefix(limit))
    }

    private func open(_ section: WorkspaceSection, provider: String? = nil, sessionID: String? = nil,
                      showAllSessions: Bool = false) {
        let destination = WorkspaceDestination(section: section, provider: provider, sessionID: sessionID,
                                               showAllSessions: showAllSessions)
        (onPopOut ?? model.onPopOut)?(destination)
    }

    var body: some View {
        let theme = PanelTheme(appearance.scheme ?? scheme, model.theme)
        VStack(spacing: 0) {
            header(theme)
            if cloud.needsLogin {
                HStack {
                    Text(tr("登录已过期", "Sign-in expired")).foregroundStyle(theme.statusWarning)
                    Spacer()
                    PillButton(title: tr("重新登录", "Sign In"), icon: "person", theme: theme) {
                        model.onOpenSettings?(.accounts)
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 8)
            }
            if case .failed = operations.phase(for: .usageRefresh) {
                AsyncStatusBanner(operations: operations, scope: .usageRefresh, theme: theme, compact: true)
                    .padding(.horizontal, 16)
            }
            PanelDivider(theme: theme)
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 0) {
                    providers(theme)
                    if model.agentSessionsEnabled {
                        let sessions = Self.compactSessions(from: model.agentSessions)
                        if !sessions.isEmpty {
                            PanelDivider(theme: theme)
                            sessionStrip(sessions, theme)
                        }
                    }
                    PanelDivider(theme: theme)
                    healthStrip(theme)
                    if model.deviceConnectionEnabled { deviceStrip(theme) }
                }
            }
            PanelDivider(theme: theme)
            footer(theme)
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(theme.textPrimary)
        .frame(width: 372)
        .frame(maxHeight: model.panelMaxHeight)
        .background(theme.backgroundGradient)
        .environment(\.colorScheme, appearance.scheme ?? scheme)
    }

    static func weeklyPaceFraction(resetMinutes: Int?) -> Double? {
        let weeklyMinutes = 10_080
        guard let minutes = resetMinutes, minutes > 0, minutes < weeklyMinutes else { return nil }
        return 1.0 - Double(minutes) / Double(weeklyMinutes)
    }

    static func isWeeklyScopedLimit(_ limit: ScopedLimit, providerKey: String) -> Bool {
        let id = limit.id.lowercased()
        let title = limit.title.lowercased()
        if providerKey == "claude" {
            return !id.contains("5h")
                && !title.contains("5h")
                && !title.contains("5 小时")
                && !title.contains("5小时")
        }
        return id.hasPrefix("seven_day")
            || id.contains("weekly")
            || id.hasSuffix(":w")
            || title.hasSuffix(" weekly")
            || title.hasSuffix(" 周")
            || title.hasSuffix(" 7d")
            || title.hasSuffix(" 7 天")
            || title.hasSuffix(" 7天")
    }

    static func formattedPercent(_ percent: Double) -> String {
        let clamped = min(100, max(0, percent))
        if clamped <= 0 { return "0%" }
        if clamped >= 100 { return "100%" }
        if clamped < 1 { return "<1%" }
        if clamped >= 99.5 { return ">99%" }
        return "\(Int(clamped.rounded()))%"
    }

    static func metricTooltip(percent: Double, resetMinutes: Int?, paceFraction: Double? = nil) -> String {
        let pct = formattedPercent(percent)
        let usage = tr("已用 \(pct)", "\(pct) used") + " · " + UsagePresentation.quotaResetText(resetMinutes)
        guard let paceFraction else { return usage }
        return usage + "\n" + weeklyPaceText(percent: percent, paceFraction: paceFraction)
    }

    /// Explains the tick on 7-day bars. Within 5 points of the elapsed time counts as on pace.
    private static func weeklyPaceText(percent: Double, paceFraction: Double) -> String {
        let elapsed = paceFraction * 100
        let verdict: String
        if percent > elapsed + 5 {
            verdict = tr("用量偏快", "usage is ahead of pace")
        } else if percent < elapsed - 5 {
            verdict = tr("用量偏慢", "usage is behind pace")
        } else {
            verdict = tr("用量与时间同步", "usage is on pace")
        }
        let pct = formattedPercent(elapsed)
        return tr("竖线：7 天已过 \(pct)，\(verdict)", "Tick: \(pct) of the 7 days elapsed, \(verdict)")
    }

    static func metricAccessibilityLabel(label: String, percent: Double, resetMinutes: Int?,
                                         paceFraction: Double? = nil) -> String {
        "\(label), \(metricTooltip(percent: percent, resetMinutes: resetMinutes, paceFraction: paceFraction))"
    }

    static func extraUsageAccessibilityLabel(_ extra: ExtraUsage) -> String {
        let pair = UsageFormat.amountPair(extra.used, extra.limit, unit: extra.unit)
        let pct = formattedPercent(extra.percent)
        return "\(tr("额外用量", "Extra")), \(tr("已用 \(pct)", "\(pct) used")) · \(pair)"
    }

    static func headerSubtitle(totalTokens: Int, updatedText: String) -> String {
        if totalTokens > 0 {
            return tr("今日 \(UsageFormat.tokens(totalTokens)) tokens",
                      "\(UsageFormat.tokens(totalTokens)) tokens today")
        }
        return updatedText
    }

    static func totalTokensToday(entries: [(AgentStatus, CostSummary?)]) -> Int {
        entries.reduce(0) { sum, entry in
            sum + max(0, entry.0.tokensToday, entry.1?.todayTokens ?? 0)
        }
    }

    private var totalTokensToday: Int {
        Self.totalTokensToday(entries: [
            (model.claude, model.claudeCost),
            (model.codex, model.codexCost),
            (model.gemini, model.geminiCost),
            (model.grok, model.grokCost),
        ])
    }

    private func header(_ theme: PanelTheme) -> some View {
        let subtitle = Self.headerSubtitle(totalTokens: totalTokensToday, updatedText: model.updatedText)
        return HStack(spacing: 12) {
            if let logo = AppLogo.image {
                Image(nsImage: logo).resizable().frame(width: 26, height: 26)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("Elink AI").font(.system(size: 15, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                    .lineLimit(1)
                    .help(model.updatedText)
            }
            Spacer(minLength: 0)
            headerRefreshButton(theme)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func headerRefreshButton(_ theme: PanelTheme) -> some View {
        Button { model.onRefreshAll?() } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .frame(width: 28, height: 28)
                .background(theme.controlHoverFill, in: RoundedRectangle(cornerRadius: 7))
                .overlay(
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(theme.glassBorder, lineWidth: 1)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceButtonStyle())
        .disabled(model.refreshingUsage)
        .accessibilityLabel(tr("刷新", "Refresh"))
        .help(tr("刷新", "Refresh"))
    }

    static func primaryWindowLabel(providerName: String, account: QuotaAccount? = nil,
                                   status: AgentStatus? = nil) -> String {
        guard providerName == "Gemini" else { return "5h" }
        if let isFiveHour = account?.usage.primaryIsFiveHour ?? (account == nil ? status?.quota.primaryIsFiveHour : nil) {
            return isFiveHour ? "5h" : tr("主额度", "Primary")
        }
        if account?.geminiProduct == "Antigravity" { return "5h" }
        if account != nil { return tr("主额度", "Primary") }
        if let reset = status?.primary.resetMinutes, reset > 300 {
            return tr("主额度", "Primary")
        }
        return "5h"
    }

    private struct AccountBlock: Identifiable {
        let id: String
        let providerKey: String
        let providerName: String
        let pet: [String]
        let accent: Color
        let heading: String?
        let plan: String?
        let unidentified: Bool
        let loginNote: String?
        let status: AgentStatus
        let providerStatus: AgentStatus
        let isFirstForProvider: Bool
        let primaryLabel: String
    }

    private func accountBlocks(_ theme: PanelTheme) -> [AccountBlock] {
        var specs: [(name: String, pet: [String], accent: Color, status: AgentStatus, localEmail: String?)] = [
            ("Claude", model.mascots.art(for: MascotProvider.claude), PanelTheme.claudeColor(dark: theme.dark),
             model.claude, model.localAccounts.claude),
            ("Codex", model.mascots.art(for: MascotProvider.codex), PanelTheme.codexColor(dark: theme.dark), model.codex, nil),
        ]
        if model.showGeminiCard {
            specs.append(("Gemini", model.mascots.art(for: MascotProvider.gemini), PanelTheme.geminiColor(dark: theme.dark),
                          model.gemini, model.localAccounts.antigravity))
        }
        if model.showGrokCard {
            specs.append(("Grok", PixelPet.grok, PanelTheme.grokColor(dark: theme.dark), model.grok, nil))
        }
        var blocks: [AccountBlock] = []
        for spec in specs {
            let providerKey = spec.name.lowercased()
            if let accounts = spec.status.accounts, !accounts.isEmpty {
                for (index, account) in accounts.enumerated() {
                    blocks.append(AccountBlock(
                        id: "\(providerKey):\(account.id)",
                        providerKey: providerKey,
                        providerName: spec.name,
                        pet: spec.pet,
                        accent: spec.accent,
                        heading: Self.accountLabel(account, among: accounts),
                        plan: account.plan ?? account.usage.plan,
                        unidentified: account.unidentified == true,
                        loginNote: nil,
                        status: account.status,
                        providerStatus: spec.status,
                        isFirstForProvider: index == 0,
                        primaryLabel: Self.primaryWindowLabel(providerName: spec.name, account: account, status: account.status)
                    ))
                }
            } else {
                let identity = Self.quotaIdentity(spec.status, localEmail: spec.localEmail)
                blocks.append(AccountBlock(
                    id: "\(providerKey):default",
                    providerKey: providerKey,
                    providerName: spec.name,
                    pet: spec.pet,
                    accent: spec.accent,
                    heading: identity.heading,
                    plan: spec.status.quota.plan,
                    unidentified: false,
                    loginNote: identity.loginNote,
                    status: spec.status,
                    providerStatus: spec.status,
                    isFirstForProvider: true,
                    primaryLabel: Self.primaryWindowLabel(providerName: spec.name, status: spec.status)
                ))
            }
        }
        return blocks
    }

    func providers(_ theme: PanelTheme) -> some View {
        let blocks = accountBlocks(theme)
        return VStack(spacing: 0) {
            ForEach(Array(blocks.enumerated()), id: \.element.id) { index, block in
                if index > 0 { PanelDivider(theme: theme) }
                accountBlockRow(block, theme)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .lineLimit(1)
    }

    static func accountLabel(_ account: QuotaAccount, among accounts: [QuotaAccount]) -> String {
        let owner = UsagePresentation.QuotaOwner(account, among: accounts)
        return [owner.identityCaption, owner.heading, owner.headingSuffix].compactMap { $0 }.joined(separator: " · ")
    }

    static func quotaIdentity(_ status: AgentStatus, localEmail: String?) -> (heading: String?, loginNote: String?) {
        if let accounts = status.accounts, let account = accounts.first {
            return (accountLabel(account, among: accounts), nil)
        }
        let heading = status.quota.hasWindows ? tr("额度归属未确认", "Quota owner unknown") : nil
        return (heading, localEmail.map { tr("本机登录：\($0)", "Local login: \($0)") })
    }

    private func accountBlockRow(_ block: AccountBlock, _ theme: PanelTheme) -> some View {
        let hasMetrics = block.status.quota.hasWindows
        return Button {
            // 用量统计页没有 Grok 的数据，改去总览
            if block.providerKey == "grok" { open(.overview) } else { open(.usage, provider: block.providerKey) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    PixelPetView(art: block.pet, color: block.accent)
                        .frame(width: 18, height: 13)
                        .fixedSize()
                    Text(block.providerName)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .fixedSize()
                    if let heading = block.heading {
                        Text(verbatim: heading)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(theme.textTertiary)
                            .lineLimit(1)
                            .truncationMode(block.unidentified ? .tail : .middle)
                            .help(heading)
                    }
                    if let plan = block.plan {
                        Text(verbatim: plan)
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(block.accent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1.5)
                            .background(block.accent.opacity(theme.dark ? 0.16 : 0.12), in: Capsule())
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    if block.isFirstForProvider,
                       block.providerStatus.needsInput || block.providerStatus.state == "working" {
                        LiveProviderStatus(status: block.providerStatus, theme: theme).fixedSize()
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textTertiary)
                        .fixedSize()
                }
                if hasMetrics {
                    VStack(alignment: .leading, spacing: 8) {
                        quotaMetrics(block.status, block.primaryLabel, theme, providerKey: block.providerKey)
                        if let extra = block.status.extraUsage {
                            extraUsageMetric(extra, theme, wide: !block.status.scopedLimits.isEmpty)
                        }
                        if let balance = block.status.creditBalance {
                            Text(tr("积分余额", "Credits") + " · " + UsageFormat.credits(balance))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(theme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.top, 2)
                }
                if block.isFirstForProvider,
                   let session = Self.latestRatedSession(providerKey: block.providerKey, in: model.agentSessions) {
                    outputRate(session, theme)
                }
                providerSummary(block.status, theme)
                if let note = block.loginNote {
                    Text(verbatim: note)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(1)
                        .help(note)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .rowHighlight(theme, radius: 0)
        }
        .buttonStyle(.plain)
    }

    /// 这家最近一个算得出输出速率的本机会话，包括子任务。日志里没有登录账号，
    /// 所以只按提供商算，和运行状态一样显示在第一个账号上。
    static func latestRatedSession(providerKey: String, in roots: [AgentSession]) -> AgentSession? {
        func activity(_ session: AgentSession) -> Date { session.lastActivity ?? session.lastModified }
        return roots.flatMap { [$0] + $0.children }
            .filter { !$0.isRemote && $0.tokensPerSecond != nil && providerKey == "\($0.kind)" }
            .max { activity($0) < activity($1) }
    }

    @ViewBuilder
    private func outputRate(_ session: AgentSession, _ theme: PanelTheme) -> some View {
        if let rate = session.tokensPerSecond {
            let age = AgentSessionsCard.relativeTime(session.lastActivity ?? session.lastModified)
            let value = String(format: "%.0f tok/s", rate)
            let detail = [session.model, age].filter { !$0.isEmpty }.joined(separator: " · ")
            HStack(spacing: 12) {
                Text("TPS")
                    .foregroundStyle(theme.textSecondary)
                    .frame(width: 52, alignment: .leading)
                Text(verbatim: detail)
                    .foregroundStyle(theme.textTertiary)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(value)
                    .foregroundStyle(theme.textSecondary)
                    .fixedSize()
            }
            .font(.system(size: 11, design: .monospaced))
            .lineLimit(1)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(tr("输出速率 \(value)，\(detail)", "Output speed \(value), \(detail)"))
            .help(tr("最近一个会话里最近几次回答的平均输出速率，含等待模型开始回答的时间",
                     "Average output speed of the last few replies in the latest session, including the wait before each reply starts"))
        }
    }

    @ViewBuilder
    private func quotaMetrics(_ status: AgentStatus, _ primaryLabel: String, _ theme: PanelTheme,
                              providerKey: String) -> some View {
        // 同一账号里只要有带名字的额度，全部行都用宽标签，进度条才从同一条线开始。
        let wide = !status.scopedLimits.isEmpty
        metric(primaryLabel, status.primary, theme, wide: wide)
        metric("7d", status.weekly, theme, wide: wide,
               paceFraction: Self.weeklyPaceFraction(resetMinutes: status.weekly.resetMinutes))
        ForEach(status.scopedLimits, id: \.id) { limit in
            let pace = Self.isWeeklyScopedLimit(limit, providerKey: providerKey)
                ? Self.weeklyPaceFraction(resetMinutes: limit.window.resetMinutes)
                : nil
            metric(limit.title, limit.window, theme, wide: true, paceFraction: pace)
        }
    }

    @ViewBuilder
    private func metric(_ label: String, _ window: UsageWindow, _ theme: PanelTheme,
                        wide: Bool = false, paceFraction: Double? = nil) -> some View {
        if let percent = window.percent {
            HStack(spacing: 12) {
                Text(label)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textSecondary)
                    .frame(width: wide ? 116 : 52, alignment: .leading)
                    .lineLimit(1)
                UsageBar(percent: percent, theme: theme, paceFraction: paceFraction, showOriginDot: true)
                Text(window.resetMinutes.map(MenuBarController.formatMinutes) ?? "—")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                    .frame(width: 54, alignment: .trailing)
                    .lineLimit(1)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.metricAccessibilityLabel(label: label, percent: percent, resetMinutes: window.resetMinutes,
                                                                 paceFraction: paceFraction))
            .help("\(label) · \(Self.metricTooltip(percent: percent, resetMinutes: window.resetMinutes, paceFraction: paceFraction))")
        }
    }

    private func extraUsageMetric(_ extra: ExtraUsage, _ theme: PanelTheme, wide: Bool) -> some View {
        let pair = UsageFormat.amountPair(extra.used, extra.limit, unit: extra.unit)
        return HStack(spacing: 12) {
            Text(tr("额外用量", "Extra"))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textSecondary)
                .frame(width: wide ? 116 : 52, alignment: .leading)
                .lineLimit(1)
            UsageBar(percent: extra.percent, theme: theme, showOriginDot: true)
            Text(UsageFormat.amount(extra.used, unit: extra.unit, cents: true))
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(theme.textTertiary)
                .lineLimit(1)
                .frame(minWidth: 54, alignment: .trailing)
                .fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.extraUsageAccessibilityLabel(extra))
        .help("\(tr("额外用量", "Extra")) · \(Self.formattedPercent(extra.percent)) · \(pair)")
    }

    static func summary(_ status: AgentStatus, now: Date = Date())
        -> (text: String, warning: Bool, tooltip: String) {
        let notice: UsagePresentation.Notice? = {
            if let notice = UsagePresentation.notice(status, now: now) { return notice }
            guard status.primary.percent == nil, status.weekly.percent == nil, status.error != nil else { return nil }
            return .init(kind: .failure, text: UsagePresentation.missingPrimaryText(status))
        }()
        let cachedAge: String? = status.usageCached
            ? (UsagePresentation.freshnessText(status, now: now) ?? tr("缓存", "Cached"))
            : nil
        let warning = status.usageCached || notice != nil
        let text = [
            cachedAge,
            notice?.text,
            !warning && !status.quota.hasWindows ? UsagePresentation.missingPrimaryText(status) : nil,
        ].compactMap { $0 }.joined(separator: " · ")
        return (text, warning, text)
    }

    @ViewBuilder
    private func providerSummary(_ status: AgentStatus, _ theme: PanelTheme) -> some View {
        let summary = Self.summary(status)
        if !summary.text.isEmpty {
            Text(summary.text)
                .font(.system(size: 11))
                .lineLimit(1)
                .foregroundStyle(summary.warning ? theme.statusWarning : theme.textTertiary)
                .help(summary.tooltip)
        }
    }

    static func sessionTitle(_ session: AgentSession) -> String {
        if let nickname = session.nickname { return nickname }
        if let path = session.projectDirectory { return (path as NSString).lastPathComponent }
        return session.title.isEmpty ? session.agentName : session.title
    }

    private func sessionStrip(_ sessions: [AgentSession], _ theme: PanelTheme) -> some View {
        let live = model.agentSessions.reduce(0) { $0 + ($1.isLive ? 1 : 0) + $1.children.filter(\.isLive).count }
        return VStack(spacing: 4) {
            HStack {
                Text(tr("Agent 会话", "Agent Sessions"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textSecondary)
                Text(tr("\(live) 在线", "\(live) live"))
                    .foregroundStyle(live > 0 ? theme.statusHealthy : theme.textTertiary)
                Spacer()
                Button(tr("全部", "All")) { open(.sessions, showAllSessions: true) }
                    .foregroundStyle(theme.controlAccent)
            }
            ForEach(sessions) { session in
                Button {
                    open(.sessions, sessionID: session.id, showAllSessions: !session.isLive)
                } label: {
                    HStack(spacing: 8) {
                        Circle().fill(session.needsYou ? theme.statusWarning
                                      : session.isLive ? theme.statusHealthy : theme.textTertiary)
                            .frame(width: 5, height: 5)
                        PixelPetView(art: model.mascots.art(for: session.kind), color: session.kind.accentColor(dark: theme.dark))
                            .frame(width: 12, height: 9)
                            .fixedSize()
                        Text(Self.sessionTitle(session)).font(.system(size: 12, weight: .medium))
                        if session.needsYou {
                            Text(tr("等你", "Needs you")).foregroundStyle(theme.statusWarning).fixedSize()
                        }
                        Spacer()
                        Text(verbatim: session.deviceLabel).foregroundStyle(theme.textSecondary)
                            .layoutPriority(1).help(Text(verbatim: session.deviceLabel))
                        Text(session.model).foregroundStyle(theme.textTertiary).truncationMode(.middle)
                        Text(AgentSessionsCard.relativeTime(session.effectiveActivity))
                            .foregroundStyle(theme.textTertiary).monospacedDigit().fixedSize()
                    }
                    .lineLimit(1)
                    .padding(.vertical, 4)
                    .rowHighlight(theme)
                }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    static func meshHealth(configured: Bool, icmpAvailable: Bool, lighthouseReachable: Bool,
                           hosts: [MeshHostView], updatedAt: Date?, now: Date = Date())
        -> (value: String, healthy: Bool, tooltip: String) {
        guard configured else {
            return (tr("未配置", "Not set"), false, tr("未配置 Nebula Lighthouse", "Nebula Lighthouse not configured"))
        }
        guard icmpAvailable else {
            return (tr("不可测", "No ICMP"), false, tr("无法打开 ICMP socket", "ICMP socket unavailable"))
        }
        guard let updatedAt else {
            return (tr("等待读取", "Pending"), false, tr("正在读取 Nebula 节点状态", "Loading Nebula host status"))
        }
        guard !hosts.isEmpty else {
            guard lighthouseReachable else {
                return (tr("读取失败", "Failed"), false, tr("无法读取 Lighthouse 节点名册", "Failed to fetch Lighthouse roster"))
            }
            return (tr("暂无节点", "No hosts"), false, tr("Lighthouse 名册为空", "Lighthouse roster is empty"))
        }
        let reachable = hosts.filter { $0.state == .online }.count
        let value = "\(reachable)/\(hosts.count)"
        let subtitle = UsagePanelView.meshSubtitle(total: hosts.count, reachable: reachable, updatedAt: updatedAt, now: now)
        if MeshMonitor.isStale(updatedAt, maxAge: 120, now: now) {
            return ("\(value) · \(tr("旧", "stale"))", false, subtitle)
        }
        if !lighthouseReachable {
            return ("\(value) · \(tr("失联", "err"))", false, subtitle)
        }
        return (value, reachable == hosts.count, subtitle)
    }

    static func vpsHealth(configuredVeids: Set<String> = [], servers: [VpsSnapshot],
                          failures: [String: VpsFetchError], updatedAt: Date?,
                          now: Date = Date()) -> (value: String, healthy: Bool, tooltip: String) {
        let expected = configuredVeids.isEmpty ? Set(servers.map(\.veid)).union(failures.keys) : configuredVeids
        let total = expected.count
        let matchedServers = servers.filter { expected.contains($0.veid) }
        let running = matchedServers.filter(\.isRunning).count
        let relevantFailures = failures.filter { expected.contains($0.key) }
        let missingCount = expected.subtracting(matchedServers.map(\.veid)).count
        if total == 0 || (updatedAt == nil && matchedServers.isEmpty && relevantFailures.isEmpty) {
            return (tr("更新中", "Updating"), false, tr("正在读取服务器状态", "Loading server status"))
        }
        if matchedServers.isEmpty && !relevantFailures.isEmpty {
            return (tr("读取失败", "Failed"), false, tr("服务器状态读取失败", "Failed to read server status"))
        }
        let value = "\(running)/\(total)"
        // 失败时也会发布 updatedAt，缓存快照的年龄要按实际读取时间计算。
        let oldestFetchedAt = matchedServers.map(\.fetchedAt).min()
        let subtitle = VpsCard.subtitle(total: total, running: running, updatedAt: oldestFetchedAt, now: now)
        if !relevantFailures.isEmpty {
            return ("\(value) · \(tr("失败", "err"))", false,
                    tr("部分或全部服务器读取失败 · ", "One or more server reads failed · ") + subtitle)
        }
        if missingCount > 0 {
            return ("\(value) · \(tr("更新中", "updating"))", false,
                    tr("正在读取其余服务器 · ", "Loading remaining servers · ") + subtitle)
        }
        if KiwiVMMonitor.isStale(oldestFetchedAt, maxAge: 600, now: now) {
            return ("\(value) · \(tr("旧", "stale"))", false, subtitle)
        }
        return (value, running == total && total > 0, subtitle)
    }

    private func healthStrip(_ theme: PanelTheme) -> some View {
        let nebula = Self.meshHealth(configured: mesh.configured, icmpAvailable: mesh.icmpAvailable,
                                     lighthouseReachable: mesh.lighthouseReachable, hosts: mesh.hosts,
                                     updatedAt: mesh.updatedAt)
        return HStack(spacing: 8) {
            healthItem("Nebula", nebula.value, nebula.healthy, .mesh, theme, tooltip: nebula.tooltip)
            if kiwi.configured {
                let vps = Self.vpsHealth(configuredVeids: Set(model.vpsServers.map(\.veid)),
                                         servers: kiwi.servers, failures: kiwi.failures, updatedAt: kiwi.updatedAt)
                healthItem("KiwiVM", vps.value, vps.healthy, .vps, theme, tooltip: vps.tooltip)
            }
            if model.deviceConnectionEnabled {
                healthItem(tr("电子纸", "E-Paper"), model.deviceBadge, model.deviceHealthy, .screen, theme)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
    }

    private func healthItem(_ title: String, _ value: String, _ healthy: Bool,
                            _ section: WorkspaceSection, _ theme: PanelTheme, tooltip: String? = nil) -> some View {
        Button { open(section) } label: {
            HStack(spacing: 4) {
                Text(title).fixedSize()
                Text(value).monospacedDigit().foregroundStyle(healthy ? theme.statusHealthy : theme.statusWarning)
            }
            .font(.system(size: 11))
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
            .rowHighlight(theme)
        }
        .buttonStyle(.plain)
        .help(tooltip ?? "\(AppMenu.title(for: section)) · \(value)")
    }

    func deviceStrip(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            deviceControls(theme)
            AsyncStatusBanner(operations: operations, scope: .deviceAction, theme: theme, compact: true)
            if operations.phase(for: .deviceAction) == .idle, let error = model.deviceReportedError {
                Text(error).font(.system(size: 11)).foregroundStyle(theme.statusWarning).lineLimit(2)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
    }

    private func deviceControls(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            Picker(tr("显示模式", "Display Mode"), selection: Binding(
                get: { model.mode },
                set: { model.onSetMode?($0) }
            )) {
                Text(tr("总览", "Overview")).tag("dashboard")
                Text("Claude").tag("claude")
                Text("Codex").tag("codex")
                Text("Gemini").tag("gemini")
            }
            .labelsHidden()
            .pickerStyle(.segmented)
            .controlSize(.small)
            .tint(theme.segmentedTint)
            .frame(maxWidth: .infinity)
            iconButton("arrow.clockwise", tr("智能刷新", "Smart Refresh"), theme) {
                model.onDeviceRefresh?("smart")
            }
            .fixedSize()
        }
        .disabled(operations.isDeviceBusy)
    }

    static func mainWindowButtonTint(_ theme: PanelTheme) -> Color { theme.segmentedTint }

    private func footer(_ theme: PanelTheme) -> some View {
        let title = tr("打开主窗口", "Open Main Window")
        return HStack(spacing: 8) {
            Button { (onPopOut ?? model.onPopOut)?(nil) } label: {
                Label(title, systemImage: "macwindow")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(Self.mainWindowButtonTint(theme), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(WorkspaceButtonStyle())
            .help(model.globalHotKeyDisplay.map { "\(title)  \($0)" } ?? title)
            Spacer()
            iconButton("gearshape", tr("设置", "Settings") + "  ⌘,", theme) { model.onOpenSettings?(nil) }
            iconButton("power", tr("退出 Elink AI", "Quit Elink AI"), theme) { model.onQuitApp?() }
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private func iconButton(_ icon: String, _ title: String, _ theme: PanelTheme,
                            action: @escaping () -> Void) -> some View {
        CircleIconButton(icon: icon, theme: theme, size: 26, action: action)
            .accessibilityLabel(title)
            .help(title)
    }
}
