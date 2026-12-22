import SwiftUI

struct SessionsWorkspaceView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var windowModel: MainWindowModel
    let theme: PanelTheme
    @State private var liveOnly = false
    @State private var expanded = Set<String>()

    /// 每个会话只归组一次：没有状态记录的会话按时间推测，分别过滤可能在边界上同时落进两组。
    func sections(liveOnly: Bool) -> [(group: SessionGroup, members: [AgentSession])] {
        guard model.agentSessionsEnabled else { return [] }
        let sessions = liveOnly ? model.agentSessions.filter(\.anyLive).map { session in
            var root = session
            root.children = session.children.filter(\.isLive)
            return root
        } : model.agentSessions
        let groups = Dictionary(grouping: sessions, by: \.group)
        return SessionGroup.allCases.compactMap { group in groups[group].map { (group, $0) } }
    }

    func roots(liveOnly: Bool) -> [AgentSession] {
        sections(liveOnly: liveOnly).flatMap(\.members)
    }

    private func session(_ id: String, in roots: [AgentSession]) -> AgentSession? {
        for root in roots {
            if root.id == id { return root }
            if let child = root.children.first(where: { $0.id == id }) { return child }
        }
        return nil
    }

    private func requiresAllSessions(_ destination: WorkspaceDestination) -> Bool {
        guard destination.section == .sessions else { return false }
        if destination.showAllSessions { return true }
        guard let id = destination.sessionID else { return false }
        return session(id, in: roots(liveOnly: true)) == nil && session(id, in: roots(liveOnly: false)) != nil
    }

    private func syncFilter(for destination: WorkspaceDestination) {
        if liveOnly && requiresAllSessions(destination) { liveOnly = false }
    }

    func selectedSession(in roots: [AgentSession]) -> AgentSession? {
        if let id = windowModel.destination.sessionID, let selected = session(id, in: roots) {
            return selected
        }
        if liveOnly, let root = roots.first, !root.isLive {
            return root.children.first(where: \.isLive)
        }
        return roots.first
    }

    func select(_ session: AgentSession) {
        windowModel.navigate(to: WorkspaceDestination(section: .sessions, sessionID: session.id))
    }

    var body: some View {
        let sections = sections(liveOnly: liveOnly)
        let roots = sections.flatMap(\.members)
        let selected = selectedSession(in: roots)
        HStack(spacing: 12) {
            VStack(spacing: 12) {
                Picker(tr("筛选会话", "Filter sessions"), selection: $liveOnly) {
                    Text(tr("全部", "All")).tag(false)
                    Text(tr("在线", "Live")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .disabled(!model.agentSessionsEnabled)
                if !model.agentSessionsEnabled {
                    Text(tr("会话监控已关闭", "Session monitoring is off"))
                    PillButton(title: tr("前往设置", "Open Settings"), icon: "gearshape", theme: theme) {
                        model.onOpenSettings?(.advanced)
                    }
                } else if roots.isEmpty {
                    Text(liveOnly ? tr("暂无在线会话", "No live sessions") : tr("暂无会话", "No sessions yet"))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(sections, id: \.group) { section in
                                Text(verbatim: "\(section.group.title) \(section.members.count)")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(section.group == .needsYou ? theme.statusWarning : theme.textSecondary)
                                    .padding(.horizontal, 8)
                                    .padding(.top, 4)
                                    .accessibilityAddTraits(.isHeader)
                                ForEach(section.members) { root in
                                    group(root, selectedID: selected?.id)
                                }
                            }
                        }
                    }
                }
            }
            .padding(12)
            .frame(width: 260)
            .frame(maxHeight: .infinity, alignment: .top)
            .glassCard(theme)
            if let selected {
                SessionDetailView(session: selected, theme: theme, loadInspection: { target, completion in
                    model.onInspectSession?(target, windowModel.id, completion)
                }, layout: .regular, isVisible: windowModel.isVisible, onBack: {})
                .id(selected.id)
                .glassCard(theme)
            } else {
                Label(tr("选择会话查看详情", "Select a session to see details"), systemImage: "terminal")
                    .foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .glassCard(theme)
            }
        }
        .onAppear { syncFilter(for: windowModel.destination) }
        .onChange(of: windowModel.destination) { syncFilter(for: $0) }
        .onChange(of: liveOnly) { enabled in
            // 手动切回运行中后，同一条弹窗路由也应能再次打开全部会话。
            if enabled && requiresAllSessions(windowModel.destination) {
                windowModel.navigate(to: WorkspaceDestination(section: .sessions))
            }
        }
    }

    private func group(_ root: AgentSession, selectedID: String?) -> some View {
        let open = expanded.contains(root.id) || root.children.contains { $0.id == selectedID }
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                row(root, selectedID: selectedID)
                if !root.children.isEmpty {
                    Button {
                        if open {
                            expanded.remove(root.id)
                            if root.children.contains(where: { $0.id == selectedID }) { select(root) }
                        } else {
                            expanded.insert(root.id)
                        }
                    } label: {
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .frame(width: 20, height: 28)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(tr("子代理", "Subagents"))
                }
            }
            if open {
                ForEach(root.children) { child in
                    row(child, selectedID: selectedID).padding(.leading, 16)
                }
            }
        }
    }

    private func row(_ session: AgentSession, selectedID: String?) -> some View {
        let selected = selectedID == session.id
        return Button { select(session) } label: {
            SessionSummaryRow(session: session, theme: theme)
                .padding(8)
                .rowHighlight(theme, selected: selected)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if !session.isRemote, let path = session.projectDirectory {
                Button(tr("在 Finder 中打开", "Open in Finder")) {
                    NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                }
                Button(tr("复制路径", "Copy Path")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                }
            }
        }
    }
}

struct SessionSummaryRow: View {
    let session: AgentSession
    let theme: PanelTheme
    @AppStorage(MascotProvider.claude.defaultsKey) private var claudeMascot = PixelPet.defaultOption(for: .claude).id
    @AppStorage(MascotProvider.codex.defaultsKey) private var codexMascot = PixelPet.defaultOption(for: .codex).id
    @AppStorage(MascotProvider.gemini.defaultsKey) private var geminiMascot = PixelPet.defaultOption(for: .gemini).id

    private var pet: [String] {
        PixelPetSelection(claude: claudeMascot, codex: codexMascot, gemini: geminiMascot).art(for: session.kind)
    }

    private var modelLabel: String {
        let model = session.kind == .gemini ? StatusService.normalizedGeminiModel(session.model) : session.model
        for prefix in ["gemini-", "claude-"] where model.hasPrefix(prefix) {
            return String(model.dropFirst(prefix.count))
        }
        return model
    }

    static func previewText(for session: AgentSession) -> String {
        let title = CompactPopoverView.sessionTitle(session).trimmingCharacters(in: .whitespacesAndNewlines)
        let request = session.transcript.last { $0.role == .user }?.text ?? ""
        for text in [session.prompt, request, session.snippet] {
            let preview = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !preview.isEmpty && preview != title { return preview }
        }
        return ""
    }

    var body: some View {
        let preview = Self.previewText(for: session)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Circle().fill(session.needsYou ? theme.statusWarning : session.isBusy ? theme.statusInfo : session.isLive ? theme.statusHealthy : theme.textTertiary)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    PixelPetView(art: pet, color: session.kind.accentColor(dark: theme.dark))
                        .frame(width: 14, height: 10)
                        .fixedSize()
                    Text(CompactPopoverView.sessionTitle(session))
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(theme.textPrimary)
                    Spacer(minLength: 0)
                    if session.needsYou {
                        Text(tr("等你", "Needs you"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(theme.statusWarning)
                            .fixedSize()
                    }
                    Text(AgentSessionsCard.relativeTime(session.effectiveActivity))
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(theme.textSecondary)
                        .fixedSize()
                }
                HStack(spacing: 4) {
                    Text(verbatim: session.deviceLabel)
                        .layoutPriority(1)
                        .help(Text(verbatim: session.deviceLabel))
                    if let path = session.projectDirectory {
                        let display = session.isRemote ? path : (path as NSString).abbreviatingWithTildeInPath
                        Text(verbatim: "· " + display).help(Text(verbatim: path))
                    }
                }
                .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
                HStack(spacing: 4) {
                    Text(session.agentName).layoutPriority(1)
                    if !session.model.isEmpty {
                        Text("· " + modelLabel).help(session.model)
                    }
                    if let rate = session.tokensPerSecond {
                        Text(String(format: "· %.0f tok/s", rate)).fixedSize()
                    }
                }
                .font(.system(size: 11)).monospacedDigit().foregroundStyle(theme.textSecondary)
                if !preview.isEmpty {
                    Text(preview)
                        .font(.system(size: 11))
                        .foregroundStyle(theme.textTertiary)
                        .truncationMode(.tail)
                }
            }
            .lineLimit(1)
            .truncationMode(.middle)
        }
        .contentShape(Rectangle())
    }
}
