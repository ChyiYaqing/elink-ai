import SwiftUI

struct HistoryWorkspacePage: View {
    @StateObject private var model: HistoryWorkspaceModel
    let theme: PanelTheme
    let localID: String
    let localName: String
    let nodes: [ClusterNodeRecord]
    let destination: HistoryKey?

    init(archive: HistoryArchive, scanner: HistoryScanner?, theme: PanelTheme, localID: String,
         localName: String, nodes: [ClusterNodeRecord], destination: HistoryKey?) {
        _model = StateObject(wrappedValue: HistoryWorkspaceModel(reader: .init(archive: archive),
                                                                scans: scanner?.scanResults,
                                                                selection: destination))
        self.theme = theme
        self.localID = localID
        self.localName = localName
        self.nodes = nodes
        self.destination = destination
    }

    var body: some View {
        HistoryWorkspaceView(model: model, theme: theme, localID: localID, localName: localName, nodes: nodes)
            .onAppear { model.refresh() }
            .onChange(of: destination) { if let key = $0 { model.navigate(to: key) } }
    }
}

struct HistoryWorkspaceView: View {
    @ObservedObject var model: HistoryWorkspaceModel
    let theme: PanelTheme
    let localID: String
    let localName: String
    let nodes: [ClusterNodeRecord]

    var body: some View {
        GeometryReader { bounds in
            HStack(spacing: 0) {
                library.frame(width: 246)
                    .background(theme.sidebarBackground)
                Rectangle().fill(theme.glassBorder).frame(width: 1)
                if let session = model.selectedSession {
                    conversation(session).id(session.key)
                } else if let state = model.emptyState {
                    emptyView(state)
                } else {
                    placeholder("text.bubble", tr("选择一个会话", "Select a conversation"))
                }
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
            .foregroundStyle(theme.textPrimary)
            .tint(theme.segmentedTint)
            .background(theme.backgroundGradient)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .accessibilityIdentifier("history-workspace")
        }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField(tr("搜索对话", "Search conversations"), text: $model.searchText)
                        .textFieldStyle(.plain)
                        .foregroundStyle(theme.textPrimary)
                        .accessibilityLabel(tr("搜索对话", "Search conversations"))
                        .accessibilityIdentifier("history-search")
                    if !model.searchText.isEmpty {
                        Button { model.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(WorkspaceButtonStyle())
                            .accessibilityLabel(tr("清空搜索", "Clear search"))
                    }
                }
                .foregroundStyle(theme.textSecondary)
                .padding(8)
                .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: 7))
                Picker(tr("服务商", "Provider"), selection: $model.filter.provider) {
                    Text(tr("全部服务商", "All providers")).tag(nil as HistoryProvider?)
                    ForEach(providers, id: \.self) { Text(providerName($0)).tag(Optional($0)) }
                }
                .accessibilityLabel(tr("筛选服务商", "Filter by provider"))
                Picker(tr("设备", "Device"), selection: $model.filter.nodeID) {
                    Text(tr("全部设备", "All devices")).tag(nil as String?)
                    ForEach(devices, id: \.self) { Text(deviceName($0)).tag(Optional($0)) }
                }
                .accessibilityLabel(tr("筛选设备", "Filter by device"))
                Picker(tr("项目", "Project"), selection: $model.filter.project) {
                    Text(tr("全部项目", "All projects")).tag(nil as String?)
                    ForEach(projects, id: \.self) { project in
                        Text(project).tag(Optional(project))
                    }
                }
                .accessibilityLabel(tr("筛选项目", "Filter by project"))
            }
            .font(.system(size: 12))
            .padding(12)
            PanelDivider(theme: theme)
            if model.rows.isEmpty {
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        ForEach(model.rows) { row in sessionRow(row) }
                    }
                    .padding(8)
                }
            }
            if model.unimported > 0 {
                PanelDivider(theme: theme)
                Text(tr("\(model.unimported) 个 Codex 会话仅有 .zst，尚未导入",
                        "\(model.unimported) Codex conversations have only .zst logs and were not imported"))
                    .font(.system(size: 10))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private func sessionRow(_ row: HistoryWorkspaceModel.Row) -> some View {
        let selected = row.id == model.selected
        return Button { model.select(row.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.session.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text([providerName(row.id.provider), projectName(row.session.projectDirectory)].joined(separator: " · "))
                    .lineLimit(1)
                Text(deviceName(row.id.nodeID)).lineLimit(1)
                HStack {
                    Text(row.session.updatedAt, format: .dateTime.month(.abbreviated).day().hour().minute())
                    if let count = row.hits {
                        Spacer(minLength: 6)
                        Text(tr("\(count) 条命中", "\(count) matches")).foregroundStyle(theme.statusInfo)
                    }
                }
                if let snippet = row.snippet {
                    highlighted(snippet, keyword: model.keyword)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(2)
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(selected ? theme.selectionForeground : theme.textPrimary)
            .padding(.horizontal, 9).padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .rowHighlight(theme, selected: selected)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("history-session")
    }

    private func conversation(_ session: HistorySession) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(session.title).font(.system(size: 17, weight: .semibold)).lineLimit(2)
                    .foregroundStyle(theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text([providerName(session.key.provider), session.model, session.projectDirectory,
                      deviceName(session.key.nodeID)].compactMap { $0 }.joined(separator: " · "))
                    .lineLimit(2)
                    .help(session.projectDirectory ?? "")
                Text(session.updatedAt, format: .dateTime.year().month().day().hour().minute())
                if let index = model.hitIndex, let count = model.detail?.hitSequences.count {
                    HStack(spacing: 14) {
                        Text(tr("第 \(index + 1) 条，共 \(count) 条", "Match \(index + 1) of \(count)"))
                            .monospacedDigit()
                        jumpButton(-1, symbol: "chevron.up", label: tr("上一条命中", "Previous match"))
                            .disabled(index == 0)
                        jumpButton(1, symbol: "chevron.down", label: tr("下一条命中", "Next match"))
                            .disabled(index + 1 == count)
                    }
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            PanelDivider(theme: theme)
            if model.detailFailed {
                placeholder("exclamationmark.circle", tr("无法读取消息", "Could not load messages"))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(model.detail?.messages ?? []) { row in
                                HistoryMessageRow(row: row, excerpt: model.detail?.excerpts[row.id],
                                                  keyword: model.keyword, active: model.currentHit == row.id,
                                                  providerLabel: providerName(session.key.provider), theme: theme)
                                    .id(row.id)
                            }
                        }
                        .padding(14)
                    }
                    .accessibilityIdentifier("history-messages")
                    .onChange(of: model.jump) { scroll(to: $0, with: proxy) }
                    .onAppear { scroll(to: model.jump, with: proxy) }
                }
                .overlay {
                    if model.detail == nil {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(tr("正在读取消息", "Loading messages"))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func scroll(to jump: HistoryWorkspaceModel.Jump?, with proxy: ScrollViewProxy) {
        guard let jump else { return }
        // 等这一轮布局接收消息标识再滚动，避免查询刚完成时找不到目标。
        DispatchQueue.main.async {
            if model.jump == jump { proxy.scrollTo(jump.sequence, anchor: .top) }
        }
    }

    private func jumpButton(_ offset: Int, symbol: String, label: String) -> some View {
        Button { model.moveHit(by: offset) } label: {
            Image(systemName: symbol).frame(width: 24, height: 24).rowHighlight(theme)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .accessibilityLabel(label)
        .help(label)
    }

    @ViewBuilder
    private func emptyView(_ state: HistoryWorkspaceModel.EmptyState) -> some View {
        switch state {
        case .loading, .firstScan:
            let label = state == .firstScan ? tr("正在首次归档…", "Archiving for the first time…")
                : tr("正在读取历史…", "Loading history…")
            VStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(label).font(.system(size: 12))
            }
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(label)
        case .noSessions: placeholder("tray", tr("暂无历史会话", "No conversations yet"))
        case .noResults:
            placeholder("magnifyingglass", model.keyword.isEmpty
                        ? tr("没有符合筛选条件的会话", "No conversations match these filters")
                        : tr("没有搜索结果", "No search results"))
        case .unavailable: placeholder("exclamationmark.circle", tr("无法读取历史", "Could not load history"))
        }
    }

    private func placeholder(_ icon: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 18)).accessibilityHidden(true)
            Text(text).font(.system(size: 12))
        }
        .foregroundStyle(theme.textSecondary)
        .multilineTextAlignment(.center)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var providers: [HistoryProvider] {
        Set(model.allSessions.map(\.key.provider)).sorted { providerName($0) < providerName($1) }
    }

    private var devices: [String] {
        Set(model.allSessions.map(\.key.nodeID)).sorted { deviceName($0) < deviceName($1) }
    }

    private var projects: [String] { Set(model.allSessions.compactMap(\.projectDirectory)).sorted() }

    private func deviceName(_ id: String) -> String {
        if id == localID { return localName.isEmpty ? tr("本机", "This Mac") : localName }
        return nodes.first { $0.nodeID == id }?.name ?? id
    }

    private func projectName(_ project: String?) -> String {
        project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? tr("未关联项目", "No project")
    }

    private func providerName(_ provider: HistoryProvider) -> String {
        switch provider {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini CLI"
        case .antigravity: return "Antigravity"
        case .grok: return "Grok"
        }
    }

    private func highlighted(_ text: String, keyword: String) -> Text {
        historyHighlighted(text, keyword: keyword, theme: theme)
    }
}

private struct HistoryMessageRow: View {
    let row: HistoryWorkspaceModel.Message
    let excerpt: String?
    let keyword: String
    let active: Bool
    let providerLabel: String
    let theme: PanelTheme
    @State private var expanded = false

    var body: some View {
        let isUser = row.message.role == .user
        let shortened = row.shortened != nil && !expanded
        let text = shortened ? (excerpt ?? row.shortened ?? "") : row.message.text
        VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
            ConversationMessageRow(label: isUser ? tr("你", "You") : providerLabel,
                                   color: isUser ? theme.selectionForeground : theme.statusInfo,
                                   isUser: isUser, theme: theme,
                                   content: historyHighlighted(text, keyword: keyword, theme: theme))
            if row.shortened != nil {
                let label = expanded ? tr("折叠正文", "Collapse message") : tr("展开全文", "Expand full message")
                Button(label) { expanded.toggle() }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(theme.statusInfo)
                    .buttonStyle(WorkspaceButtonStyle())
                    .accessibilityLabel(label)
                    .padding(.horizontal, 10).padding(.bottom, 6)
            }
        }
        .overlay(alignment: .leading) {
            if active {
                Capsule().fill(theme.statusWarning).frame(width: 3).padding(.vertical, 5)
                    .accessibilityHidden(true)
            }
        }
    }
}

private func historyHighlighted(_ text: String, keyword: String, theme: PanelTheme) -> Text {
    guard !keyword.isEmpty else { return Text(text) }
    var result = AttributedString()
    var start = text.startIndex
    while start < text.endIndex,
          let match = text.range(of: keyword, options: [.caseInsensitive, .literal], range: start..<text.endIndex),
          !match.isEmpty {
        result += AttributedString(String(text[start..<match.lowerBound]))
        var highlighted = AttributedString(String(text[match]))
        highlighted.backgroundColor = theme.statusWarning.opacity(0.34)
        result += highlighted
        start = match.upperBound
    }
    result += AttributedString(String(text[start...]))
    return Text(result)
}
