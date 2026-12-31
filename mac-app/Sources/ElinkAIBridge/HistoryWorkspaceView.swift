import AppKit
import Combine
import SwiftUI

/// 右侧的对话：正文、命中跳转和续聊。
extension SessionsWorkspaceView {
    func loadModels() async {
        chatModels = []
        chatModel = nil
        guard windowVisible, let chat, let provider = shownKey?.provider else { return }
        chatModel = chat.model(for: provider)
        let list = await chat.models(for: provider)
        if !Task.isCancelled { chatModels = list }
    }

    func conversation(_ session: HistorySession) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text(history.title(for: session)).font(.system(size: 17, weight: .semibold)).lineLimit(2)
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
                    let name = history.allSessions.first {
                        $0.key.nodeID == origin.nodeID && $0.key.sessionID == origin.sessionID
                    }.map(history.title) ?? origin.sessionID
                    Text(tr("接续自 \(name)", "Continued from \(name)")).lineLimit(1).help(name)
                }
                hitNavigation
            }
            .font(.system(size: 11))
            .foregroundStyle(theme.textSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            PanelDivider(theme: theme)
            conversationBody(session)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var hitNavigation: some View {
        if let index = history.hitIndex, let count = history.detail?.hitSequences.count {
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

    /// 正文和输入框。`live` 是同一个会话的实时内容，会话还在近期列表里时才有。
    func conversationBody(_ session: HistorySession, live: AgentSession? = nil) -> some View {
        let messages = visibleMessages(for: session.key)
        let merged = activity.update(live, detail: history.detail?.id, messages: messages)
        let version = activity.version
        // 要赶在新内容排版之前记下是不是停在末尾
        let _ = scrollPosition.willShow(version, in: live == nil || messages.isEmpty ? nil : session.key)
        return VStack(spacing: 0) {
            if live != nil, history.hitIndex != nil {
                hitNavigation
                    .font(.system(size: 11)).foregroundStyle(theme.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.bottom, 4)
            }
            // 正在续聊时不能连回答一起收起来
            if history.detailFailed, turn == nil {
                placeholder("exclamationmark.circle", tr("无法读取消息", "Could not load messages"))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(messages) { row in
                                VStack(spacing: 12) {
                                    HistoryMessageRow(row: row, excerpt: history.detail?.excerpts[row.id],
                                                      keyword: history.keyword, active: history.currentHit == row.id,
                                                      provider: session.key.provider,
                                                      providerLabel: providerName(session.key.provider), theme: theme,
                                                      scrollPosition: scrollPosition)
                                    if let tools = merged.attached[row.id] {
                                        ToolGroupView(items: tools, theme: theme,
                                                      running: live?.isBusy == true && merged.tail.isEmpty && row.id == messages.last?.id)
                                    }
                                }
                                    .id(row.id)
                                    .onAppear { scrollPosition.builtRows.insert(row.id) }
                                    .onDisappear { scrollPosition.builtRows.remove(row.id) }
                            }
                            liveTail(merged, busy: live?.isBusy == true, session: session)
                            if let turn { pendingRows(turn, session: session).id(Self.pendingAnchor) }
                            Color.clear.frame(height: 1).id(Self.endAnchor)
                        }
                        .padding(14)
                        .background(HistoryChatScrollProbe(position: scrollPosition))
                    }
                    .accessibilityIdentifier("history-messages")
                    // 用户自己一滚动，正在进行的跳转就停手
                    .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) {
                        if scrollPosition.owns($0) {
                            scrollPosition.cancelReveal()
                            scrollPosition.followsContent = false
                        }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didLiveScrollNotification)) {
                        if scrollPosition.owns($0) { scrollPosition.cancelReveal() }
                    }
                    .onDisappear { scrollPosition.cancelReveal() }
                    // 搜索词一改，还在找命中行的跳转就停，不等搜索结果回来
                    .onChange(of: history.searchText) { text in
                        // 只多了首尾空格，搜的还是同一个词
                        guard text.trimmingCharacters(in: .whitespacesAndNewlines) != history.keyword else { return }
                        if history.jump?.toEnd != true { scrollPosition.cancelReveal() }
                    }
                    .onChange(of: history.jump) { scroll(to: $0, with: proxy) }
                    .onAppear {
                        scrollPosition.scrollTo = { proxy.scrollTo($0, anchor: $1) }
                        scroll(to: history.jump, with: proxy)
                    }
                    .onChange(of: turn?.revision) { _ in scrollToPending(with: proxy) }
                    .onChange(of: version) { _ in
                        guard scrollPosition.followsContent else { return }
                        DispatchQueue.main.async {
                            guard scrollPosition.followsContent else { return }
                            scrollPosition.followsContent = false
                            proxy.scrollTo(Self.endAnchor, anchor: .bottom)
                        }
                    }
                }
                .overlay {
                    if history.detail == nil, !history.detailFailed {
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

    /// 还没保存的最新内容
    @ViewBuilder
    private func liveTail(_ merged: LiveActivity.Merged, busy: Bool, session: HistorySession) -> some View {
        let provider = session.key.provider
        let tail = unshown(merged.tail, session: session)
        if merged.separated, !tail.isEmpty {
            HStack(spacing: 8) {
                PanelDivider(theme: theme)
                Text(tr("最近活动", "Recent activity")).font(.system(size: 11)).foregroundStyle(theme.textTertiary).fixedSize()
                PanelDivider(theme: theme)
            }
        }
        // 编号错开，避免和消息的滚动标识相同
        ForEach(tail.map { (id: "live-\($0.id)", chunk: $0) }, id: \.id) { row in
            switch row.chunk {
            case let .message(item) where item.entry.role == .user:
                ConversationMessageRow(label: tr("你", "You"), color: theme.textPrimary, isUser: true, theme: theme,
                                       content: Text(item.entry.text))
            case let .message(item):
                HistoryMarkdownMessage(provider: provider, label: providerName(provider), sentAt: nil,
                                       bodyText: item.entry.text, keyword: "", theme: theme)
            case let .tools(items):
                ToolGroupView(items: items, theme: theme, running: busy && row.chunk == tail.last)
            }
        }
    }

    /// 去掉下面流式视图已经显示的内容
    private func unshown(_ tail: [LiveActivity.Chunk], session: HistorySession) -> [LiveActivity.Chunk] {
        guard let turn, turn.target == nil || turn.target == session.key else { return tail }
        if turn.running { return [] }
        let pending = pendingMessages(turn, session: session)
        var shown: [(TranscriptEntry.Role, String)] = (pending.user ? [(.user, turn.prompt)] : [])
            + (pending.assistant ? [(.assistant, turn.answer)] : [])
        return tail.filter { chunk in
            guard case let .message(item) = chunk, let index = shown.firstIndex(where: {
                $0.0 == item.entry.role && LiveActivity.matches(item.entry, $0.1)
            }) else { return true }
            shown.remove(at: index)
            return false
        }
    }

    func visibleMessages(for key: HistoryKey) -> ArraySlice<HistoryWorkspaceModel.Message> {
        let messages = history.detail?.messages ?? []
        // 周期归档可能先看到这一轮仍在生成的正文。发送中的消息只由流式视图显示。
        if let turn, turn.running, turn.target == key, let baseline = turn.baseline {
            return messages.prefix(baseline)
        }
        return messages[...]
    }

    /// 这一轮的提问和回答是否还要由流式视图显示
    private func pendingMessages(_ turn: HistoryChatCoordinator.Turn, session: HistorySession) -> (user: Bool, assistant: Bool) {
        let stored = turn.target == session.key && turn.archiveCount > 0
            && (history.detail?.messages.count ?? 0) >= turn.archiveCount
        let persisted = !turn.running && turn.target == session.key
            ? history.detail?.messages.dropFirst(turn.baseline ?? Int.max) : nil
        let recordedUser = persisted?.contains { $0.message.role == .user } == true
        let recordedAssistant = persisted?.contains { $0.message.role == .assistant } == true
        return ((!stored || !turn.archivedUser) && !recordedUser,
                !turn.answer.isEmpty && (!stored || !turn.archivedAssistant) && !recordedAssistant)
    }

    @ViewBuilder
    func pendingRows(_ turn: HistoryChatCoordinator.Turn, session: HistorySession) -> some View {
        let pending = pendingMessages(turn, session: session)
        if pending.user {
            ConversationMessageRow(label: tr("你", "You"), color: theme.textPrimary, isUser: true,
                                   theme: theme, content: Text(String(turn.prompt.prefix(1_500))), sentAt: turn.sentAt)
        }
        if pending.assistant {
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

    func send(from session: HistorySession) {
        guard let chat, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        func submit(_ directory: URL) {
            guard history.selected == session.key, chat.turn(for: session.key)?.running != true else { return }
            chat.send(prompt, from: session, directory: directory)
            prompt = ""
            history.searchText = ""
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

    func updateTurn(_ turn: HistoryChatCoordinator.Turn?) {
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
            history.adoptChat(session, detail: snapshot, replacing: turn.source, follow: follow)
            DispatchQueue.main.async { chat?.releaseSnapshot(for: turn) }
        } else if history.selected == turn.source, session.key != turn.source {
            history.searchText = ""
            history.filter = .init()
            history.navigate(to: session.key)
        }
    }

    func scrollToPending(with proxy: ScrollViewProxy) {
        guard let offset = followFromOffset else { return }
        DispatchQueue.main.async {
            guard followFromOffset == offset else { return }
            followFromOffset = nil
            if turn?.running == true, scrollPosition.stillFollowing(offset) != nil {
                proxy.scrollTo(Self.pendingAnchor, anchor: .bottom)
            }
        }
    }

    func scroll(to jump: HistoryWorkspaceModel.Jump?, with proxy: ScrollViewProxy) {
        // 换会话时 jump 会先清空，旧的跳转也要停
        let request = scrollPosition.cancelReveal()
        guard let jump else { return }
        scrollPosition.followsContent = false
        // 等这一轮布局接收消息标识再滚动，避免查询刚完成时找不到目标。
        DispatchQueue.main.async {
            guard history.jump == jump, scrollPosition.revealRequest == request else { return }
            if jump.toEnd { proxy.scrollTo(Self.endAnchor, anchor: .bottom) }
            else {
                // 仍在生成的回答还没有自己的一行，没有地方可跳
                let rows = history.selected.map { visibleMessages(for: $0).map(\.id) } ?? []
                guard rows.contains(jump.sequence) else { return }
                proxy.scrollTo(jump.sequence, anchor: .top)
                // 跳转前可能已经展开过，折叠和展开的锚点都认
                scrollPosition.reveal(jump.sequence, in: rows)
            }
        }
    }

    func jumpButton(_ offset: Int, symbol: String, label: String) -> some View {
        Button { history.moveHit(by: offset) } label: {
            Image(systemName: symbol).frame(width: 24, height: 24).rowHighlight(theme)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .accessibilityLabel(label)
        .help(label)
    }

    @ViewBuilder
    func emptyView(_ state: HistoryWorkspaceModel.EmptyState) -> some View {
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
            placeholder("magnifyingglass", history.keyword.isEmpty
                        ? tr("没有符合筛选条件的会话", "No conversations match these filters")
                        : tr("没有搜索结果", "No search results"))
        case .unavailable: placeholder("exclamationmark.circle", tr("无法读取历史", "Could not load history"))
        }
    }

    func placeholder(_ icon: String, _ text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon).font(.system(size: 18)).accessibilityHidden(true)
            Text(text).font(.system(size: 12))
        }
        .foregroundStyle(theme.textSecondary)
        .multilineTextAlignment(.center)
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    func providers(_ sessions: [HistorySession]) -> [HistoryProvider] {
        Set(sessions.map(\.key.provider)).sorted { providerName($0) < providerName($1) }
    }

    func devices(_ sessions: [HistorySession]) -> [String] {
        Set(sessions.map(\.key.nodeID)).sorted { deviceName($0) < deviceName($1) }
    }

    func deviceName(_ id: String) -> String {
        if id == localID { return localName.isEmpty ? tr("本机", "This Mac") : localName }
        return nodes.first { $0.nodeID == id }?.name ?? history.deviceNames[id] ?? id
    }

    func deviceSymbol(_ id: String) -> String { Self.deviceSymbol(name: deviceName(id), local: id == localID) }

    /// 同步数据里没有机型，只能看名称。名称看不出来时，本机按笔记本、其他设备按台式机显示。
    static func deviceSymbol(name: String, local: Bool) -> String {
        if name.localizedCaseInsensitiveContains("MacBook") { return "laptopcomputer" }
        let desktop = ["iMac", "Mac mini", "Mac Studio", "Mac Pro"].contains { name.localizedCaseInsensitiveContains($0) }
        return local && !desktop ? "laptopcomputer" : "desktopcomputer"
    }

    func deviceTag(_ id: String) -> some View {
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

    func projectName(_ project: String?) -> String {
        project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? tr("未关联项目", "No project")
    }

    func providerName(_ provider: HistoryProvider) -> String {
        switch provider {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini CLI"
        case .antigravity: return "Antigravity"
        case .grok: return "Grok"
        }
    }

    func highlighted(_ text: String, keyword: String) -> Text {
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

    /// 实时内容变化前停在末尾，排版后要跟到新的末尾
    var followsContent = false
    private var shown: (key: HistoryKey, version: Int)?

    /// 新内容排版前调用。换会话或正文还没读到时传 nil，只记录，不跟随。
    func willShow(_ version: Int, in key: HistoryKey?) {
        guard let key else { shown = nil; followsContent = false; return }
        defer { shown = (key, version) }
        guard let shown, shown.key == key else { followsContent = false; return }
        // 末尾留白和锚点一共二十几点，看全最后一条就算在末尾
        if shown.version != version, let metrics, metrics.bottom <= 40 { followsContent = true }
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
