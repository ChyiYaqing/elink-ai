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
            dashboard(columns: model.showGeminiCard && geo.size.width >= 620 ? 3 : 2)
        }
    }

    private func dashboard(columns: Int) -> some View {
        ScrollView {
            VStack(spacing: 14) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                                         count: columns)) {
                    ProviderCard(name: "Claude", pet: PixelPet.claude, accent: PanelTheme.claudeColor(dark: theme.dark),
                                 status: model.claude, theme: theme, localAccount: model.localAccounts.claude.map {
                                     (tr("本机 Claude Code 配置", "Local Claude Code profile"), $0)
                                 }, cost: model.claudeCost) { selectProvider("claude") }
                    ProviderCard(name: "Codex", pet: PixelPet.codex, accent: PanelTheme.codexColor(dark: theme.dark),
                                 status: model.codex, theme: theme, cost: model.codexCost) { selectProvider("codex") }
                    if model.showGeminiCard {
                        ProviderCard(name: "Gemini", pet: PixelPet.gemini,
                                     accent: PanelTheme.geminiColor(dark: theme.dark), status: model.gemini,
                                     theme: theme, localAccount: model.localAccounts.antigravity.map {
                                         (tr("本机 Antigravity 登录", "Local Antigravity login"), $0)
                                     }, cost: model.geminiCost, primaryIsFiveHour: false) { selectProvider("gemini") }
                    }
                }
                HStack(alignment: .top, spacing: 12) {
                    sessions
                    VStack(spacing: 12) {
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
            .padding(4)
        }
    }

    private var sessions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { select(.sessions) } label: { heading(.sessions) }
            if !model.agentSessionsEnabled {
                Text(tr("会话监控已关闭", "Session monitoring is off"))
                PillButton(title: tr("前往设置", "Open Settings"), icon: "gearshape", theme: theme) {
                    model.onOpenSettings?(.advanced)
                }
            } else if model.agentSessions.isEmpty {
                Text(tr("暂无最近会话", "No recent sessions"))
            } else {
                Text(AgentSessionsCard.subtitle(sessions: model.agentSessions)).font(.caption)
                ForEach(model.agentSessions.prefix(6)) { session in
                    Divider()
                    Button { select(.sessions, sessionID: session.id) } label: {
                        SessionSummaryRow(session: session, theme: theme)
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
            VStack(alignment: .leading, spacing: 10) {
                heading(section)
                if section == .screen {
                    ScreenPreview(image: model.previewImage, theme: theme)
                        .frame(height: 144)
                }
                Text(subtitle).font(.caption).foregroundStyle(theme.textSecondary)
            }
            .padding(16)
            .glassCard(theme)
            .contentShape(Rectangle())
        }
        .buttonStyle(WorkspaceButtonStyle())
    }

    private func heading(_ section: WorkspaceSection) -> some View {
        HStack {
            Label(AppMenu.title(for: section), systemImage: section.symbol)
                .font(.headline).foregroundStyle(theme.textPrimary)
            Spacer()
            Image(systemName: "chevron.right").font(.caption).foregroundStyle(theme.textTertiary)
        }
        .contentShape(Rectangle())
    }
}
