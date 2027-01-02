import SwiftUI

struct MainWorkspaceView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var operations: AsyncOperationStore
    @ObservedObject var windowModel: MainWindowModel
    @ObservedObject var cluster: ClusterManager
    @ObservedObject private var cloud: CloudAccount
    let mesh: MeshMonitor
    let kiwi: KiwiVMMonitor
    let sshServers: SSHServerMonitor
    let terminals: SSHTerminalSessions
    var receiptSessionCounter: ((Date, Date) -> Int)? = nil
    let settingsModel: SettingsWindowModel
    let updater: UpdateChecker
    private let historyScanner: HistoryScanner?
    private let historyChat: HistoryChatCoordinator?
    private let workflow: WorkflowClient
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(AppTheme.Appearance.defaultsKey) private var appearance = AppTheme.Appearance.auto

    init(model: PanelModel, operations: AsyncOperationStore, windowModel: MainWindowModel, cluster: ClusterManager,
         mesh: MeshMonitor, kiwi: KiwiVMMonitor, sshServers: SSHServerMonitor = SSHServerMonitor(),
         terminals: SSHTerminalSessions = SSHTerminalSessions(),
         settingsModel: SettingsWindowModel, updater: UpdateChecker,
         receiptSessionCounter: ((Date, Date) -> Int)? = nil, historyScanner: HistoryScanner? = nil,
         historyChat: HistoryChatCoordinator? = nil, workflow: WorkflowClient = WorkflowClient()) {
        self.model = model
        self.operations = operations
        self.windowModel = windowModel
        self.cluster = cluster
        self.cloud = cluster.cloud
        self.mesh = mesh
        self.kiwi = kiwi
        self.sshServers = sshServers
        self.terminals = terminals
        self.receiptSessionCounter = receiptSessionCounter
        self.settingsModel = settingsModel
        self.updater = updater
        self.historyScanner = historyScanner
        self.historyChat = historyChat
        self.workflow = workflow
    }

    var body: some View {
        let theme = PanelTheme(appearance.scheme ?? scheme, model.theme)
        NavigationSplitView(columnVisibility: $windowModel.columnVisibility) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 8) {
                    if let logo = AppLogo.image {
                        Image(nsImage: logo).resizable().frame(width: 20, height: 20)
                    }
                    Text("Elink AI").font(.system(size: 13, weight: .semibold))
                }
                .padding(.horizontal, 8)
                group(tr("工作区", "Workspace"), [.overview, .usage, .receipt, .sessions, .workflow], theme)
                group(tr("设备与网络", "Devices & Network"), [.screen, .mesh, .vps], theme)
                Spacer(minLength: 0)
                VStack(alignment: .leading, spacing: 8) {
                    PanelDivider(theme: theme)
                    SidebarAccountView(cloud: cloud, theme: theme,
                                       selected: windowModel.destination.section == .settings,
                                       onLogin: { model.onOpenCloudAccount?() },
                                       onOpenSettings: { model.onOpenSettings?($0) },
                                       onCheckUpdates: {
                                           updater.check()
                                           model.onOpenSettings?(.advanced)
                                           settingsModel.focus(section: .advanced, anchor: .updates)
                                       })
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.sidebarBackground)
            .navigationSplitViewColumnWidth(min: 192, ideal: 208, max: 240)
        } detail: {
            VStack(spacing: 0) {
                bar(theme)
                PanelDivider(theme: theme)
                switch operations.phase(for: .usageRefresh) {
                case .running, .failed:
                    AsyncStatusBanner(operations: operations, scope: .usageRefresh, theme: theme, compact: true)
                        .padding(.horizontal, 20)
                default: EmptyView()
                }
                content(theme)
                    .padding([WorkspaceSection.overview, .settings].contains(windowModel.destination.section) ? 0 : 20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .background(theme.backgroundGradient)
        }
        .foregroundStyle(theme.textPrimary)
        .tint(theme.segmentedTint)
        .environment(\.colorScheme, appearance.scheme ?? scheme)
    }

    private var accountScopeKey: String {
        Self.accountScopeKey(identity: cloud.identity, clusterEnabled: cluster.enabled)
    }

    static func accountScopeKey(identity: CloudIdentity?, clusterEnabled: Bool) -> String {
        // 退出后仍保留 owner，登录状态也必须参与区分。
        let owner = identity?.owner
        return "\(owner?.email ?? "")|\(owner?.keyDigest.base64EncodedString() ?? "")|\(identity?.session != nil)|\(clusterEnabled)"
    }

    private func group(_ title: String, _ sections: [WorkspaceSection], _ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 8).padding(.bottom, 4)
            ForEach(sections) { section in navigationRow(section, theme) }
        }
    }

    private func navigationRow(_ section: WorkspaceSection, _ theme: PanelTheme) -> some View {
        let selected = section == windowModel.destination.section
        return Button { windowModel.selectSection(section) } label: {
            HStack(spacing: 8) {
                if section.parent == nil {
                    SectionIcon(section: section, theme: theme)
                } else {
                    Image(systemName: section.symbol).symbolRenderingMode(.monochrome)
                        .font(.system(size: 12, weight: .medium)).frame(width: 16)
                        .foregroundStyle(selected ? theme.textPrimary : theme.textSecondary)
                        .accessibilityHidden(true)
                }
                Text(AppMenu.title(for: section))
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected || section.parent == nil ? theme.textPrimary : theme.textSecondary)
            }
            .lineLimit(1)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: section.parent == nil ? 32 : 28)
            .rowHighlight(theme, selected: selected, fill: theme.navigationFill)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        // 子页面缩进到上级图标的中线右侧，细线说明它属于上面那一项。
        .padding(.leading, section.parent == nil ? 0 : 24)
        .overlay(alignment: .leading) {
            if section.parent != nil {
                Rectangle().fill(theme.textTertiary.opacity(0.35)).frame(width: 1).padding(.leading, 18)
            }
        }
    }

    private func statusLine(_ text: String, _ color: Color, _ theme: PanelTheme) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.system(size: 11)).monospacedDigit().foregroundStyle(theme.textSecondary)
        }
        .lineLimit(1)
    }

    private func bar(_ theme: PanelTheme) -> some View {
        let sidebarHidden = windowModel.columnVisibility == .detailOnly
        let sidebarLabel = sidebarHidden ? tr("展开侧栏", "Show Sidebar") : tr("收起侧栏", "Hide Sidebar")
        return HStack(spacing: 12) {
            CircleIconButton(icon: "sidebar.leading", theme: theme) {
                withAnimation(reduceMotion ? nil : .default) { windowModel.toggleSidebar() }
            }
            .accessibilityLabel(sidebarLabel)
            .help(sidebarLabel + " (⌃⌘S)")
            HStack(spacing: 8) {
                if let parent = windowModel.destination.section.parent {
                    Button { windowModel.selectSection(parent) } label: {
                        Text(AppMenu.title(for: parent)).foregroundStyle(theme.textSecondary)
                    }
                    .buttonStyle(WorkspaceButtonStyle())
                    Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(theme.textTertiary).accessibilityHidden(true)
                }
                Text(AppMenu.title(for: windowModel.destination.section)).fontWeight(.semibold)
                    .accessibilityAddTraits(.isHeader)
            }
            .font(.system(size: 17))
            Spacer(minLength: 0)
            if cloud.needsLogin {
                PillButton(title: tr("重新登录", "Sign in again"), icon: "person", theme: theme) {
                    model.onOpenSettings?(.accounts)
                }
            }
            if cluster.enabled {
                let online = cluster.nodes.filter { $0.nodeID == cluster.nodeID || $0.isOnline() }.count
                statusLine(tr("\(online)/\(cluster.nodes.count) 台在线", "\(online)/\(cluster.nodes.count) online"),
                           online == cluster.nodes.count ? theme.statusHealthy : theme.statusWarning, theme)
                    .fixedSize()
            }
            CircleIconButton(icon: "arrow.clockwise", theme: theme) { model.onRefreshAll?() }
                .disabled(model.refreshingUsage)
                .accessibilityLabel(tr("刷新", "Refresh"))
                .help(tr("刷新用量", "Refresh Usage"))
        }
        .lineLimit(1)
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    @ViewBuilder
    private func content(_ theme: PanelTheme) -> some View {
        switch windowModel.destination.section {
        case .overview:
            OverviewWorkspaceView(model: model, mesh: mesh, kiwi: kiwi, theme: theme,
                                  onSelectDestination: windowModel.navigate)
        case .usage:
            let activeProvider = windowModel.destination.provider ?? "claude"
            let providerAccent = activeProvider == "gemini" ? PanelTheme.geminiColor(dark: theme.dark)
                : activeProvider == "codex" ? PanelTheme.codexColor(dark: theme.dark)
                : PanelTheme.claudeColor(dark: theme.dark)
            UsageStatsView(provider: activeProvider, title: activeProvider.capitalized,
                           pet: model.mascots.art(forProviderKey: activeProvider),
                           accent: providerAccent, theme: theme,
                           clusterNodes: cluster.enabled ? cluster.nodes : [], store: cluster.store,
                           layout: .regular, language: model.language,
                           onSelectProvider: { windowModel.destination.provider = $0 },
                           onBack: {})
                .id("\(activeProvider)|\(accountScopeKey)")
                .glassCard(theme)
        case .sessions:
            SessionsWorkspacePage(model: model, windowModel: windowModel,
                                  archive: historyScanner?.archive ?? HistoryArchive(store: cluster.store),
                                  scanner: historyScanner, chat: historyChat, theme: theme, localID: cluster.nodeID,
                                  localName: cluster.nodeName, nodes: cluster.nodes)
        case .workflow:
            WorkflowWorkspaceView(client: workflow, active: windowModel.isVisible, theme: theme, mascots: model.mascots)
        case .receipt:
            ReceiptView(theme: theme, clusterEnabled: cluster.enabled, store: cluster.store,
                        language: model.language, sessionCounter: receiptSessionCounter)
                .id(accountScopeKey)
        case .mesh:
            MeshDetailView(mesh: mesh, panel: model, theme: theme, layout: .regular,
                           autoReload: windowModel.isVisible, onBack: {})
                .listSurface(theme)
        case .vps:
            VpsDetailView(monitor: kiwi, ssh: sshServers, terminals: terminals,
                          terminalServerID: $windowModel.destination.terminalServerID,
                          active: windowModel.isVisible, theme: theme, onRename: { model.onRenameVPS?($0, $1) },
                          onOpenSettings: { model.onOpenSettings?(.network) }, layout: .regular, onBack: {})
        case .settings:
            SettingsView(model: model, operations: operations, windowModel: settingsModel, updater: updater,
                         cluster: cluster, mesh: mesh)
        case .screen:
            ScreenWorkspaceView(model: model, operations: operations, theme: theme)
        }
    }
}

extension WorkspaceSection {
    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .usage: return "chart.bar"
        case .sessions: return "terminal"
        case .workflow: return "point.3.connected.trianglepath.dotted"
        case .receipt: return "doc.text"
        case .mesh: return "network"
        case .vps: return "server.rack"
        case .screen: return "display"
        case .settings: return "gearshape"
        }
    }

    /// 侧边栏里归在哪一项下面：对账单由用量算出。
    var parent: WorkspaceSection? {
        switch self {
        case .receipt: return .usage
        default: return nil
        }
    }

    fileprivate func tint(_ theme: PanelTheme) -> Color {
        switch self {
        case .overview, .mesh: return PanelTheme.geminiColor(dark: theme.dark)
        case .usage, .receipt: return theme.seriesColor
        case .sessions, .vps: return PanelTheme.codexColor(dark: theme.dark)
        case .workflow: return theme.controlAccent
        case .screen: return PanelTheme.claudeColor(dark: theme.dark)
        case .settings: return theme.textSecondary
        }
    }
}

/// 一级分类的图标：浅色圆角方块配同色线条。
struct SectionIcon: View {
    let section: WorkspaceSection
    let theme: PanelTheme

    var body: some View {
        let tint = section.tint(theme)
        Image(systemName: section.symbol).symbolRenderingMode(.monochrome)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 20, height: 20)
            .background(tint.opacity(theme.dark ? 0.22 : 0.14), in: RoundedRectangle(cornerRadius: 5))
            .accessibilityHidden(true)
    }
}

struct WorkspaceButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.5)
    }
}
