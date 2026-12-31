import Combine
import SwiftUI

/// 把历史归档接到页面上。页面打开期间一直沿用同一份搜索和选中状态。
struct SessionsWorkspacePage: View {
    @StateObject private var history: HistoryWorkspaceModel
    let model: PanelModel
    @ObservedObject var windowModel: MainWindowModel
    let theme: PanelTheme
    let localID: String
    let localName: String
    let nodes: [ClusterNodeRecord]
    let chat: HistoryChatCoordinator?

    init(model: PanelModel, windowModel: MainWindowModel, archive: HistoryArchive, scanner: HistoryScanner?,
         chat: HistoryChatCoordinator?, theme: PanelTheme, localID: String, localName: String, nodes: [ClusterNodeRecord]) {
        _history = StateObject(wrappedValue: HistoryWorkspaceModel(reader: .init(archive: archive),
                                                                  scans: scanner?.scanResults))
        self.model = model
        self.windowModel = windowModel
        self.chat = chat
        self.theme = theme
        self.localID = localID
        self.localName = localName
        self.nodes = nodes
    }

    var body: some View {
        SessionsWorkspaceView(model: model, windowModel: windowModel, history: history, theme: theme, localID: localID,
                              localName: localName, nodes: nodes, chat: chat)
            .onAppear { history.refresh() }
    }
}

/// 左侧是正在进行、刚结束和已保存的全部会话，右侧是选中会话的实时过程或对话。
struct SessionsWorkspaceView: View {
    @ObservedObject var model: PanelModel
    @ObservedObject var windowModel: MainWindowModel
    @ObservedObject var history: HistoryWorkspaceModel
    let theme: PanelTheme
    let localID: String
    let localName: String
    let nodes: [ClusterNodeRecord]
    var chat: HistoryChatCoordinator? = nil
    var showChatPreview = false
    var previewTurn: HistoryChatCoordinator.Turn? = nil
    @State private var liveOnly = false
    @State private var expanded = Set<String>()
    @State private var filtersOpen = false
    @FocusState private var searchFocused: Bool
    // 以下由 HistoryWorkspaceView.swift 里的对话部分使用
    @State var observedTurn: HistoryChatCoordinator.Turn?
    @State var adoptedTurn: UUID?
    @State var availability: HistoryChatCoordinator.Availability = .checking
    @State var checkedKey: HistoryKey?
    @State var prompt = ""
    @State var chatModels: [HistoryChatModel] = []
    @State var chatModel: String?
    @State var scrollPosition = HistoryChatScrollPosition()
    @State var followFromOffset: CGFloat?
    static let pendingAnchor = "history-chat-pending"
    static let endAnchor = "history-end"

    private struct AvailabilityCheck: Equatable {
        let key: HistoryKey?
        let visible: Bool
    }

    /// 要打开的对话。`listed` 变化时重试：它可能还没读进来。
    private struct ConversationRequest: Equatable {
        let key: HistoryKey?
        let listed: Bool
    }

    struct Current {
        /// 选中的近期会话
        var session: AgentSession?
        /// 选中会话的已保存对话
        var key: HistoryKey?
        /// 右侧显示对话，而不是实时过程
        var showsConversation = false
    }

    var windowVisible: Bool { windowModel.isVisible }
    var turn: HistoryChatCoordinator.Turn? { showChatPreview ? previewTurn : observedTurn }
    var shownKey: HistoryKey? { current.showsConversation ? history.selected : nil }

    private var changes: AnyPublisher<[HistoryKey: HistoryChatCoordinator.Turn], Never> {
        chat?.updates ?? Empty(completeImmediately: false).eraseToAnyPublisher()
    }

    /// 每个会话只归组一次：没有状态记录的会话按时间推测，分别过滤可能在边界上同时落进两组。
    private func sections(_ recent: [SessionLibrary.Recent]) -> [(group: SessionGroup, members: [SessionLibrary.Recent])] {
        let groups = Dictionary(grouping: recent, by: \.session.group)
        return SessionGroup.allCases.compactMap { group in groups[group].map { (group, $0) } }
    }

    func roots(liveOnly: Bool) -> [AgentSession] {
        guard model.agentSessionsEnabled else { return [] }
        let sessions = liveOnly ? model.agentSessions.filter(\.anyLive).map { session in
            var root = session
            root.children = session.children.filter(\.isLive)
            return root
        } : model.agentSessions
        let groups = Dictionary(grouping: sessions, by: \.group)
        return SessionGroup.allCases.flatMap { groups[$0] ?? [] }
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
        if destination.sessionID == nil, let key = destination.historyKey {
            return recent(for: key, in: roots(liveOnly: true)) == nil
        }
        guard let id = destination.sessionID else { return false }
        return session(id, in: roots(liveOnly: true)) == nil && session(id, in: roots(liveOnly: false)) != nil
    }

    private func syncFilter(for destination: WorkspaceDestination) {
        if liveOnly && requiresAllSessions(destination) { liveOnly = false }
    }

    private func recent(for key: HistoryKey, in roots: [AgentSession]) -> AgentSession? {
        roots.flatMap { [$0] + $0.children }.first { $0.historyKey(localID: localID) == key }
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
        windowModel.navigate(to: WorkspaceDestination(section: .sessions, sessionID: session.id,
                                                      historyKey: session.historyKey(localID: localID)))
    }

    /// 打开一段已保存的对话
    private func open(_ key: HistoryKey) {
        windowModel.navigate(to: WorkspaceDestination(section: .sessions, historyKey: key))
        history.select(key)
    }

    var current: Current {
        let roots = roots(liveOnly: liveOnly)
        return current(roots: roots, library: history.library(recent: roots, localID: localID))
    }

    /// 选中项全部由路由决定：有 `sessionID` 看实时过程，只有 `historyKey` 看对话，都没有就选第一个近期会话。
    /// 近期会话过期后 `sessionID` 找不到了，同一路由里的 `historyKey` 接着显示它的对话。
    private func current(roots: [AgentSession], library: @autoclosure () -> SessionLibrary) -> Current {
        let destination = windowModel.destination
        var selected = destination.sessionID.flatMap { session($0, in: roots) }
        if selected == nil {
            if let key = destination.historyKey { selected = recent(for: key, in: roots) }
            else { selected = selectedSession(in: library().recent.map(\.session)) }
        }
        guard let selected else {
            return Current(key: destination.historyKey, showsConversation: destination.historyKey != nil)
        }
        let key = selected.historyKey(localID: localID).flatMap { key in
            history.allSessions.contains { $0.key == key } ? key : nil
        }
        return Current(session: selected, key: key,
                       showsConversation: key != nil && destination.sessionID == nil && destination.historyKey != nil)
    }

    var body: some View {
        let roots = roots(liveOnly: liveOnly)
        let library = history.library(recent: roots, localID: localID)
        let current = current(roots: roots, library: library)
        let shown = current.showsConversation ? history.selected : nil
        // 长设备名、长路径不能把页面撑宽
        GeometryReader { bounds in
            HStack(spacing: 12) {
                list(library, current)
                    .frame(width: 260)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .listSurface(theme)
                detail(current)
                    .glassCard(theme)
            }
            .frame(width: bounds.size.width, height: bounds.size.height)
        }
        .foregroundStyle(theme.textPrimary)
        .tint(theme.segmentedTint)
        .accessibilityIdentifier("history-workspace")
        .onAppear {
            syncFilter(for: windowModel.destination)
            fillKey(missingKey(for: current.session))
            showConversation(current)
        }
        .onChange(of: windowModel.destination) { syncFilter(for: $0) }
        .onChange(of: liveOnly) { enabled in
            // 手动切回运行中后，同一条弹窗路由也应能再次打开全部会话。
            if enabled && requiresAllSessions(windowModel.destination) {
                windowModel.navigate(to: WorkspaceDestination(section: .sessions))
            }
        }
        .onChange(of: missingKey(for: current.session), perform: fillKey)
        .onChange(of: ConversationRequest(key: current.showsConversation ? current.key : nil,
                                          listed: history.allSessions.contains { $0.key == current.key })) { _ in
            showConversation(self.current)
        }
        .onReceive(changes) { turns in
            guard let key = shownKey else { return }
            updateTurn(turns[key] ?? turns.values.first { $0.target == key })
        }
        .onChange(of: history.selected) { key in
            prompt = ""
            followFromOffset = nil
            // 在这里接着聊别的设备的对话，会在本机生成一个新会话
            let current = self.current
            if current.showsConversation, let key, key != current.key {
                windowModel.navigate(to: WorkspaceDestination(section: .sessions, historyKey: key))
            }
        }
        .onChange(of: shown) { key in
            observedTurn = key.flatMap { chat?.turn(for: $0) }
            guard let turn = observedTurn else { return }
            DispatchQueue.main.async {
                if shownKey == key { updateTurn(turn) }
            }
        }
        .task(id: AvailabilityCheck(key: shown, visible: windowVisible)) {
            checkedKey = nil
            guard windowVisible, let chat, let key = shownKey else { return }
            while !Task.isCancelled {
                let status = await chat.availability(for: key)
                guard !Task.isCancelled else { return }
                availability = status
                checkedKey = key
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .task(id: AvailabilityCheck(key: shown, visible: windowVisible)) { await loadModels() }
    }

    /// 从总览或弹窗进来的路由只有会话 ID，补上对话标识，会话过期后才能接着显示
    private func missingKey(for session: AgentSession?) -> HistoryKey? {
        guard let session, session.id == windowModel.destination.sessionID,
              let key = session.historyKey(localID: localID), key != windowModel.destination.historyKey else { return nil }
        return key
    }

    private func fillKey(_ key: HistoryKey?) {
        if let key { windowModel.destination.historyKey = key }
    }

    private func showConversation(_ current: Current) {
        guard current.showsConversation, let key = current.key, history.selected != key else { return }
        history.navigate(to: key)
    }

    // MARK: - 右侧

    @ViewBuilder
    private func detail(_ current: Current) -> some View {
        VStack(spacing: 0) {
            if let session = current.session, let key = current.key {
                Picker(tr("显示内容", "Show"), selection: Binding(
                    get: { current.showsConversation },
                    set: { if $0 { open(key) } else { select(session) } }
                )) {
                    Text(tr("实时过程", "Activity")).tag(false)
                    Text(tr("对话", "Conversation")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .accessibilityIdentifier("session-content")
                PanelDivider(theme: theme)
            }
            if current.showsConversation {
                if let session = history.selectedSession {
                    conversation(session).id(session.key)
                } else if let state = history.emptyState {
                    emptyView(state)
                } else {
                    placeholder("text.bubble", tr("选择一个会话", "Select a conversation"))
                }
            } else if let session = current.session {
                SessionDetailView(session: session, theme: theme, loadInspection: { target, completion in
                    model.onInspectSession?(target, windowModel.id, completion)
                }, layout: .regular, isVisible: windowModel.isVisible, onBack: {})
                .id(session.id)
            } else if !liveOnly, let state = history.emptyState {
                emptyView(state)
            } else {
                placeholder("terminal", tr("选择会话查看详情", "Select a session to see details"))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 左侧

    private func list(_ library: SessionLibrary, _ current: Current) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    HStack(spacing: 6) {
                        Button { searchFocused = true } label: { Image(systemName: "magnifyingglass") }
                            .buttonStyle(WorkspaceButtonStyle())
                            .keyboardShortcut("f", modifiers: .command)
                            .accessibilityLabel(tr("聚焦搜索框", "Focus conversation search"))
                        TextField(tr("搜索对话", "Search conversations"), text: $history.searchText)
                            .textFieldStyle(.plain)
                            .focused($searchFocused)
                            .foregroundStyle(theme.textPrimary)
                            .accessibilityLabel(tr("搜索对话", "Search conversations"))
                            .accessibilityIdentifier("history-search")
                        if !history.searchText.isEmpty {
                            Button { history.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(WorkspaceButtonStyle())
                                .accessibilityLabel(tr("清空搜索", "Clear search"))
                        }
                    }
                    .font(.system(size: 13)).foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 7).frame(height: 28)
                    .background(theme.selectionFill, in: RoundedRectangle(cornerRadius: 7))
                    Button { filtersOpen.toggle() } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .foregroundStyle(history.filter.count > 0 ? theme.statusInfo : theme.textPrimary)
                            .frame(width: 28, height: 28)
                            .rowHighlight(theme, selected: history.filter.count > 0)
                            .overlay(alignment: .topTrailing) {
                                if history.filter.count > 0 {
                                    Circle().fill(theme.statusInfo).frame(width: 5, height: 5).padding(4)
                                }
                            }
                    }
                    .buttonStyle(WorkspaceButtonStyle())
                    .accessibilityLabel(tr("筛选", "Filters"))
                    .accessibilityValue(tr("已启用 \(history.filter.count) 项", "\(history.filter.count) active filters"))
                    .accessibilityAddTraits(filtersOpen ? .isSelected : [])
                    .popover(isPresented: $filtersOpen, arrowEdge: .bottom) {
                        HistoryFilterPanel(filter: $history.filter, sessions: library.all, providers: providers(library.all),
                                           devices: devices(library.all).map {
                                               .init(id: $0, title: deviceName($0),
                                                     suffix: $0 == localID && !localName.isEmpty ? tr("本机", "This Mac") : nil,
                                                     symbol: deviceSymbol($0))
                                           },
                                           projects: HistoryFilterOption.projects(HistoryFilterOption.recentProjectPaths(library.all)),
                                           theme: theme, providerName: providerName, close: { filtersOpen = false })
                    }
                }
                if history.filter.count > 0 { filterChips }
                Picker(tr("筛选会话", "Filter sessions"), selection: $liveOnly) {
                    Text(tr("全部", "All")).tag(false)
                    Text(tr("在线", "Live")).tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .disabled(!model.agentSessionsEnabled)
            }
            .padding(12)
            PanelDivider(theme: theme)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    if !model.agentSessionsEnabled { monitoringOff }
                    ForEach(sections(library.recent), id: \.group) { section in
                        header(section.group.title, section.members.count,
                               color: section.group == .needsYou ? theme.statusWarning : theme.textSecondary)
                        ForEach(section.members) { recent in
                            group(recent, selectedID: current.session?.id)
                        }
                    }
                    if !liveOnly {
                        if !library.history.isEmpty {
                            header(tr("历史", "History"), library.history.count, color: theme.textSecondary)
                            let multipleDevices = devices(library.all).count > 1
                            ForEach(library.history) { row in
                                historyRow(row, selected: current.session == nil && row.id == history.selected,
                                           multipleDevices: multipleDevices)
                            }
                        }
                        listStatus(library)
                    } else if library.recent.isEmpty {
                        note(tr("暂无在线会话", "No live sessions"))
                    }
                }
                .padding(12)
            }
            let count = liveOnly ? nil : history.countText(library)
            if count != nil || history.unimported > 0 {
                PanelDivider(theme: theme)
                VStack(alignment: .leading, spacing: 4) {
                    if let count { Text(count).monospacedDigit() }
                    if history.unimported > 0 {
                        Text(tr("\(history.unimported) 个 Codex 会话仅有 .zst，尚未导入",
                                "\(history.unimported) Codex conversations have only .zst logs and were not imported"))
                    }
                }
                .font(.system(size: 11))
                .foregroundStyle(theme.textSecondary)
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private func header(_ title: String, _ count: Int, color: Color) -> some View {
        Text(verbatim: "\(title) \(count)")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 4)
            .padding(.top, 4)
            .accessibilityAddTraits(.isHeader)
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 12)
    }

    private var monitoringOff: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("会话监控已关闭", "Session monitoring is off")).font(.system(size: 12))
                .foregroundStyle(theme.textSecondary)
            PillButton(title: tr("前往设置", "Open Settings"), icon: "gearshape", theme: theme) {
                model.onOpenSettings?(.advanced)
            }
        }
        .padding(4)
    }

    /// 历史读不出来或没有结果时的说明。近期会话照常显示在上面。
    @ViewBuilder
    private func listStatus(_ library: SessionLibrary) -> some View {
        switch history.emptyState {
        case .firstScan: note(tr("正在首次归档…", "Archiving for the first time…"))
        case .unavailable: note(tr("无法读取历史", "Could not load history"))
        case .noSessions, .noResults:
            if library.recent.isEmpty, library.history.isEmpty {
                if history.filter.count > 0 {
                    VStack(spacing: 8) {
                        Image(systemName: "line.3.horizontal.decrease.circle").font(.system(size: 24))
                            .foregroundStyle(theme.textTertiary).accessibilityHidden(true)
                        Text(tr("无匹配对话", "No matching conversations")).font(.system(size: 13, weight: .medium))
                        Button(tr("清除筛选", "Clear filters")) { history.filter = .init() }.controlSize(.small)
                    }
                    .frame(maxWidth: .infinity).padding(.vertical, 24)
                } else {
                    note(history.keyword.isEmpty ? tr("暂无会话", "No sessions yet") : tr("没有搜索结果", "No search results"))
                }
            }
        case .loading, nil: EmptyView()
        }
    }

    private var filterChips: some View {
        HistoryChipLayout {
            if let provider = history.filter.provider {
                chip(providerName(provider), width: 92) { history.filter.provider = nil }
            }
            if let node = history.filter.nodeID {
                chip(deviceName(node), width: 85) { history.filter.nodeID = nil }
            }
            if let project = history.filter.project {
                chip(projectName(project), width: 140) { history.filter.project = nil }.help(project)
            }
            if history.filter.count >= 2 { resetChips }
        }
    }

    private var resetChips: some View {
        Button(tr("清除", "Clear")) { history.filter = .init() }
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

    @ViewBuilder
    private func hitSnippet(_ row: HistoryWorkspaceModel.Row) -> some View {
        if let snippet = row.snippet {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                highlighted(snippet, keyword: history.keyword).lineLimit(2)
                if let count = row.hits {
                    Spacer(minLength: 0)
                    Text(tr("\(count) 匹配", "\(count) matches")).foregroundStyle(theme.statusInfo).fixedSize()
                }
            }
        }
    }

    private func historyRow(_ row: HistoryWorkspaceModel.Row, selected: Bool, multipleDevices: Bool) -> some View {
        Button { open(row.id) } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(providerName(row.id.provider)).lineLimit(1)
                    Spacer(minLength: 0)
                    if multipleDevices { deviceTag(row.id.nodeID).frame(maxWidth: 120, alignment: .trailing).layoutPriority(1) }
                }
                Text(history.title(for: row.session)).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    .foregroundStyle(selected && !theme.dark ? theme.statusInfo : theme.textPrimary)
                hitSnippet(row)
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

    private func group(_ recent: SessionLibrary.Recent, selectedID: String?) -> some View {
        let root = recent.session
        let open = recent.childMatched || expanded.contains(root.id) || root.children.contains { $0.id == selectedID }
        return VStack(alignment: .leading, spacing: 4) {
            row(root, hit: recent.hits[root.id], selectedID: selectedID)
            // 单独占一行：放在卡片旁边会让有子代理的卡片比别的窄
            if !root.children.isEmpty {
                Button {
                    if open {
                        expanded.remove(root.id)
                        if root.children.contains(where: { $0.id == selectedID }) { select(root) }
                    } else {
                        expanded.insert(root.id)
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: open ? "chevron.down" : "chevron.right").frame(width: 12)
                        Text(tr("\(root.children.count) 个子代理",
                                root.children.count == 1 ? "1 subagent" : "\(root.children.count) subagents"))
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textSecondary)
                    .padding(.horizontal, 12)
                    .frame(maxWidth: .infinity, minHeight: 20, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(recent.childMatched)
                .accessibilityValue(open ? tr("已展开", "Expanded") : tr("已折叠", "Collapsed"))
            }
            if open {
                ForEach(root.children) { child in
                    row(child, hit: recent.hits[child.id], selectedID: selectedID).padding(.leading, 16)
                }
            }
        }
    }

    private func row(_ session: AgentSession, hit: HistoryWorkspaceModel.Row? = nil, selectedID: String?) -> some View {
        let selected = selectedID == session.id
        return Button {
            // 从搜索结果进来，直接看命中的那段对话
            if let hit { open(hit.id) } else { select(session) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                SessionSummaryRow(session: session, theme: theme)
                if let hit { hitSnippet(hit) }
            }
            .font(.system(size: 11))
            .foregroundStyle(theme.textSecondary)
            .padding(12)
            .listCard(theme, selected: selected)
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
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                PixelPetView(art: pet, color: session.kind.accentColor(dark: theme.dark))
                    .frame(width: 14, height: 10)
                    .fixedSize()
                Text([session.agentName, modelLabel].filter { !$0.isEmpty }.joined(separator: " · "))
                    .help(session.model)
                Spacer(minLength: 0)
                StateBadge(text: state.text, color: state.color).fixedSize()
            }
            .foregroundStyle(theme.textSecondary)
            HStack(spacing: 8) {
                Text(CompactPopoverView.sessionTitle(session))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                Spacer(minLength: 0)
                if let rate = session.tokensPerSecond {
                    Text(String(format: "%.0f tok/s", rate)).foregroundStyle(theme.textSecondary).fixedSize()
                }
            }
            if !preview.isEmpty {
                Text(preview).foregroundStyle(theme.textSecondary).truncationMode(.tail)
            }
            PanelDivider(theme: theme)
            HStack(spacing: 4) {
                Text(verbatim: session.deviceLabel)
                    .layoutPriority(1)
                    .help(Text(verbatim: session.deviceLabel))
                if let path = session.projectDirectory {
                    let display = session.isRemote ? path : (path as NSString).abbreviatingWithTildeInPath
                    Text(verbatim: "· " + display).help(Text(verbatim: path))
                }
                Spacer(minLength: 4)
                Text(AgentSessionsCard.relativeTime(session.effectiveActivity)).fixedSize()
            }
            .foregroundStyle(theme.textTertiary)
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .lineLimit(1)
        .truncationMode(.middle)
        .contentShape(Rectangle())
    }

    private var state: (text: String, color: Color) {
        // 与列表分组同一个口径：子代理在等你时，父卡片也要显示等你。
        switch session.group {
        case .needsYou: return (tr("等你", "Needs you"), theme.statusWarning)
        case .working: return (tr("运行中", "Working"), theme.statusInfo)
        case .open: return (tr("空闲", "Idle"), theme.statusHealthy)
        case .recent: return (tr("已结束", "Done"), theme.textSecondary)
        }
    }
}
