import AppKit
import SwiftUI

struct CompactPopoverView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject private var cloud: CloudAccount
    @ObservedObject var mesh: MeshMonitor
    @ObservedObject var kiwi: KiwiVMMonitor
    @Environment(\.colorScheme) private var scheme
    @AppStorage(AppTheme.Appearance.defaultsKey) private var appearance = AppTheme.Appearance.auto
    var onPopOut: ((WorkspaceDestination, Bool) -> Void)?

    init(model: PanelModel, cluster: ClusterManager, mesh: MeshMonitor, kiwi: KiwiVMMonitor,
         onPopOut: ((WorkspaceDestination, Bool) -> Void)? = nil) {
        self.model = model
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
        return Array(candidates.sorted { $0.lastModified > $1.lastModified }.prefix(limit))
    }

    private func open(_ section: WorkspaceSection, provider: String? = nil, sessionID: String? = nil,
                      createNew: Bool = shouldCreateNewWindow()) {
        let destination = WorkspaceDestination(section: section, provider: provider, sessionID: sessionID)
        (onPopOut ?? model.onPopOut)?(destination, createNew)
    }

    var body: some View {
        let theme = PanelTheme(appearance.scheme ?? scheme, model.theme)
        VStack(spacing: 10) {
            header(theme)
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
            Button { open(.overview) } label: {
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

    private func sessionStrip(_ sessions: [AgentSession], _ theme: PanelTheme) -> some View {
        let live = model.agentSessions.reduce(0) { $0 + ($1.isLive ? 1 : 0) + $1.children.filter(\.isLive).count }
        return VStack(spacing: 4) {
            HStack {
                Text(tr("Agent 会话", "Agent Sessions"))
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                StateBadge(text: tr("\(live) 在线", "\(live) live"),
                           color: live > 0 ? theme.statusHealthy : theme.textTertiary)
                Spacer()
                Button(tr("全部 →", "All →")) { open(.sessions) }
                    .foregroundStyle(theme.controlAccent)
            }
            ForEach(sessions) { session in
                Button { open(.sessions, sessionID: session.id) } label: {
                    HStack(spacing: 6) {
                        Circle().fill(session.isLive ? theme.statusHealthy : theme.textTertiary)
                            .frame(width: 6, height: 6)
                        Text(session.title.isEmpty ? session.kind.rawValue : session.title)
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

    private func healthStrip(_ theme: PanelTheme) -> some View {
        let reachable = mesh.hosts.filter { $0.state == .online }.count
        return HStack(spacing: 6) {
            healthPill("Nebula", mesh.configured ? "\(reachable)/\(mesh.hosts.count)" : tr("未配置", "Not set"),
                       mesh.lighthouseReachable && reachable == mesh.hosts.count, .mesh, theme)
            if kiwi.configured {
                let running = kiwi.servers.filter(\.isRunning).count
                healthPill("KiwiVM", "\(running)/\(kiwi.servers.count)",
                           running > 0 && running == kiwi.servers.count && kiwi.failures.isEmpty, .vps, theme)
            }
            if model.deviceConnectionEnabled {
                healthPill(tr("电子纸", "E-Paper"), model.deviceBadge, model.deviceHealthy, .screen, theme)
            }
        }
        .padding(6)
        .glassCard(theme)
    }

    private func healthPill(_ title: String, _ value: String, _ healthy: Bool,
                            _ section: WorkspaceSection, _ theme: PanelTheme) -> some View {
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
        .help("\(AppMenu.title(for: section)) · \(value)")
    }

    private func deviceStrip(_ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            Picker(tr("显示模式", "Display Mode"), selection: Binding(
                get: { model.mode },
                set: { model.mode = $0; model.onSetMode?($0) }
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
        .disabled(model.busy)
        .padding(8)
        .glassCard(theme)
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
