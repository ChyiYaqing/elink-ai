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
    @State private var filtersOpen = false
    @FocusState private var searchFocused: Bool
    @State private var prompt = ""
    @State private var chatModels: [HistoryChatModel] = []
    @State private var chatModel: String?
    @State private var scrollPosition = HistoryChatScrollPosition()
    @State private var followFromOffset: CGFloat?
    private struct AvailabilityCheck: Equatable {
        let key: HistoryKey?
        let visible: Bool
    }
    private static let pendingAnchor = "history-chat-pending"
    private static let endAnchor = "history-end"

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
        .task(id: AvailabilityCheck(key: model.selected, visible: windowVisible)) { await loadModels() }
    }

    private func loadModels() async {
        chatModels = []
        chatModel = nil
        guard windowVisible, let chat, let provider = model.selected?.provider else { return }
        chatModel = chat.model(for: provider)
        let list = await chat.models(for: provider)
        if !Task.isCancelled { chatModels = list }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(WorkspaceButtonStyle())
                            .keyboardShortcut("f", modifiers: .command)
                            .accessibilityLabel(tr("聚焦搜索框", "Focus conversation search"))
                        TextField(tr("搜索对话", "Search conversations"), text: $model.searchText)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                            .foregroundStyle(theme.textPrimary)
                            .accessibilityLabel(tr("搜索对话", "Search conversations"))
                            .accessibilityIdentifier("history-search")
                        if !model.searchText.isEmpty {
                            Button { model.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(WorkspaceButtonStyle())
                                .accessibilityLabel(tr("清空搜索", "Clear search"))
                        }
                    }
                    .font(.system(size: 13)).foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 7).frame(height: 28)
                    .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: 7))
                    Button { filtersOpen.toggle() } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .foregroundStyle(model.filter.count > 0 ? theme.statusInfo : theme.textPrimary)
                            .frame(width: 28, height: 28)
                            .rowHighlight(theme, selected: model.filter.count > 0)
                            .overlay(alignment: .topTrailing) {
                                if model.filter.count > 0 {
                                    Circle().fill(theme.statusInfo).frame(width: 5, height: 5).padding(4)
                                }
                            }
                    }
                    .buttonStyle(WorkspaceButtonStyle())
                    .accessibilityLabel(tr("筛选", "Filters"))
                    .accessibilityValue(tr("已启用 \(model.filter.count) 项", "\(model.filter.count) active filters"))
                    .accessibilityAddTraits(filtersOpen ? .isSelected : [])
                    .popover(isPresented: $filtersOpen, arrowEdge: .bottom) {
                        HistoryFilterPanel(filter: $model.filter, sessions: model.allSessions, providers: providers,
                                           devices: devices.map {
                                               .init(id: $0, title: deviceName($0),
                                                     suffix: $0 == localID && !localName.isEmpty ? tr("本机", "This Mac") : nil,
                                                     symbol: deviceSymbol($0))
                                           },
                                           projects: HistoryFilterOption.projects(projects),
                                           theme: theme, providerName: providerName, close: { filtersOpen = false })
                    }
                }
                if model.filter.count > 0 { filterChips }
            }
            .padding(10)
            PanelDivider(theme: theme)
            if model.rows.isEmpty {
                if model.emptyState == .noResults && model.filter.count > 0 {
                    VStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 24))
                            .foregroundStyle(theme.textTertiary).accessibilityHidden(true)
                        Text(tr("无匹配对话", "No matching conversations")).font(.system(size: 13, weight: .medium))
                        Button(tr("清除筛选", "Clear filters")) { model.filter = .init() }.controlSize(.small)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Spacer(minLength: 0)
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        let multipleDevices = devices.count > 1
                        ForEach(model.rows) { row in sessionRow(row, multipleDevices: multipleDevices) }
                    }
                    .padding(8)
                }
            }
            if model.countText != nil || model.unimported > 0 {
                PanelDivider(theme: theme)
                VStack(alignment: .leading, spacing: 4) {
                    if let count = model.countText { Text(count).monospacedDigit() }
                    if model.unimported > 0 {
                        Text(tr("\(model.unimported) 个 Codex 会话仅有 .zst，尚未导入",
                                "\(model.unimported) Codex conversations have only .zst logs and were not imported"))
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        .frame(maxHeight: .infinity)
    }

    private var filterChips: some View {
        HistoryChipLayout {
            if let provider = model.filter.provider {
                chip(providerName(provider), width: 92) { model.filter.provider = nil }
            }
            if let node = model.filter.nodeID {
                chip(deviceName(node), width: 85) { model.filter.nodeID = nil }
            }
            if let project = model.filter.project {
                chip(projectName(project), width: 140) { model.filter.project = nil }.help(project)
            }
            if model.filter.count >= 2 { resetChips }
        }
    }

    private var resetChips: some View {
        Button(tr("清除", "Clear")) { model.filter = .init() }
            .buttonStyle(WorkspaceButtonStyle()).font(.system(size: 11)).foregroundStyle(theme.textSecondary)
            .accessibilityLabel(tr("清除筛选", "Clear filters"))
    }

    private func chip(_ title: String, width: CGFloat, remove: @escaping () -> Void) -> some View {
        Button(action: remove) {
            HStack(spacing: 3) {
                Text(title).lineLimit(1)
                Image(systemName: "xmark").font(.system(size: 11, weight: .semibold)).frame(minWidth: 12)
            }
            .font(.system(size: 11, weight: .medium)).padding(.horizontal, 7)
            .frame(maxWidth: width).frame(height: 22)
            .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(WorkspaceButtonStyle()).foregroundStyle(theme.textPrimary)
        .accessibilityLabel(tr("移除 \(title) 筛选", "Remove \(title) filter"))
    }

    private func sessionRow(_ row: HistoryWorkspaceModel.Row, multipleDevices: Bool) -> some View {
        let selected = row.id == model.selected
        return Button { model.select(row.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(providerName(row.id.provider)).lineLimit(1)
                    Spacer(minLength: 0)
                    if multipleDevices { deviceTag(row.id.nodeID).frame(maxWidth: 120, alignment: .trailing).layoutPriority(1) }
                }
                Text(model.title(for: row.session)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(selected && !theme.dark ? theme.statusInfo : theme.textPrimary)
                if let snippet = row.snippet {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        highlighted(snippet, keyword: model.keyword).lineLimit(2)
                        if let count = row.hits {
                            Spacer(minLength: 0)
                            Text(tr("\(count) 匹配", "\(count) matches")).foregroundStyle(theme.statusInfo).fixedSize()
                        }
                    }
                }
                PanelDivider(theme: theme)
                HStack(spacing: 8) {
                    Text(projectName(row.session.projectDirectory)).lineLimit(1)
                    Spacer(minLength: 0)
                    Text(listDate(row.session.updatedAt)).monospacedDigit().fixedSize()
                }
                .foregroundStyle(theme.textTertiary)
            }
            .font(.system(size: 11))
            .foregroundStyle(theme.textSecondary)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listCard(theme, selected: selected)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("history-session")
    }

    private func listDate(_ date: Date) -> String {
        let calendar = Calendar.current
        let locale = Locale(identifier: tr("zh_CN", "en_US"))
        if calendar.isDateInToday(date) { return date.formatted(.dateTime.locale(locale).hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
        let format = Date.FormatStyle(locale: locale)
        if calendar.isDate(date, equalTo: Date(), toGranularity: .year) {
            return format.month(AppLanguage.resolved == .chinese ? .twoDigits : .abbreviated).day().format(date)
        }
        return format.year().month(.twoDigits).day().format(date)
    }

    private func conversation(_ session: HistorySession) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.title(for: session)).font(.system(size: 17, weight: .semibold)).lineLimit(2)
                    .foregroundStyle(theme.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                Text([providerName(session.key.provider), session.model, session.projectDirectory]
                    .compactMap { $0 }.joined(separator: " · "))
                    .lineLimit(2)
                    .help(session.projectDirectory ?? "")
                HStack(spacing: 8) {
                    deviceTag(session.key.nodeID)
                    Text(session.updatedAt, format: .dateTime.year().month().day().hour().minute())
                }
                if let origin = session.continuedFrom {
                    let name = model.allSessions.first {
                        $0.key.nodeID == origin.nodeID && $0.key.sessionID == origin.sessionID
                    }.map(model.title) ?? origin.sessionID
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
                        LazyVStack(spacing: 12) {
                            ForEach(visibleMessages(for: session.key)) { row in
                                HistoryMessageRow(row: row, excerpt: model.detail?.excerpts[row.id],
                                                  keyword: model.keyword, active: model.currentHit == row.id,
                                                  provider: session.key.provider,
                                                  providerLabel: providerName(session.key.provider), theme: theme,
                                                  scrollPosition: scrollPosition)
                                    .id(row.id)
                                    .onAppear { scrollPosition.builtRows.insert(row.id) }
                                    .onDisappear { scrollPosition.builtRows.remove(row.id) }
                            }
                            if let turn { pendingRows(turn, session: session).id(Self.pendingAnchor) }
                            Color.clear.frame(height: 1).id(Self.endAnchor)
                        }
                        .padding(14)
                        .background(HistoryChatScrollProbe(position: scrollPosition))
                    }
                    .accessibilityIdentifier("history-messages")
                    // 用户自己一滚动，正在进行的跳转就停手
                    .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) {
                        if scrollPosition.owns($0) { scrollPosition.cancelReveal() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification)) {
                        if scrollPosition.owns($0) { scrollPosition.cancelReveal() }
                    }
                    .onDisappear { scrollPosition.cancelReveal() }
                    // 搜索词一改，还在找命中行的跳转就停，不等搜索结果回来
                    .onChange(of: model.searchText) { text in
                        // 只多了首尾空格，搜的还是同一个词
                        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != model.keyword else { return }
                        if model.jump?.toEnd != true { scrollPosition.cancelReveal() }
                    }
                    .onChange(of: model.jump) { scroll(to: $0, with: proxy) }
                    .onAppear {
                        scrollPosition.scrollTo = { proxy.scrollTo($0, anchor: $1) }
                        scroll(to: model.jump, with: proxy)
                    }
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
                HistoryChatInput(text: $prompt,
                                 availability: showChatPreview ? .ready(resume: true) :
                                    (checkedKey == session.key ? availability : .checking),
                                 turn: turn, provider: providerName(session.key.provider),
                                 models: chatModels, model: chatModel, theme: theme,
                                 chooseModel: {
                                     chat?.chooseModel($0, for: session.key.provider)
                                     chatModel = $0
                                 },
                                 send: { send(from: session) },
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
            ConversationMessageRow(label: tr("你", "You"), color: theme.textPrimary, isUser: true,
                                   theme: theme, content: Text(String(turn.prompt.prefix(1_500))), sentAt: turn.sentAt)
        }
        if !turn.answer.isEmpty && (!stored || !turn.archivedAssistant) && !recordedAssistant {
            let provider = turn.target?.provider ?? session.key.provider
            HistoryMarkdownMessage(provider: provider, label: providerName(provider),
                                   sentAt: turn.answerSentAt, bodyText: turn.answer, keyword: "", theme: theme)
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
        // 换会话时 jump 会先清空，旧的跳转也要停
        let request = scrollPosition.cancelReveal()
        guard let jump else { return }
        // 等这一轮布局接收消息标识再滚动，避免查询刚完成时找不到目标。
        DispatchQueue.main.async {
            guard model.jump == jump, scrollPosition.revealRequest == request else { return }
            if jump.toEnd { proxy.scrollTo(Self.endAnchor, anchor: .bottom) }
            else {
                // 仍在生成的回答还没有自己的一行，没有地方可跳
                let rows = model.selected.map { visibleMessages(for: $0).map(\.id) } ?? []
                guard rows.contains(jump.sequence) else { return }
                proxy.scrollTo(jump.sequence, anchor: .top)
                // 跳转前可能已经展开过，折叠和展开的锚点都认
                scrollPosition.reveal(jump.sequence, in: rows)
            }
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

    private var projects: [String] { HistoryFilterOption.recentProjectPaths(model.allSessions) }

    private func deviceName(_ id: String) -> String {
        if id == localID { return localName.isEmpty ? tr("本机", "This Mac") : localName }
        return nodes.first { $0.nodeID == id }?.name ?? model.deviceNames[id] ?? id
    }

    private func deviceSymbol(_ id: String) -> String { Self.deviceSymbol(name: deviceName(id), local: id == localID) }

    /// 同步数据里没有机型，只能看名称。名称看不出来时，本机按笔记本、其他设备按台式机显示。
    static func deviceSymbol(name: String, local: Bool) -> String {
        if name.localizedCaseInsensitiveContains("MacBook") { return "laptopcomputer" }
        let desktop = ["iMac", "Mac mini", "Mac Studio", "Mac Pro"].contains { name.localizedCaseInsensitiveContains($0) }
        return local && !desktop ? "laptopcomputer" : "desktopcomputer"
    }

    private func deviceTag(_ id: String) -> some View {
        let name = deviceName(id)
        return HStack(spacing: 3) {
            Image(systemName: deviceSymbol(id)).font(.system(size: 11))
            Text(name).font(.system(size: 11, weight: .medium)).lineLimit(1)
        }
        .foregroundStyle(id == localID ? theme.textSecondary : theme.statusInfo)
        .padding(.horizontal, 6).padding(.vertical, 2)
        .background((id == localID ? theme.textSecondary : theme.statusInfo).opacity(theme.dark ? 0.18 : 0.10), in: Capsule())
        .help(name)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("设备：\(name)", "Device: \(name)"))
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
    let provider: HistoryProvider
    let providerLabel: String
    let theme: PanelTheme
    /// 不能改成闭包：闭包没法比较，改窗口宽度时每条消息都会重新高亮、重新排版，长消息会很卡。
    let scrollPosition: HistoryChatScrollPosition
    @State private var expanded = false

    static func hitID(_ sequence: Int, expanded: Bool) -> String { "\(sequence)-\(expanded)" }

    var body: some View {
        let hitID = active ? Self.hitID(row.id, expanded: expanded) : nil
        let isUser = row.message.role == .user
        let shortened = row.shortened != nil && !expanded
        let text = shortened ? (excerpt ?? row.shortened ?? "") : row.message.text
        VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
            if isUser {
                ConversationMessageRow(label: tr("你", "You"), color: theme.textPrimary,
                                       isUser: true, theme: theme, content: historyHighlighted(text, keyword: keyword, theme: theme),
                                       sentAt: row.message.sentAt,
                                       hit: keyword.isEmpty ? nil : hitID.map { HistoryHitMarker(id: $0, text: AttributedString(text), keyword: keyword) })
            } else {
                HistoryMarkdownMessage(provider: provider, label: providerLabel, sentAt: row.message.sentAt,
                                       bodyText: row.message.text, keyword: keyword, theme: theme, collapsed: shortened, hitID: hitID)
            }
            if row.shortened != nil {
                let label = expanded ? tr("折叠正文", "Collapse message") : tr("展开全文", "Expand full message")
                Button(label) {
                    expanded.toggle()
                    if expanded, active { scrollPosition.reveal(row.id, in: [], expanded: true) }
                }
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

    /// 列表当前已经生成的消息。
    var builtRows: Set<Int> = []
    var scrollTo: (Int, UnitPoint) -> Void = { _, _ in }
    private(set) var revealRequest = 0

    @discardableResult
    func cancelReveal() -> Int {
        revealRequest += 1
        return revealRequest
    }

    /// 列表本身，或列表里横向滚动的代码块、表格。
    func owns(_ notification: Notification) -> Bool {
        guard let scroll = probe?.enclosingScrollView, let view = notification.object as? NSView else { return false }
        return view.isDescendant(of: scroll)
    }

    /// 滚到消息里命中的那一行。新的请求会取代旧的；最多等约 2 秒。
    func reveal(_ sequence: Int, in rows: [Int], expanded: Bool? = nil) {
        revealRequest += 1
        let ids = [false, true].filter { expanded == nil || expanded == $0 }
            .map { HistoryMessageRow.hitID(sequence, expanded: $0) }
        attempt(sequence, ids, rows, request: revealRequest, remaining: 50)
    }

    private func attempt(_ sequence: Int, _ ids: [String], _ rows: [Int], request: Int, remaining: Int) {
        guard remaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
            guard let self, request == self.revealRequest else { return }
            // 列表自己还没做完的滚动会把位置拉回去，所以要确认一次不再需要移动才算完
            if let hit = self.hitProbe(ids) {
                if hit.reveal() { self.attempt(sequence, ids, [], request: request, remaining: min(remaining - 1, 5)) }
                return
            }
            // 消息长短悬殊时，懒加载列表会按估计的高度停在别的消息上，再滚一次也一样。
            // 紧挨着已生成消息的那一条位置是准的，所以每次往目标挪一条，直到目标出现。
            if !self.builtRows.contains(sequence) {
                if let above = self.builtRows.filter({ $0 < sequence }).max() {
                    if let next = rows.first(where: { $0 > above }) { self.scrollTo(next, .top) }
                } else if let below = self.builtRows.min(), let next = rows.last(where: { $0 < below }) { self.scrollTo(next, .top) }
            }
            // 目标出现过就不再挪，免得用户自己滚走后又被拉回来
            self.attempt(sequence, ids, self.builtRows.contains(sequence) ? [] : rows, request: request, remaining: remaining - 1)
        }
    }

    private func hitProbe(_ ids: [String]) -> HistoryHitProbeView? {
        func find(_ view: NSView) -> HistoryHitProbeView? {
            if let hit = view as? HistoryHitProbeView, ids.contains(hit.id) { return hit }
            for child in view.subviews { if let hit = find(child) { return hit } }
            return nil
        }
        return (probe?.enclosingScrollView?.documentView).flatMap(find)
    }

    var top: CGFloat? { probe?.enclosingScrollView?.documentVisibleRect.minY }

    func scroll(toTop top: CGFloat) {
        guard let scroll = probe?.enclosingScrollView else { return }
        scroll.contentView.scroll(to: NSPoint(x: 0, y: top))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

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

struct HistoryChatScrollProbe: NSViewRepresentable {
    let position: HistoryChatScrollPosition

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        position.probe = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) { position.probe = view }
}
