import AppKit
import Combine
import SwiftUI

struct HistoryWorkspacePage: View {
    @StateObject private var model: HistoryWorkspaceModel
    let theme: PanelTheme
    let localID: String
    let localName: String
    let nodes: [ClusterNodeRecord]
    let destination: HistoryKey?
    let chat: HistoryChatCoordinator?
    let windowVisible: Bool

    init(archive: HistoryArchive, scanner: HistoryScanner?, chat: HistoryChatCoordinator?, theme: PanelTheme, localID: String,
         localName: String, nodes: [ClusterNodeRecord], destination: HistoryKey?, windowVisible: Bool = true) {
        _model = StateObject(wrappedValue: HistoryWorkspaceModel(reader: .init(archive: archive),
                                                                scans: scanner?.scanResults,
                                                                selection: destination))
        self.theme = theme
        self.localID = localID
        self.localName = localName
        self.nodes = nodes
        self.destination = destination
        self.chat = chat
        self.windowVisible = windowVisible
    }

    var body: some View {
        HistoryWorkspaceView(model: model, theme: theme, localID: localID, localName: localName, nodes: nodes, chat: chat, windowVisible: windowVisible)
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

    var chat: HistoryChatCoordinator? = nil
    var windowVisible = true
    var showChatPreview = false
    var previewTurn: HistoryChatCoordinator.Turn? = nil
    @State private var observedTurn: HistoryChatCoordinator.Turn?
    @State private var adoptedTurn: UUID?
    @State private var availability: HistoryChatCoordinator.Availability = .checking
    @State private var checkedKey: HistoryKey?
    @State private var prompt = ""
    @State private var scrollPosition = HistoryChatScrollPosition()
    @State private var followFromOffset: CGFloat?
    private struct AvailabilityCheck: Equatable {
        let key: HistoryKey?
        let visible: Bool
    }
    private static let pendingAnchor = "history-chat-pending"

    private var turn: HistoryChatCoordinator.Turn? { showChatPreview ? previewTurn : observedTurn }

    private var changes: AnyPublisher<[HistoryKey: HistoryChatCoordinator.Turn], Never> {
        chat?.updates ?? Empty(completeImmediately: false).eraseToAnyPublisher()
    }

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
        .onReceive(changes) { turns in
            guard let key = model.selected else { return }
            updateTurn(turns[key] ?? turns.values.first { $0.target == key })
        }
        .onChange(of: model.selected) { key in
            prompt = ""
            followFromOffset = nil
            observedTurn = key.flatMap { chat?.turn(for: $0) }
            guard let turn = observedTurn else { return }
            DispatchQueue.main.async {
                if model.selected == key { updateTurn(turn) }
            }
        }
        .task(id: AvailabilityCheck(key: model.selected, visible: windowVisible)) {
            checkedKey = nil
            guard windowVisible, let chat, let key = model.selected else { return }
            while !Task.isCancelled {
                let status = await chat.availability(for: key)
                guard !Task.isCancelled else { return }
                availability = status
                checkedKey = key
                try? await Task.sleep(for: .seconds(10))
            }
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
                filterMenu(tr("服务商", "Provider"), all: tr("全部服务商", "All providers"),
                           choices: providers, selection: $model.filter.provider, title: providerName)
                filterMenu(tr("设备", "Device"), all: tr("全部设备", "All devices"),
                           choices: devices, selection: $model.filter.nodeID, title: deviceName)
                filterMenu(tr("项目", "Project"), all: tr("全部项目", "All projects"),
                           choices: projects, selection: $model.filter.project, title: { projectTitles[$0] ?? $0 },
                           tooltip: { $0 })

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

    private func filterMenu<Value: Hashable>(_ label: String, all: String, choices: [Value],
                                             selection: Binding<Value?>, title: (Value) -> String,
                                             tooltip: (Value) -> String? = { _ in nil }) -> some View {
        let titles = [all] + choices.map(title)
        let tooltips = [nil] + choices.map(tooltip)
        return HStack(spacing: 8) {
            Text(label).frame(width: 56, alignment: .leading)
            GeometryReader { bounds in
                HistoryFilterPopup(label: label, options: [nil] + choices.map(Optional.some),
                                   titles: titles, tooltips: tooltips, selection: selection)
                    .frame(width: bounds.size.width, height: 23)
            }
            .frame(height: 23)
        }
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
                if let origin = session.continuedFrom {
                    let name = model.allSessions.first {
                        $0.key.nodeID == origin.nodeID && $0.key.sessionID == origin.sessionID
                    }?.title ?? origin.sessionID
                    Text(tr("接续自 \(name)", "Continued from \(name)")).lineLimit(1).help(name)
                }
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
                            ForEach(visibleMessages(for: session.key)) { row in
                                HistoryMessageRow(row: row, excerpt: model.detail?.excerpts[row.id],
                                                  keyword: model.keyword, active: model.currentHit == row.id,
                                                  providerLabel: providerName(session.key.provider), theme: theme)
                                    .id(row.id)
                            }
                            if let turn { pendingRows(turn, session: session).id(Self.pendingAnchor) }
                        }
                        .padding(14)
                        .background(HistoryChatScrollProbe(position: scrollPosition))
                    }
                    .accessibilityIdentifier("history-messages")
                    .onChange(of: model.jump) { scroll(to: $0, with: proxy) }
                    .onAppear { scroll(to: model.jump, with: proxy) }
                    .onChange(of: turn?.revision) { _ in scrollToPending(with: proxy) }
                }
                .overlay {
                    if model.detail == nil {
                        ProgressView().controlSize(.small)
                            .accessibilityLabel(tr("正在读取消息", "Loading messages"))
                    }
                }
            }
            if chat != nil || showChatPreview {
                PanelDivider(theme: theme)
                HistoryChatInput(text: $prompt,
                                 availability: showChatPreview ? .ready(resume: true) :
                                    (checkedKey == session.key ? availability : .checking),
                                 turn: turn, theme: theme, send: { send(from: session) },
                                 stop: { chat?.stop(session.key) })
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func visibleMessages(for key: HistoryKey) -> ArraySlice<HistoryWorkspaceModel.Message> {
        let messages = model.detail?.messages ?? []
        // 周期归档可能先看到这一轮仍在生成的正文。发送中的消息只由流式视图显示。
        if let turn, turn.running, turn.target == key, let baseline = turn.baseline {
            return messages.prefix(baseline)
        }
        return messages[...]
    }

    @ViewBuilder
    private func pendingRows(_ turn: HistoryChatCoordinator.Turn, session: HistorySession) -> some View {
        let stored = turn.target == session.key && turn.archiveCount > 0
            && (model.detail?.messages.count ?? 0) >= turn.archiveCount
        let persisted = !turn.running && turn.target == session.key
            ? model.detail?.messages.dropFirst(turn.baseline ?? Int.max) : nil
        let recordedUser = persisted?.contains { $0.message.role == .user } == true
        let recordedAssistant = persisted?.contains { $0.message.role == .assistant } == true
        if (!stored || !turn.archivedUser) && !recordedUser {
            ConversationMessageRow(label: tr("你", "You"), color: theme.selectionForeground, isUser: true,
                                   theme: theme, content: Text(String(turn.prompt.prefix(1_500))), sentAt: turn.sentAt)
        }
        if !turn.answer.isEmpty && (!stored || !turn.archivedAssistant) && !recordedAssistant {
            ConversationMessageRow(label: providerName(turn.target?.provider ?? session.key.provider),
                                   color: theme.statusInfo, isUser: false, theme: theme,
                                   content: Text(turn.answer), sentAt: turn.answerSentAt)
        }
        if turn.running {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(turn.stopping ? tr("正在停止…", "Stopping…") : tr("正在回答…", "Replying…"))
            }
            .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
        }
    }

    private func send(from session: HistorySession) {
        guard let chat, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        func submit(_ directory: URL) {
            guard model.selected == session.key, chat.turn(for: session.key)?.running != true else { return }
            chat.send(prompt, from: session, directory: directory)
            prompt = ""
            model.searchText = ""
        }
        if let directory = chat.workingDirectory(for: session) {
            submit(directory)
        } else {
            let panel = NSOpenPanel()
            panel.title = tr("选择对话的工作目录", "Choose the working directory")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.begin { response in
                if response == .OK, let url = panel.url { submit(url) }
            }
        }
    }

    private func updateTurn(_ turn: HistoryChatCoordinator.Turn?) {
        if observedTurn?.id != turn?.id || observedTurn?.revision != turn?.revision {
            // 发布新正文前读取滚动位置，此时文档高度还对应上一批输出。
            if turn?.running == true, observedTurn?.answer != turn?.answer || observedTurn?.running != turn?.running {
                followFromOffset = scrollPosition.followOffset ?? scrollPosition.stillFollowing(followFromOffset)
            }
            observedTurn = turn
        }
        guard let turn, !turn.running, let session = turn.session, adoptedTurn != turn.id else { return }
        adoptedTurn = turn.id
        if let snapshot = turn.snapshot {
            let follow = scrollPosition.followOffset != nil || scrollPosition.stillFollowing(followFromOffset) != nil
            model.adoptChat(session, detail: snapshot, replacing: turn.source, follow: follow)
            DispatchQueue.main.async { chat?.releaseSnapshot(for: turn) }
        } else if model.selected == turn.source, session.key != turn.source {
            model.searchText = ""
            model.filter = .init()
            model.navigate(to: session.key)
        }
    }

    private func scrollToPending(with proxy: ScrollViewProxy) {
        guard let offset = followFromOffset else { return }
        DispatchQueue.main.async {
            guard followFromOffset == offset else { return }
            followFromOffset = nil
            if turn?.running == true, scrollPosition.stillFollowing(offset) != nil {
                proxy.scrollTo(Self.pendingAnchor, anchor: .bottom)
            }
        }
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

    private var projectTitles: [String: String] {
        let groups = Dictionary(grouping: projects) { URL(fileURLWithPath: $0).lastPathComponent }
        var titles: [String: String] = [:]
        for (name, paths) in groups {
            let parents = paths.map { URL(fileURLWithPath: $0).deletingLastPathComponent() }
            let counts = Dictionary(grouping: parents, by: \.lastPathComponent)
            for (path, parent) in zip(paths, parents) {
                let label = counts[parent.lastPathComponent]?.count == 1 ? parent.lastPathComponent : parent.path
                titles[path] = paths.count > 1 ? "\(name) — \(label)" : name
            }
        }
        return titles
    }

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

private struct HistoryFilterPopup<Value: Hashable>: NSViewRepresentable {
    let label: String
    let options: [Value?]
    let titles: [String]
    let tooltips: [String?]
    @Binding var selection: Value?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.controlSize = .small
        popup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        popup.cell?.lineBreakMode = .byTruncatingTail
        popup.target = context.coordinator
        popup.action = #selector(Coordinator.change(_:))
        return popup
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        proposal.width.map { CGSize(width: $0, height: proposal.height ?? 23) }
    }

    func updateNSView(_ popup: NSPopUpButton, context: Context) {
        popup.setAccessibilityLabel(label)
        context.coordinator.select = { index in
            if options.indices.contains(index) { selection = options[index] }
        }
        if popup.itemTitles != titles {
            popup.removeAllItems()
            for (index, title) in titles.enumerated() {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.tag = index
                popup.menu?.addItem(item)
            }
        }
        for (item, tooltip) in zip(popup.itemArray, tooltips) { item.toolTip = tooltip }
        popup.selectItem(at: options.firstIndex(of: selection) ?? 0)
    }

    final class Coordinator: NSObject {
        var select: ((Int) -> Void)?

        @objc func change(_ button: NSPopUpButton) { select?(button.indexOfSelectedItem) }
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
                                   content: historyHighlighted(text, keyword: keyword, theme: theme),
                                   sentAt: row.message.sentAt)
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


final class HistoryChatScrollPosition {
    weak var probe: NSView?

    private var metrics: (top: CGFloat, bottom: CGFloat)? {
        guard let scroll = probe?.enclosingScrollView, let document = scroll.documentView else { return nil }
        let visible = scroll.documentVisibleRect
        let bounds = document.bounds
        return document.isFlipped ? (visible.minY - bounds.minY, bounds.maxY - visible.maxY)
            : (bounds.maxY - visible.maxY, visible.minY - bounds.minY)
    }

    var followOffset: CGFloat? {
        guard let metrics, Self.shouldFollow(distanceFromBottom: metrics.bottom) else { return nil }
        return metrics.top
    }

    static func shouldFollow(distanceFromBottom: CGFloat) -> Bool { distanceFromBottom <= 12 }

    func stillFollowing(_ previous: CGFloat?) -> CGFloat? {
        guard let previous, let metrics, metrics.top >= previous - 2 else { return nil }
        return previous
    }
}

private struct HistoryChatScrollProbe: NSViewRepresentable {
    let position: HistoryChatScrollPosition

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        position.probe = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { position.probe = view }
}
