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
    var onPopOut: ((WorkspaceDestination?, Bool) -> Void)?

    init(model: PanelModel, operations: AsyncOperationStore, cluster: ClusterManager, mesh: MeshMonitor, kiwi: KiwiVMMonitor,
         onPopOut: ((WorkspaceDestination?, Bool) -> Void)? = nil) {
        self.model = model
        self.operations = operations
        self.cloud = cluster.cloud
        self.mesh = mesh
        self.kiwi = kiwi
        self.onPopOut = onPopOut
    }

    static func shouldCreateNewWindow(modifierFlags: NSEvent.ModifierFlags = NSEvent.modifierFlags) -> Bool {
        modifierFlags.contains(.option)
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
                      showAllSessions: Bool = false, createNew: Bool = shouldCreateNewWindow()) {
        let destination = WorkspaceDestination(section: section, provider: provider, sessionID: sessionID,
                                               showAllSessions: showAllSessions)
        (onPopOut ?? model.onPopOut)?(destination, createNew)
    }

    var body: some View {
        let theme = PanelTheme(appearance.scheme ?? scheme, model.theme)
        VStack(spacing: 10) {
            header(theme)
            if case .failed = operations.phase(for: .usageRefresh) {
                AsyncStatusBanner(operations: operations, scope: .usageRefresh, theme: theme, compact: true)
            }
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 8) {
                    providers(theme)
                    if model.agentSessionsEnabled {
                        let sessions = Self.compactSessions(from: model.agentSessions)
                        if !sessions.isEmpty { sessionStrip(sessions, theme) }
                    }
                    healthStrip(theme)
                    if model.deviceConnectionEnabled { deviceStrip(theme) }
                }
                .padding(3)
            }
            footer(theme)
        }
        .foregroundStyle(theme.textPrimary)
        .padding(12)
        .frame(width: model.showGeminiCard ? 600 : 440)
        .frame(maxHeight: model.panelMaxHeight)
        .background(theme.backgroundGradient)
        .environment(\.colorScheme, appearance.scheme ?? scheme)
    }

    private func header(_ theme: PanelTheme) -> some View {
        let title = tr("打开主窗口", "Open Main Window")
        return HStack(spacing: 6) {
            Group {
                if let logo = AppLogo.image {
                    Image(nsImage: logo).resizable().aspectRatio(contentMode: .fit)
                } else {
                    RoundedRectangle(cornerRadius: 8).fill(theme.accentGradient)
                }
            }
            .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text("Elink AI").font(.system(size: 15, weight: .bold, design: .rounded))
                Text(model.updatedText).font(.system(size: 9)).foregroundStyle(theme.textTertiary)
            }
            Spacer(minLength: 0)
            if cloud.needsLogin {
                PillButton(title: tr("重新登录", "Sign In"), icon: "person.crop.circle", theme: theme) {
                    model.onOpenSettings?(.accounts)
                }
            }
            Button {
                (onPopOut ?? model.onPopOut)?(nil, Self.shouldCreateNewWindow())
            } label: {
                Label(title, systemImage: "macwindow")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(theme.accentForeground)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(theme.accentGradient, in: Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .help(model.globalHotKeyDisplay.map { "\(title)  \($0)" } ?? title)
            iconButton("plus.rectangle.on.rectangle", tr("拆出到新窗口", "Pop Out to New Window"), theme) {
                open(.overview, createNew: true)
            }
            iconButton("arrow.clockwise", tr("刷新", "Refresh"), theme) { model.onRefreshAll?() }
                .disabled(model.refreshingUsage)
        }
    }

    func providers(_ theme: PanelTheme) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ProviderCard(name: "Claude", pet: PixelPet.claude, accent: PanelTheme.claudeColor(dark: theme.dark),
                         status: model.claude, theme: theme, localAccount: model.localAccounts.claude.map {
                             (tr("本机 Claude Code 配置", "Local Claude Code profile"), $0)
                         }, compact: true) { open(.usage, provider: "claude") }
            ProviderCard(name: "Codex", pet: PixelPet.codex, accent: PanelTheme.codexColor(dark: theme.dark),
                         status: model.codex, theme: theme, compact: true) { open(.usage, provider: "codex") }
            if model.showGeminiCard {
                ProviderCard(name: "Gemini", pet: PixelPet.gemini,
                             accent: PanelTheme.geminiColor(dark: theme.dark), status: model.gemini,
                             theme: theme, localAccount: model.localAccounts.antigravity.map {
                                 (tr("本机 Antigravity 登录", "Local Antigravity login"), $0)
                             }, primaryIsFiveHour: false, compact: true) { open(.usage, provider: "gemini") }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    static func sessionTitle(_ session: AgentSession) -> String {
        session.nickname ?? (session.title.isEmpty ? session.kind.rawValue : session.title)
    }

    private func sessionStrip(_ sessions: [AgentSession], _ theme: PanelTheme) -> some View {
        let live = model.agentSessions.reduce(0) { $0 + ($1.isLive ? 1 : 0) + $1.children.filter(\.isLive).count }
        return VStack(spacing: 4) {
            HStack {
                Text(tr("Agent 会话", "Agent Sessions"))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                StateBadge(text: tr("\(live) 在线", "\(live) live"),
                           color: live > 0 ? theme.statusHealthy : theme.textTertiary)
                Spacer()
                Button(tr("全部 →", "All →")) { open(.sessions, showAllSessions: true) }
                    .foregroundStyle(theme.controlAccent)
            }
            ForEach(sessions) { session in
                Button {
                    open(.sessions, sessionID: session.id, showAllSessions: !session.isLive)
                } label: {
                    HStack(spacing: 6) {
                        Circle().fill(session.isLive ? theme.statusHealthy : theme.textTertiary)
                            .frame(width: 6, height: 6)
                        Text(Self.sessionTitle(session))
                        Spacer()
                        Text(session.model).foregroundStyle(theme.textSecondary).truncationMode(.middle)
                        Text(AgentSessionsCard.relativeTime(session.effectiveActivity))
                            .foregroundStyle(theme.textTertiary).monospacedDigit().fixedSize()
                    }
                    .lineLimit(1)
                    .frame(height: 20)
                    .contentShape(Rectangle())
                }
            }
        }
        .buttonStyle(.plain)
        .font(.system(size: 11, weight: .medium))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassCard(theme)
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
            healthPill("Nebula", nebula.value, nebula.healthy, .mesh, theme, tooltip: nebula.tooltip)
            if kiwi.configured {
                let vps = Self.vpsHealth(configuredVeids: Set(model.vpsServers.map(\.veid)),
                                         servers: kiwi.servers, failures: kiwi.failures, updatedAt: kiwi.updatedAt)
                healthPill("KiwiVM", vps.value, vps.healthy, .vps, theme, tooltip: vps.tooltip)
            }
            if model.deviceConnectionEnabled {
                healthPill(tr("电子纸", "E-Paper"), model.deviceBadge, model.deviceHealthy, .screen, theme)
            }
        }
        .padding(6)
        .glassCard(theme)
    }

    private func healthPill(_ title: String, _ value: String, _ healthy: Bool,
                            _ section: WorkspaceSection, _ theme: PanelTheme, tooltip: String? = nil) -> some View {
        Button { open(section) } label: {
            HStack(spacing: 4) {
                Text(title)
                Text(value).monospacedDigit().foregroundStyle(healthy ? theme.statusHealthy : theme.statusWarning)
            }
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 24)
            .background(theme.glassBackground, in: Capsule())
        }
        .buttonStyle(.plain)
        .help(tooltip ?? "\(AppMenu.title(for: section)) · \(value)")
    }

    func deviceStrip(_ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            deviceControls(theme)
            AsyncStatusBanner(operations: operations, scope: .deviceAction, theme: theme, compact: true)
            if operations.phase(for: .deviceAction) == .idle, let error = model.deviceReportedError {
                Text(error).font(.caption).foregroundStyle(theme.statusWarning).lineLimit(2)
            }
        }
        .padding(8)
        .glassCard(theme)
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
            .tint(theme.controlAccent)
            .frame(maxWidth: .infinity)
            PillButton(title: tr("智能刷新", "Smart Refresh"), icon: "wand.and.stars", theme: theme) {
                model.onDeviceRefresh?("smart")
            }
            .fixedSize()
        }
        .disabled(operations.isDeviceBusy)
    }

    private func footer(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            PillButton(title: tr("对账单", "Receipt"), icon: "printer", theme: theme) { open(.receipt) }
            Spacer()
            iconButton("gearshape.fill", tr("设置", "Settings") + "  ⌘,", theme) { model.onOpenSettings?(nil) }
            iconButton("power", tr("退出 Elink AI", "Quit Elink AI"), theme) { model.onQuitApp?() }
        }
    }

    private func iconButton(_ icon: String, _ title: String, _ theme: PanelTheme,
                            action: @escaping () -> Void) -> some View {
        CircleIconButton(icon: icon, theme: theme, action: action)
            .accessibilityLabel(title)
            .help(title)
    }
}
