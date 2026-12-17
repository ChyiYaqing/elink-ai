import SwiftUI

struct MainWorkspaceView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var operations: AsyncOperationStore
    @ObservedObject var windowModel: MainWindowModel
    @ObservedObject var cluster: ClusterManager
    @ObservedObject private var cloud: CloudAccount
    let mesh: MeshMonitor
    let kiwi: KiwiVMMonitor
    var receiptSessionCounter: ((Date, Date) -> Int)? = nil
    let onNewWindow: (() -> Void)?
    @Environment(\.colorScheme) private var scheme
    @AppStorage(AppTheme.Appearance.defaultsKey) private var appearance = AppTheme.Appearance.auto

    init(model: PanelModel, operations: AsyncOperationStore, windowModel: MainWindowModel, cluster: ClusterManager,
         mesh: MeshMonitor, kiwi: KiwiVMMonitor, receiptSessionCounter: ((Date, Date) -> Int)? = nil,
         onNewWindow: (() -> Void)? = nil) {
        self.model = model
        self.operations = operations
        self.windowModel = windowModel
        self.cluster = cluster
        self.cloud = cluster.cloud
        self.mesh = mesh
        self.kiwi = kiwi
        self.receiptSessionCounter = receiptSessionCounter
        self.onNewWindow = onNewWindow
    }

    var body: some View {
        let theme = PanelTheme(appearance.scheme ?? scheme, model.theme)
        NavigationSplitView(columnVisibility: $windowModel.columnVisibility) {
            VStack(alignment: .leading, spacing: 16) {
                group(tr("工作区", "Workspace"), [.overview, .usage, .sessions, .receipt], theme)
                group(tr("基础设施", "Infrastructure"), [.mesh, .vps, .screen], theme)
                Spacer()
                Divider()
                Label(cloudStatus, systemImage: "icloud")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
                PillButton(title: tr("设置…", "Settings…"), icon: "gearshape.fill", theme: theme) {
                    model.onOpenSettings?(nil)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(theme.cardGradient)
            .navigationSplitViewColumnWidth(min: 200, ideal: 220, max: 260)
        } detail: {
            VStack(spacing: 14) {
                bar(theme)
                switch operations.phase(for: .usageRefresh) {
                case .running, .failed:
                    AsyncStatusBanner(operations: operations, scope: .usageRefresh, theme: theme, compact: true)
                default: EmptyView()
                }
                content(theme)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .padding(16)
            .background(theme.backgroundGradient)
        }
        .foregroundStyle(theme.textPrimary)
        .tint(theme.controlAccent)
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

    private var cloudStatus: String {
        if cloud.needsLogin { return tr("登录已过期", "Sign-in expired") }
        if cloud.syncing { return tr("云同步中…", "Syncing…") }
        if cloud.signedIn {
            return cloud.errorMessage == nil ? tr("已连接云端", "Cloud connected") : tr("同步失败", "Sync failed")
        }
        return tr("未登录云端", "Cloud signed out")
    }

    private func group(_ title: String, _ sections: [WorkspaceSection], _ theme: PanelTheme) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(theme.textTertiary)
                .padding(.horizontal, 10).padding(.bottom, 4)
            ForEach(sections) { section in
                let selected = section == windowModel.destination.section
                Button {
                    windowModel.selectSection(section)
                } label: {
                    Label(AppMenu.title(for: section), systemImage: section.symbol)
                        .font(.system(size: 13, weight: selected ? .semibold : .medium, design: .rounded))
                        .foregroundStyle(selected ? theme.accentForeground : theme.textPrimary)
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                        .background {
                            if selected { RoundedRectangle(cornerRadius: 8).fill(theme.accentGradient) }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(WorkspaceButtonStyle())
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func bar(_ theme: PanelTheme) -> some View {
        HStack(spacing: 10) {
            Text(AppMenu.title(for: windowModel.destination.section))
                .font(.system(size: 20, weight: .bold, design: .rounded))
            Spacer(minLength: 0)
            if cloud.needsLogin {
                PillButton(title: tr("重新登录", "Sign in again"), icon: "person", theme: theme) {
                    model.onOpenSettings?(.accounts)
                }
            }
            if cluster.enabled {
                let online = cluster.nodes.filter { $0.isOnline() }.count
                StateBadge(text: tr("\(online)/\(cluster.nodes.count) 台在线", "\(online)/\(cluster.nodes.count) online"),
                           color: online == cluster.nodes.count ? theme.statusHealthy : theme.statusWarning)
            } else {
                StateBadge(text: cloudStatus, color: cloud.needsLogin || cloud.errorMessage != nil
                           ? theme.statusWarning : cloud.signedIn ? theme.statusHealthy : theme.textSecondary)
            }
            Button { model.onRefreshAll?() } label: {
                Label(tr("刷新", "Refresh"), systemImage: "arrow.clockwise")
            }
            .disabled(model.refreshingUsage)
            .help(tr("刷新用量", "Refresh Usage"))
            Button { onNewWindow?() } label: {
                Label(tr("新建主窗口", "New Main Window"), systemImage: "plus.rectangle.on.rectangle")
            }
            .help(tr("新建主窗口", "New Main Window"))
        }
        .labelStyle(.iconOnly)
        .lineLimit(1)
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
                           pet: activeProvider == "gemini" ? PixelPet.gemini
                               : activeProvider == "codex" ? PixelPet.codex : PixelPet.claude,
                           accent: providerAccent, theme: theme,
                           clusterNodes: cluster.enabled ? cluster.nodes : [], store: cluster.store,
                           layout: .regular, language: model.language,
                           onSelectProvider: { windowModel.destination.provider = $0 },
                           onBack: {})
                .id("\(activeProvider)|\(accountScopeKey)")
                .glassCard(theme)
        case .sessions:
            SessionsWorkspaceView(model: model, windowModel: windowModel, theme: theme)
        case .receipt:
            ReceiptView(theme: theme, clusterEnabled: cluster.enabled, store: cluster.store,
                        layout: .regular, language: model.language,
                        sessionCounter: receiptSessionCounter, onBack: {})
                .id(accountScopeKey)
                .glassCard(theme)
        case .mesh:
            MeshDetailView(mesh: mesh, panel: model, theme: theme, layout: .regular,
                           autoReload: windowModel.isVisible, onBack: {})
                .glassCard(theme)
        case .vps:
            VpsDetailView(monitor: kiwi, theme: theme, onRename: { model.onRenameVPS?($0, $1) },
                          onOpenSettings: { model.onOpenSettings?(.network) }, layout: .regular, onBack: {})
        case .screen:
            ScreenWorkspaceView(model: model, operations: operations, theme: theme)
        }
    }
}

extension WorkspaceSection {
    var symbol: String {
        switch self {
        case .overview: return "square.grid.2x2"
        case .usage: return "chart.bar.xaxis"
        case .sessions: return "terminal"
        case .receipt: return "printer"
        case .mesh: return "network"
        case .vps: return "server.rack"
        case .screen: return "display"
        }
    }
}

struct WorkspaceButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.95 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
