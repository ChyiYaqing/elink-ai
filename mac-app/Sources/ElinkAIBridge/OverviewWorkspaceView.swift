import SwiftUI

struct OverviewWorkspaceView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var mesh: MeshMonitor
    @ObservedObject var kiwi: KiwiVMMonitor
    let theme: PanelTheme
    let onSelectDestination: (WorkspaceDestination) -> Void

    func selectProvider(_ provider: String) {
        onSelectDestination(WorkspaceDestination(section: .usage, provider: provider))
    }

    func select(_ section: WorkspaceSection, sessionID: String? = nil) {
        onSelectDestination(WorkspaceDestination(section: section, sessionID: sessionID))
    }

    var body: some View {
        GeometryReader { geo in
            dashboard(columns: Self.columns(cards: 2 + (model.showGeminiCard ? 1 : 0) + (model.showGrokCard ? 1 : 0),
                                            width: geo.size.width))
        }
    }

    /// 四张卡片放不下一行时排成两行两列，不留单独一张。
    static func columns(cards: Int, width: CGFloat) -> Int {
        switch cards {
        case 4: return width >= 1000 ? 4 : 2
        case 3: return width >= 748 ? 3 : 2
        default: return 2
        }
    }

    private func dashboard(columns: Int) -> some View {
        ScrollView {
            VStack(spacing: 16) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 16, alignment: .top),
                                         count: columns), spacing: 16) {
                    ProviderCard(name: "Claude", pet: model.mascots.art(for: MascotProvider.claude), accent: PanelTheme.claudeColor(dark: theme.dark),
                                 status: model.claude, theme: theme, localAccount: model.localAccounts.claude.map {
                                     (tr("本机 Claude Code 配置", "Local Claude Code profile"), $0)
                                 }, cost: model.claudeCost) { selectProvider("claude") }
                    ProviderCard(name: "Codex", pet: model.mascots.art(for: MascotProvider.codex), accent: PanelTheme.codexColor(dark: theme.dark),
                                 status: model.codex, theme: theme, cost: model.codexCost) { selectProvider("codex") }
                    if model.showGeminiCard {
                        ProviderCard(name: "Gemini", pet: model.mascots.art(for: MascotProvider.gemini),
                                     accent: PanelTheme.geminiColor(dark: theme.dark), status: model.gemini,
                                     theme: theme, localAccount: model.localAccounts.antigravity.map {
                                         (tr("本机 Antigravity 登录", "Local Antigravity login"), $0)
                                     }, localAccountProduct: "Antigravity", cost: model.geminiCost,
                                     primaryIsFiveHour: false) { selectProvider("gemini") }
                    }
                    if model.showGrokCard {
                        ProviderCard(name: "Grok", pet: PixelPet.grok, accent: PanelTheme.grokColor(dark: theme.dark),
                                     status: model.grok, theme: theme, cost: model.grokCost, weeklyOnly: true,
                                     onOpenStats: nil)
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    sessions
                    VStack(spacing: 16) {
                        if model.deviceConnectionEnabled {
                            summary(.screen, subtitle: model.deviceSummary)
                        }
                        summary(.mesh, subtitle: UsagePanelView.meshSubtitle(
                            total: mesh.hosts.count, reachable: mesh.hosts.filter { $0.state == .online }.count,
                            updatedAt: mesh.updatedAt
                        ))
                        if kiwi.configured {
                            VpsCard(monitor: kiwi, theme: theme) { select(.vps) }
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(20)
            .font(.system(size: 12))
            .monospacedDigit()
        }
    }

    private var sessions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { select(.sessions) } label: { heading(.sessions).rowHighlight(theme) }
            if !model.agentSessionsEnabled {
                Text(tr("会话监控已关闭", "Session monitoring is off"))
                PillButton(title: tr("前往设置", "Open Settings"), icon: "gearshape", theme: theme) {
                    model.onOpenSettings?(.advanced)
                }
            } else if model.agentSessions.isEmpty {
                Text(tr("暂无最近会话", "No recent sessions"))
            } else {
                Text(AgentSessionsCard.subtitle(sessions: model.agentSessions)).font(.system(size: 12))
                ForEach(model.agentSessions.prefix(6)) { session in
                    PanelDivider(theme: theme)
                    Button { select(.sessions, sessionID: session.id) } label: {
                        SessionSummaryRow(session: session, theme: theme).rowHighlight(theme)
                    }
                }
            }
        }
        .buttonStyle(WorkspaceButtonStyle())
        .foregroundStyle(theme.textSecondary)
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard(theme)
    }

    private func summary(_ section: WorkspaceSection, subtitle: String) -> some View {
        Button { select(section) } label: {
            VStack(alignment: .leading, spacing: 12) {
                heading(section)
                if section == .screen {
                    ScreenPreview(image: model.previewImage, theme: theme)
                        .frame(height: 144)
                }
                Text(subtitle).font(.system(size: 12)).foregroundStyle(theme.textSecondary)
            }
            .padding(16)
            .rowHighlight(theme, radius: 10)
            .glassCard(theme)
        }
        .buttonStyle(WorkspaceButtonStyle())
    }

    private func heading(_ section: WorkspaceSection) -> some View {
        HStack {
            Label { Text(AppMenu.title(for: section)) } icon: { SectionIcon(section: section, theme: theme) }
                .font(.system(size: 14, weight: .semibold)).foregroundStyle(theme.textPrimary)
            Spacer()
            Image(systemName: "chevron.right").font(.system(size: 12)).foregroundStyle(theme.textTertiary)
        }
        .contentShape(Rectangle())
    }
}
