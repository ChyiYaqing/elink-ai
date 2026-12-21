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
                .padding(.horizontal, 14).padding(.bottom, 8)
            }
            if case .failed = operations.phase(for: .usageRefresh) {
                AsyncStatusBanner(operations: operations, scope: .usageRefresh, theme: theme, compact: true)
                    .padding(.horizontal, 14)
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

    private func header(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            if let logo = AppLogo.image {
                Image(nsImage: logo).resizable().frame(width: 22, height: 22)
            }
            Text("Elink AI").font(.system(size: 14, weight: .semibold))
            Text(model.updatedText).foregroundStyle(theme.textTertiary).lineLimit(1)
            Spacer(minLength: 0)
            iconButton("arrow.clockwise", tr("刷新", "Refresh"), theme) { model.onRefreshAll?() }
                .disabled(model.refreshingUsage)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    func providers(_ theme: PanelTheme) -> some View {
        VStack(spacing: 0) {
            providerRow("Claude", PixelPet.claude, PanelTheme.claudeColor(dark: theme.dark),
                        model.claude, theme, localEmail: model.localAccounts.claude)
            PanelDivider(theme: theme).padding(.horizontal, 14)
            providerRow("Codex", PixelPet.codex, PanelTheme.codexColor(dark: theme.dark), model.codex, theme)
            if model.showGeminiCard {
                PanelDivider(theme: theme).padding(.horizontal, 14)
                providerRow("Gemini", PixelPet.gemini, PanelTheme.geminiColor(dark: theme.dark),
                            model.gemini, theme, localEmail: model.localAccounts.antigravity)
            }
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .lineLimit(1)
    }

    private static func accountLabel(_ account: QuotaAccount, among accounts: [QuotaAccount]) -> String {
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

    private func providerRow(_ name: String, _ pet: [String], _ accent: Color, _ status: AgentStatus,
                             _ theme: PanelTheme, localEmail: String? = nil) -> some View {
        let accounts = status.accounts ?? []
        let primary = accounts.first?.status ?? status
        let identity = Self.quotaIdentity(status, localEmail: localEmail)
        return Button { open(.usage, provider: name.lowercased()) } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    PixelPetView(art: pet, color: accent).frame(width: 20, height: 14)
                    Text(name).font(.system(size: 13, weight: .semibold)).fixedSize()
                    LiveProviderStatus(status: status, theme: theme).fixedSize()
                    Spacer(minLength: 0)
                    if let heading = identity.heading {
                        Text(verbatim: heading).foregroundStyle(theme.textTertiary)
                            .truncationMode(accounts.first?.unidentified == true ? .tail : .middle).help(heading)
                    }
                }
                let primaryLabel = name == "Gemini" ? tr("主额度", "Primary") : "5h"
                quotaMetrics(primary, primaryLabel, theme)
                if let extra = primary.extraUsage {
                    HStack(spacing: 7) {
                        metricBar(tr("额外用量", "Extra"), percent: extra.percent, theme)
                    }
                    .help(UsageFormat.amountPair(extra.used, extra.limit, unit: extra.unit))
                }
                if let balance = primary.creditBalance {
                    HStack {
                        Text(tr("积分余额", "Credits")).foregroundStyle(theme.textSecondary)
                        Spacer()
                        Text(UsageFormat.credits(balance)).font(.system(size: 12, weight: .semibold))
                    }
                }
                if name == "Gemini", accounts.count > 1 {
                    providerSummary(primary, [], theme, primaryLabel: primaryLabel)
                    ForEach(accounts.dropFirst()) { account in
                        PanelDivider(theme: theme)
                        let label = Self.accountLabel(account, among: accounts)
                        Text(verbatim: label).foregroundStyle(theme.textTertiary)
                            .truncationMode(account.unidentified == true ? .tail : .middle).help(label)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        quotaMetrics(account.status, primaryLabel, theme)
                        providerSummary(account.status, [], theme, primaryLabel: primaryLabel)
                    }
                } else {
                    providerSummary(primary, accounts, theme, primaryLabel: primaryLabel)
                }
                if let note = identity.loginNote {
                    Text(verbatim: note).foregroundStyle(theme.textTertiary).help(note)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 10)
            .rowHighlight(theme, radius: 0)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func quotaMetrics(_ status: AgentStatus, _ primaryLabel: String, _ theme: PanelTheme) -> some View {
        metric(primaryLabel, status.primary, theme)
        metric("7d", status.weekly, theme)
        ForEach(status.scopedLimits, id: \.id) { limit in
            metric(limit.title, limit.window, theme, scoped: true)
        }
    }

    @ViewBuilder
    private func metric(_ label: String, _ window: UsageWindow, _ theme: PanelTheme, scoped: Bool = false) -> some View {
        if let percent = window.percent {
            HStack(spacing: 7) {
                metricBar(label, percent: percent, theme, scoped: scoped)
                Text(window.resetMinutes.map(MenuBarController.formatMinutes) ?? "—")
                    .foregroundStyle(theme.textTertiary).frame(width: 54, alignment: .trailing)
                    .help(UsagePresentation.quotaResetText(window.resetMinutes))
            }
        }
    }

    @ViewBuilder
    private func metricBar(_ label: String, percent: Double, _ theme: PanelTheme, scoped: Bool = false) -> some View {
        Text(label).foregroundStyle(theme.textSecondary)
            .frame(width: scoped ? 92 : 46, alignment: .leading).help(label)
        UsageBar(percent: percent, theme: theme)
        Text("\(Int(percent))%").font(.system(size: 12, weight: .semibold))
            .monospacedDigit().frame(width: 38, alignment: .trailing)
    }

    static func summary(_ primary: AgentStatus, accounts: [QuotaAccount], now: Date = Date(), primaryLabel: String = "5h")
        -> (text: String, warning: Bool, tooltip: String) {
        func notice(_ status: AgentStatus) -> UsagePresentation.Notice? {
            if let notice = UsagePresentation.notice(status, now: now) { return notice }
            guard status.primary.percent == nil, status.weekly.percent == nil, status.error != nil else { return nil }
            return .init(kind: .failure, text: UsagePresentation.missingPrimaryText(status))
        }

        func cachedAge(_ status: AgentStatus) -> String? {
            guard status.usageCached else { return nil }
            return UsagePresentation.freshnessText(status, now: now) ?? tr("缓存", "Cached")
        }

        let extra = accounts.dropFirst()
        let primaryNotice = notice(primary)
        var kinds = Set<UsagePresentation.NoticeKind>()
        var fullWindows: [String] = []
        var details: [String] = []
        for account in extra {
            let status = account.status
            let alert = notice(status)
            if let alert { kinds.insert(alert.kind) }
            var windows: [String] = []
            if let percent = status.primary.percent, percent >= 100 {
                windows.append("\(primaryLabel) \(Int(percent))%")
            }
            for limit in status.scopedLimits {
                if let percent = limit.window.percent, percent >= 100 {
                    windows.append("\(limit.title) \(Int(percent))%")
                }
            }
            fullWindows += windows
            let weekly = status.weekly.percent.map { "7d \(Int($0))%" }
            let fields = [accountLabel(account, among: accounts), weekly] + windows + [cachedAge(status), alert?.text]
            details.append(fields.compactMap { $0 }.joined(separator: " · "))
        }
        let oldestCache = extra.filter { $0.usage.isCached }.min {
            ($0.usage.fetchedAt ?? .distantPast) < ($1.usage.fetchedAt ?? .distantPast)
        }
        let extraHighWeekly = extra.compactMap { $0.usage.weekly.percent }.max()
        var peak: String?
        if let high = extraHighWeekly, UsageLevel.level(usedPercent: high) != .healthy {
            peak = tr("最高 7d \(Int(high))%", "peak 7d \(Int(high))%")
        }
        let warning = primary.usageCached || primaryNotice != nil || oldestCache != nil
            || !kinds.isEmpty || !fullWindows.isEmpty || peak != nil
        let count = tr("另有 \(extra.count) 个账号", extra.count == 1 ? "1 more account" : "\(extra.count) more accounts")
        let summary = [
            cachedAge(primary),
            extra.isEmpty ? nil : count,
            primary.usageCached ? nil : oldestCache.flatMap { cachedAge($0.status) },
            fullWindows.count > 1 ? tr("有窗口已满", "Window full") : fullWindows.first,
            peak,
            primaryNotice?.text,
            kinds.contains(.limit) ? tr("已达到用量上限", "Usage limit reached") : nil,
            kinds.contains(.failure) ? tr("更新失败", "Update failed") : nil,
            kinds.contains(.cachedRateLimit) ? tr("用量更新受限", "Usage updates limited") : nil,
            !warning && !primary.quota.hasWindows ? UsagePresentation.missingPrimaryText(primary) : nil
        ].compactMap { $0 }.joined(separator: " · ")
        return (summary, warning, ([summary] + details).joined(separator: "\n"))
    }

    @ViewBuilder
    private func providerSummary(_ primary: AgentStatus, _ accounts: [QuotaAccount], _ theme: PanelTheme,
                                 primaryLabel: String) -> some View {
        let summary = Self.summary(primary, accounts: accounts, primaryLabel: primaryLabel)
        if !summary.text.isEmpty {
            Text(summary.text).lineLimit(1)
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
                    HStack(spacing: 6) {
                        Circle().fill(session.isLive ? theme.statusHealthy : theme.textTertiary)
                            .frame(width: 5, height: 5)
                        PixelPetView(art: session.kind.pet, color: session.kind.accentColor(dark: theme.dark))
                            .frame(width: 12, height: 9)
                            .fixedSize()
                        Text(Self.sessionTitle(session)).font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text(verbatim: session.deviceLabel).foregroundStyle(theme.textSecondary)
                            .layoutPriority(1).help(Text(verbatim: session.deviceLabel))
                        Text(session.model).foregroundStyle(theme.textTertiary).truncationMode(.middle)
                        Text(AgentSessionsCard.relativeTime(session.effectiveActivity))
                            .foregroundStyle(theme.textTertiary).monospacedDigit().fixedSize()
                    }
                    .lineLimit(1)
                    .padding(.vertical, 5)
                    .rowHighlight(theme)
                }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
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
        return HStack(spacing: 6) {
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
        .padding(.horizontal, 10).padding(.vertical, 6)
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
            .frame(maxWidth: .infinity, minHeight: 24)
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
        .padding(.horizontal, 14).padding(.bottom, 9)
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
        return HStack(spacing: 6) {
            Button { (onPopOut ?? model.onPopOut)?(nil) } label: {
                Label(title, systemImage: "macwindow")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(Self.mainWindowButtonTint(theme), in: RoundedRectangle(cornerRadius: 7))
            }
            .buttonStyle(WorkspaceButtonStyle())
            .help(model.globalHotKeyDisplay.map { "\(title)  \($0)" } ?? title)
            Spacer()
            iconButton("gearshape", tr("设置", "Settings") + "  ⌘,", theme) { model.onOpenSettings?(nil) }
            iconButton("power", tr("退出 Elink AI", "Quit Elink AI"), theme) { model.onQuitApp?() }
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    private func iconButton(_ icon: String, _ title: String, _ theme: PanelTheme,
                            action: @escaping () -> Void) -> some View {
        CircleIconButton(icon: icon, theme: theme, size: 26, action: action)
            .accessibilityLabel(title)
            .help(title)
    }
}
