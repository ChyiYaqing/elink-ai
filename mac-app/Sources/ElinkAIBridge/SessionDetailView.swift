import SwiftUI

/// 实时对话直接读取会话快照，模型请求与完整指标按需加载。
struct SessionDetailView: View {
    enum DetailTab: String, CaseIterable, Identifiable {
        case transcript, steps
        var id: String { rawValue }
    }

    static func defaultTab(for session: AgentSession) -> DetailTab {
        session.isRemote || AgentSessionsCard.hasTranscript(session) || !session.prompt.isEmpty || !session.snippet.isEmpty
            ? .transcript : .steps
    }

    static func fallbackSnippetLabel(for session: AgentSession) -> String? {
        guard !session.snippet.isEmpty, session.snippet != session.prompt else { return nil }
        return tr("最新摘要", "Latest snippet")
    }

    private static let transcriptBottomAnchor = "transcript-bottom"
    let session: AgentSession
    let theme: PanelTheme
    let loadInspection: (AgentSession, @escaping (SessionInspection) -> Void) -> Void
    let layout: WorkspaceLayoutStyle
    let isVisible: Bool
    let showTerminal: (pid_t, @escaping (Bool) -> Void) -> Void
    let onBack: () -> Void

    @AppStorage(MascotProvider.claude.defaultsKey) private var claudeMascot = PixelPet.defaultOption(for: .claude).id
    @AppStorage(MascotProvider.codex.defaultsKey) private var codexMascot = PixelPet.defaultOption(for: .codex).id
    @AppStorage(MascotProvider.gemini.defaultsKey) private var geminiMascot = PixelPet.defaultOption(for: .gemini).id
    @State private var inspection: SessionInspection?
    @State private var onlyAnomalies = false
    @State private var tab: DetailTab
    @State private var userSelectedTab = false
    @State private var initialContextScrollPending = true
    @State private var transcriptFollow = TranscriptFollow()
    @State private var transcriptScroll = HistoryChatScrollPosition()
    @State private var terminalNotFound = false
    @State private var expandedTools: Set<String> = []

    init(session: AgentSession, theme: PanelTheme,
         loadInspection: @escaping (AgentSession, @escaping (SessionInspection) -> Void) -> Void,
         layout: WorkspaceLayoutStyle = .compact, isVisible: Bool = true,
         showTerminal: @escaping (pid_t, @escaping (Bool) -> Void) -> Void = SessionTerminal.show,
         onBack: @escaping () -> Void) {
        self.session = session
        self.theme = theme
        self.loadInspection = loadInspection
        self.layout = layout
        self.isVisible = isVisible
        self.showTerminal = showTerminal
        self.onBack = onBack
        _tab = State(initialValue: Self.defaultTab(for: session))
    }

    private var pet: [String] {
        PixelPetSelection(claude: claudeMascot, codex: codexMascot, gemini: geminiMascot).art(for: session.kind)
    }
    private var accent: Color { session.kind.accentColor(dark: theme.dark) }

    private var activeMetrics: SessionMetrics {
        inspection?.metrics ?? session.metrics
    }

    static func visibleSteps(_ steps: [SessionStep], onlyAnomalies: Bool) -> [SessionStep] {
        onlyAnomalies ? steps.filter { !$0.anomalies.isEmpty } : steps
    }

    private var anomalyCount: Int {
        Self.visibleSteps(inspection?.steps ?? [], onlyAnomalies: true).count
    }

    var body: some View {
        VStack(spacing: 12) {
            header
            metricGrid
            if activeMetrics.contextRatio != nil {
                contextBar
            }
            if session.isRemote {
                Label(tr("最近对话", "Recent transcript") + " · " + session.deviceLabel, systemImage: "desktopcomputer")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                tabBar
            }
            switch tab {
            case .transcript: transcriptList
            case .steps: stepList
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { refresh(isVisible: isVisible) }
        .onChange(of: isVisible) { visible in refresh(isVisible: visible) }
        .onChange(of: session.lastModified) { _ in refresh(isVisible: isVisible) }
        .onChange(of: session.metrics) { _ in refresh(isVisible: isVisible) }
        .onChange(of: session.id) { _ in
            userSelectedTab = false
            tab = Self.defaultTab(for: session)
            onlyAnomalies = false
            expandedTools = []
            inspection = nil
            refresh(isVisible: isVisible)
        }
        .onChange(of: Self.defaultTab(for: session)) { next in
            if !userSelectedTab && tab == .steps && next == .transcript {
                tab = .transcript
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if layout == .compact {
                    PillButton(title: tr("返回", "Back"), icon: "chevron.left", theme: theme, action: onBack)
                }
                PixelPetView(art: pet, color: accent)
                    .frame(width: 22, height: 15)
                Text(CompactPopoverView.sessionTitle(session))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                HStack(spacing: 4) {
                    if session.needsYou {
                        Circle().fill(theme.statusWarning).frame(width: 6, height: 6)
                        Text(tr("等你", "Needs you"))
                    } else if session.isBusy {
                        Circle().fill(theme.statusInfo).frame(width: 6, height: 6)
                        Text(tr("运行中", "Working"))
                    } else {
                        Text(session.isLive ? tr("空闲", "Idle") : tr("已结束", "Done"))
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(session.isBusy || session.needsYou ? theme.textSecondary : theme.textTertiary)
                .fixedSize()
                if session.isLive, let pid = session.pid {
                    PillButton(title: tr("回到终端", "Show Terminal"), icon: "terminal", theme: theme) {
                        showTerminal(pid) { terminalNotFound = !$0 }
                    }
                    .fixedSize()
                    .help(tr("herdr 里的会话会切到对应面板，其他终端只切到应用窗口",
                             "Switches to the pane in herdr. Other terminals only come to the front."))
                }
            }
            if terminalNotFound {
                Text(tr("没能切到这个会话的终端", "Could not switch to this session's terminal"))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.statusWarning)
            }
            HStack(spacing: 8) {
                Text(session.agentName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(accent)
                if !session.model.isEmpty {
                    Text("· \(session.model)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                if let total = inspection?.totalStepCount, total > 0 {
                    let shown = inspection?.steps.count ?? 0
                    Text(total > shown
                         ? tr("显示最近 \(shown) / 共 \(total) 次", "Latest \(shown) of \(total)")
                         : tr("共 \(total) 次请求", "\(total) requests"))
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(theme.textTertiary)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }
        }
    }

    private var metricGrid: some View {
        let rateText = session.tokensPerSecond.map { String(format: "%.0f", $0) } ?? "—"
        let total = UsageFormat.tokens(activeMetrics.totalTokens)
        let unpriced = session.isRemote ? activeMetrics.hasUnpricedModels : inspection?.unpricedModels.isEmpty == false
        let ctxText = Self.contextValueText(activeMetrics)
        let cacheText = activeMetrics.cacheHitRate.map { String(format: "%.1f%%", $0 * 100) } ?? "—"
        let costText = activeMetrics.sessionCost.map { UsageFormat.money($0) } ?? "—"
        let rows = layout == .regular ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 8))
        return rows {
            HStack(spacing: 8) {
                metricTile(title: tr("输出速率", "Output Speed"), value: rateText,
                           detail: tr("最近响应均值", "Recent average"), valueColor: theme.textPrimary,
                           shortTitle: tr("速率", "Speed"), shortDetail: "tok/s", unit: " tok/s")
                metricTile(title: tr("当前上下文", "Context"), value: ctxText,
                           detail: activeMetrics.contextRatio == nil
                               ? Self.contextSubtext(activeMetrics) : tr("占窗口上限", "Of window limit"),
                           valueColor: Self.contextColor(activeMetrics, theme: theme),
                           shortTitle: tr("上下文", "Context"),
                           shortDetail: activeMetrics.contextRatio == nil ? "—" : tr("已占用", "Used"))
            }
            HStack(spacing: 8) {
                metricTile(title: tr("缓存命中率", "Cache Hit"), value: cacheText,
                           detail: activeMetrics.totalTokens > 0
                               ? tr("共 \(total) tok", "\(total) tok total") : tr("暂无用量", "No usage"),
                           valueColor: theme.textPrimary, shortTitle: tr("命中率", "Cache Hit"),
                           shortDetail: activeMetrics.totalTokens > 0 ? total : "—")
                metricTile(title: tr("API 等价成本", "API Equivalent"), value: costText,
                           detail: unpriced ? tr("含未定价模型", "Some unpriced") : tr("按官方 API 价折算", "List API estimate"),
                           valueColor: theme.textPrimary, shortTitle: tr("API 成本", "API Cost"),
                           shortDetail: unpriced ? tr("部分估算", "Partial") : tr("官方估价", "List price"))
            }
        }
    }

    private func metricTile(title: String, value: String, detail: String, valueColor: Color,
                            shortTitle: String, shortDetail: String, unit: String = "") -> some View {
        ViewThatFits(in: .horizontal) {
            metricLabels(title, value == "—" ? value : value + unit, detail, valueColor)
            metricLabels(shortTitle, value, shortDetail, valueColor)
        }
        .frame(minWidth: 0, idealWidth: 50, maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .sectionCard(theme)
        .help("\(title) · \(detail)")
    }

    private func metricLabels(_ title: String, _ value: String, _ detail: String, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).fontWeight(.medium)
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(color)
            Text(detail)
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .foregroundStyle(theme.textTertiary)
        .lineLimit(1)
    }

    private var contextBar: some View {
        let ratio = activeMetrics.contextRatio
        let barColor = Self.contextColor(activeMetrics, theme: theme)
        let caption = Self.contextSubtext(activeMetrics)
        return HStack(spacing: 12) {
            Text(tr("上下文窗口占用", "Context Window"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(theme.textSecondary)
                .fixedSize()
            if let ratio {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(theme.progressTrack)
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(3, geo.size.width * CGFloat(ratio)))
                    }
                }
                .frame(height: 5)
            }
            Text(caption).font(.system(size: 11)).monospacedDigit().foregroundStyle(theme.textSecondary).fixedSize()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(tr("上下文窗口占用", "Context Window"))
        .accessibilityValue("\(Self.contextValueText(activeMetrics)), \(caption)")
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .sectionCard(theme)
    }

    private var tabBar: some View {
        ViewThatFits(in: .horizontal) {
            tabControls(compact: false)
            tabControls(compact: true)
        }
        .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity)
    }

    private func tabControls(compact: Bool) -> some View {
        HStack(spacing: 4) {
            ForEach(DetailTab.allCases) { item in
                let transcript = item == .transcript
                let title = transcript
                    ? (compact ? tr("对话", "Transcript") : tr("实时对话", "Live Transcript"))
                    : (compact ? tr("请求", "Requests") : tr("模型请求", "Model Requests"))
                let count = transcript ? session.transcript.count : inspection?.steps.count ?? 0
                pill(title, selected: tab == item, count: count, compact: compact) {
                    userSelectedTab = true
                    tab = item
                }
                .help(transcript
                      ? tr("你和 AI 的消息，以及 AI 调用的工具", "Your messages, the AI's replies and its tool calls")
                      : tr("每行是 AI 向模型发出的一次请求，列出 token 用量、耗时和折算成本。发一条消息可能触发多次请求。只统计日志里有用量记录的请求。",
                           "Each row is one request the AI sent to the model, with tokens, time and estimated cost. "
                           + "One message can trigger several requests. Only requests with usage in the log are counted."))
            }
            Spacer(minLength: 0)
            if tab == .steps {
                let total = inspection?.steps.count ?? 0
                pill(tr("全部 (\(total))", "All (\(total))"), selected: !onlyAnomalies, compact: compact) {
                    onlyAnomalies = false
                }
                let anomalies = compact ? tr("异常", "Issues") : tr("异常", "Anomalies")
                pill("\(anomalies) (\(anomalyCount))",
                     selected: onlyAnomalies, compact: compact) {
                    onlyAnomalies = true
                }
            } else if session.isBusy {
                Text(tr("实时跟随", "Live"))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
            }
        }
        .lineLimit(1)
    }

    private func pill(_ title: String, selected: Bool, count: Int = 0, compact: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Text(title)
                if count > 0 {
                    Text("\(count)").font(.system(size: 11)).opacity(0.75)
                }
            }
            .font(.system(size: 12, weight: selected ? .semibold : .medium))
            .monospacedDigit()
            .foregroundStyle(selected ? theme.selectionForeground : theme.textSecondary)
            .padding(.horizontal, compact ? 4 : 9)
            .frame(height: 28)
            .rowHighlight(theme, selected: selected, radius: 14)
        }
        .buttonStyle(WorkspaceButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private var transcriptList: some View {
        if session.transcript.isEmpty && session.prompt.isEmpty && session.snippet.isEmpty {
            Text(tr("暂无实时对话正文", "No live transcript yet"))
                .font(.system(size: 12))
                .foregroundStyle(theme.textTertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // 要赶在新内容排版之前记下位置；排版和 onChange 谁先通知并不固定
            let _ = transcriptFollow.willShow(session.transcript, in: session.id, top: transcriptScroll.top)
            ScrollViewReader { proxy in
                GeometryReader { viewport in
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 8) {
                            transcriptRows
                            Color.clear.frame(height: 1).id(Self.transcriptBottomAnchor)
                        }
                        .coordinateSpace(name: "transcript-rows")
                        .background(HistoryChatScrollProbe(position: transcriptScroll))
                        .onGeometryChange(for: TranscriptFollow.Position.self) { content in
                            let frame = content.frame(in: .named("transcript"))
                            return .init(top: -frame.minY, below: frame.maxY - viewport.size.height, viewport: viewport.size)
                        } action: { position in
                            transcriptFollow.update(position)
                            let atBottom = position.atBottom
                            if activeMetrics.contextTokens == nil {
                                initialContextScrollPending = inspection == nil && atBottom
                            }
                        }
                    }
                    .coordinateSpace(name: "transcript")
                    // 刷新会话时带的动画会让高度慢慢变，滚动就停不准；新内容直接排好
                    .animation(nil, value: session.transcript)
                    .onReceive(NotificationCenter.default.publisher(for: NSScrollView.willStartLiveScrollNotification)) {
                        if transcriptScroll.owns($0) { transcriptFollow.userStartedScrolling() }
                    }
                    .onReceive(NotificationCenter.default.publisher(for: NSScrollView.didEndLiveScrollNotification)) {
                        guard transcriptScroll.owns($0) else { return }
                        // 等最后一次位置更新到了再判断；手指没离开时来的新内容，这时补上
                        DispatchQueue.main.async {
                            transcriptFollow.userStoppedScrolling()
                            if session.isLive { scrollToBottom(proxy, animated: true) }
                        }
                    }
                    // 窗口变矮、变窄后折行、上下文栏出现都会挤掉最后几行，原来在底部就留在底部
                    .onChange(of: viewport.size) { _ in
                        if session.isLive, transcriptFollow.active { scrollToBottom(proxy, animated: false) }
                    }
                }
                .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
                .onAppear {
                    transcriptFollow = TranscriptFollow()
                    initialContextScrollPending = inspection == nil && activeMetrics.contextTokens == nil
                    scrollToBottom(proxy, animated: false)
                }
                .onChange(of: session.transcript) { _ in
                    // 排版时已经放回去免得闪一下；列表自己可能随后又挪动，排完再确认一次
                    DispatchQueue.main.async {
                        if let target = transcriptFollow.readingTop { transcriptScroll.scroll(toTop: target.top) }
                        transcriptFollow.readingTop = nil
                    }
                    if session.isLive, transcriptFollow.active { scrollToBottom(proxy, animated: true) }
                }
                .onChange(of: activeMetrics.contextTokens != nil) { visible in
                    guard visible, (session.isBusy && transcriptFollow.active) || initialContextScrollPending else { return }
                    initialContextScrollPending = false
                    scrollToBottom(proxy, animated: false)
                }
            }
            .id(session.id)
        }
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        // 等新增消息和上下文栏完成布局，再按新的可见高度滚动。这期间用户可能已经往上翻。
        DispatchQueue.main.async {
            guard transcriptFollow.active, !transcriptFollow.userScrolling else { return }
            if animated { transcriptFollow.autoScrollStarted() }
            withAnimation(animated ? .easeOut(duration: 0.2) : nil) {
                proxy.scrollTo(Self.transcriptBottomAnchor, anchor: .bottom)
            }
        }
    }

    @ViewBuilder
    private var transcriptRows: some View {
        if session.transcript.isEmpty {
            if !session.prompt.isEmpty { userMessage(session.prompt) }
            if let label = Self.fallbackSnippetLabel(for: session) {
                message(session.snippet, label: label, color: theme.textSecondary)
            }
        } else {
            ForEach(session.transcript) { entry in
                Group {
                    switch entry.role {
                    case .user: userMessage(entry.text)
                    case .assistant: message(entry.text, label: session.agentName, color: accent)
                    case .tool: toolRow(entry)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("transcript-rows")).minY } action: {
                    transcriptFollow.rowTops[entry.id] = $0
                    if let target = transcriptFollow.readingTop, target.row == entry.id { transcriptScroll.scroll(toTop: target.top) }
                }
            }
        }
    }

    private func userMessage(_ text: String) -> some View {
        message(text, label: tr("你", "You"), color: theme.textPrimary, isUser: true)
    }

    private func message(_ text: String, label: String, color: Color, isUser: Bool = false) -> some View {
        ConversationMessageRow(label: label, color: color, isUser: isUser, theme: theme, content: Text(text))
    }

    private func toolRow(_ entry: TranscriptEntry) -> some View {
        let expanded = expandedTools.contains(entry.id)
        return VStack(alignment: .leading, spacing: 8) {
            if let detail = entry.detail {
                Button {
                    transcriptFollow.userToggledRow()
                    expandedTools.formSymmetricDifference([entry.id])
                } label: {
                    toolSummary(entry, marker: expanded ? "▾ " : "▸ ")
                }
                .buttonStyle(.plain)
                .accessibilityValue(expanded ? tr("已展开", "Expanded") : tr("已折叠", "Collapsed"))
                if expanded {
                    Text(detail)
                        .foregroundStyle(theme.textSecondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                toolSummary(entry, marker: "")
                    .textSelection(.enabled)
            }
        }
        .font(.system(size: 11, design: .monospaced))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(theme.glassBackground, in: RoundedRectangle(cornerRadius: 6))
    }

    private func toolSummary(_ entry: TranscriptEntry, marker: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(marker + entry.title)
                .fontWeight(.semibold)
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
            Text(entry.text)
                .foregroundStyle(theme.textTertiary)
                .lineLimit(2)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var stepList: some View {
        let visibleSteps = Self.visibleSteps(inspection?.steps ?? [], onlyAnomalies: onlyAnomalies)
        if inspection == nil {
            VStack(spacing: 8) {
                ProgressView().scaleEffect(0.7)
                Text(tr("正在解析模型请求…", "Loading model requests…"))
                    .font(.system(size: 11))
                    .foregroundStyle(theme.textTertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visibleSteps.isEmpty {
            Text(onlyAnomalies
                 ? tr("没有检测到异常请求", "No anomalous requests detected")
                 : tr("该会话暂无可解析的模型请求", "No model requests found"))
                .font(.system(size: 11))
                .foregroundStyle(theme.textTertiary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView(.vertical, showsIndicators: false) {
                LazyVStack(spacing: 4) {
                    ForEach(visibleSteps) { step in
                        stepRow(step)
                    }
                }
            }
            .frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func stepRow(_ step: SessionStep) -> some View {
        let summary = Text(Self.stepTokensSummary(step))
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(theme.textSecondary)
        let timing = Text(Self.stepTimingAndCost(step))
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .foregroundStyle(theme.textPrimary)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("#\(step.index)")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundStyle(theme.textTertiary)
                if !step.model.isEmpty {
                    Text(step.model)
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                ForEach(step.anomalies, id: \.self) { anomaly in
                    Text(anomaly.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(anomalyColor(anomaly))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(anomalyColor(anomaly).opacity(theme.dark ? 0.22 : 0.14)))
                }
                Spacer()
                if let ts = step.timestamp {
                    Text(Self.timeFormatter.string(from: ts))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(theme.textTertiary)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    summary
                    Spacer()
                    timing
                }
                VStack(alignment: .leading, spacing: 2) {
                    summary
                    timing
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 8)
        .sectionCard(theme)
    }

    private func anomalyColor(_ anomaly: StepAnomaly) -> Color {
        switch anomaly {
        case .lowCache: return theme.statusWarning
        case .slowResponse: return theme.statusCritical
        case .compaction: return theme.statusInfo
        }
    }

    private func refresh(isVisible: Bool) {
        guard isVisible, !session.isRemote else { return }
        let target = session
        loadInspection(target) { result in
            if session.id == target.id {
                if result.metrics.contextTokens == nil { initialContextScrollPending = false }
                inspection = result
            }
        }
    }

    // MARK: - 格式化辅助（静态方法便于单测）

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    static func contextValueText(_ metrics: SessionMetrics) -> String {
        guard let ctx = metrics.contextTokens else { return "—" }
        if let ratio = metrics.contextRatio {
            return "\(Int((ratio * 100).rounded()))%"
        }
        return "\(UsageFormat.tokens(ctx)) ctx"
    }

    static func contextSubtext(_ metrics: SessionMetrics) -> String {
        guard let ctx = metrics.contextTokens else {
            return tr("当前上下文未知", "Context unknown")
        }
        if let limit = metrics.contextWindow {
            return "\(UsageFormat.tokens(ctx)) / \(UsageFormat.tokens(limit))"
        }
        return tr("未知模型窗口上限", "Unknown window limit")
    }

    static func contextColor(_ metrics: SessionMetrics, theme: PanelTheme) -> Color {
        guard let ratio = metrics.contextRatio else { return theme.textPrimary }
        if ratio >= 0.85 { return theme.statusCritical }
        if ratio >= 0.65 { return theme.statusWarning }
        return theme.statusHealthy
    }

    static func stepTokensSummary(_ step: SessionStep) -> String {
        var parts: [String] = []
        if let ctx = step.contextTokens {
            parts.append("ctx \(UsageFormat.tokens(ctx))")
        }
        if step.cacheReadTokens > 0, let hit = step.cacheHitRate {
            parts.append("cache \(Int((hit * 100).rounded()))%")
        } else if step.inputTokens > 0 {
            parts.append("in \(UsageFormat.tokens(step.inputTokens))")
        }
        let gen = step.totalGeneratedTokens
        if gen > 0 {
            parts.append("out \(UsageFormat.tokens(gen))")
        }
        if parts.isEmpty, step.uncategorizedTotalTokens > 0 {
            parts.append("total \(UsageFormat.tokens(step.uncategorizedTotalTokens))")
        }
        return parts.joined(separator: " · ")
    }

    static func stepTimingAndCost(_ step: SessionStep) -> String {
        var parts: [String] = []
        if let sec = step.durationSeconds {
            parts.append(String(format: "%.1fs", sec))
        }
        if let rate = step.tokensPerSecond {
            parts.append(String(format: "%.0f/s", rate))
        }
        if let cost = step.cost {
            parts.append(UsageFormat.money(cost))
        }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }
}

enum HistoryMessageTime {
    static func label(_ date: Date, now: Date = Date(), calendar: Calendar = .current,
                      locale: Locale = Locale(identifier: tr("zh", "en"))) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone).hour().minute()
        if !calendar.isDate(date, inSameDayAs: now) {
            style = style.month(.abbreviated).day()
            if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        }
        return style.format(date)
    }

    static func full(_ date: Date) -> String {
        let locale = Locale(identifier: tr("zh", "en"))
        return date.formatted(.dateTime.locale(locale).year().month(.wide).day().hour().minute().second().timeZone())
    }
}

/// 实时对话是否跟随最新内容。只有用户自己滚动或展开、折叠一行才会改变：
/// 往上翻、展开后看不到底部就停下，回到底部后恢复。内容、窗口、自动滚动引起的位置变化都不算。
final class TranscriptFollow {
    struct Position: Equatable {
        let top: CGFloat
        /// 可见区域下方还有多少内容，底部回弹时是负数。
        let below: CGFloat
        var viewport = CGSize.zero

        var atBottom: Bool { below <= 1 }
        /// 最后一条消息下方有几点空白，看全了就算在底部。
        var nearBottom: Bool { below <= 12 }
        var contentHeight: CGFloat { top + below + viewport.height }
    }

    private(set) var active = true
    /// 触控板或滚动条正在被拖动，含惯性。键盘翻页没有开始和结束的通知。
    private(set) var userScrolling = false
    /// 每条消息在对话里的位置，和移除开头的消息后要回到的位置。
    var rowTops: [String: CGFloat] = [:]
    var readingTop: (row: String, top: CGFloat)?
    /// 用来判断往上翻的基准。慢慢翻时每次只挪一点，要和它比，不能和上一次比。
    private var lowest: CGFloat = 0
    private var last = Position(top: 0, below: 0)
    private var toggledRow = false
    private var autoScrollEnd: TimeInterval = 0

    func userStartedScrolling() {
        userScrolling = true
        toggledRow = false
        if !last.atBottom { lowest = max(lowest, last.top) }
    }

    func userStoppedScrolling() { userScrolling = false }

    func userToggledRow() { toggledRow = true }

    /// 动画 0.2 秒，多留一点余量。
    func autoScrollStarted(now: TimeInterval = ProcessInfo.processInfo.systemUptime) { autoScrollEnd = now + 0.4 }

    private var shown: (session: String, transcript: [TranscriptEntry])?

    /// 新内容排版前调用。top 是列表现在的位置。
    func willShow(_ transcript: [TranscriptEntry], in session: String, top: CGFloat?) {
        defer { shown = (session, transcript) }
        guard let shown, shown.session == session, shown.transcript != transcript else { return }
        contentWillGrow()
        guard !active, let top, let first = transcript.first else { return }
        // 对话只留最近几十条，开头的消息移除后，正在看的内容要留在原处
        let old = shown.transcript
        func same(_ a: TranscriptEntry, _ b: TranscriptEntry) -> Bool { a.role == b.role && a.title == b.title && a.text == b.text }
        // 有的来源没有稳定的编号，改按内容找，至少对上两条；最后一条可能还在变长，不比
        let kept = old.firstIndex { $0.id == first.id && same($0, first) } ?? old.indices.dropLast(2).first { index in
            zip(old[index...].dropLast(), transcript).allSatisfy(same)
        }
        if let kept, kept > 0, let removed = rowTops[old[kept].id] { readingTop = (first.id, max(0, top - removed)) }
    }

    /// 新内容到来前，最新消息就在眼前，继续跟随。
    func contentWillGrow() {
        // 刚点开的一行还没排版，等排完再看底部还在不在
        if last.atBottom, !toggledRow { active = true }
    }

    func update(_ position: Position, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let old = last
        last = position
        let resized = position.viewport != old.viewport
        let contentChanged = abs(position.contentHeight - old.contentHeight) > 0.5
        if toggledRow, contentChanged, !resized {
            toggledRow = false
            active = position.nearBottom
        }
        // 不在拖动时，只有内容、窗口都没变，也没在自动滚动，位置变了才是用户在滚
        let byUser = userScrolling || (!contentChanged && !resized && now >= autoScrollEnd)
        if position.atBottom {
            // 底部回弹会自己退回来，不能当成往上翻
            lowest = max(0, position.top + min(0, position.below))
        } else if !byUser {
            lowest = min(lowest, position.top)
        } else if position.top > old.top {
            lowest = max(lowest, position.top)
        } else if position.top < lowest - 1 {
            active = false
        }
        if byUser, position.top > old.top, position.nearBottom { active = true }
    }
}

struct ConversationMessageRow: View {
    let label: String
    let color: Color
    let isUser: Bool
    let theme: PanelTheme
    let content: Text
    var sentAt: Date?
    var hit: HistoryHitMarker?

    var body: some View {
        VStack(alignment: isUser ? .trailing : .leading, spacing: 4) {
            HStack(spacing: 8) {
                HStack(spacing: 4) {
                    if isUser { Image(systemName: "person.crop.circle.fill").accessibilityHidden(true) }
                    Text(label)
                }
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                if let sentAt {
                    Text(HistoryMessageTime.label(sentAt))
                        .font(.system(size: 11))
                        .foregroundStyle(isUser ? theme.textSecondary : theme.textTertiary)
                        .help(HistoryMessageTime.full(sentAt))
                        .accessibilityLabel(HistoryMessageTime.full(sentAt))
                }
            }
            content
                .font(.system(size: 13))
                .foregroundStyle(theme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .overlay { hit.allowsHitTesting(false).accessibilityHidden(true) }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isUser ? 10 : 8)
        .background(isUser ? theme.userMessageFill : .clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isUser ? theme.userMessageBorder : .clear).allowsHitTesting(false))
        .padding(.leading, isUser ? 60 : 0)
        .frame(maxWidth: .infinity, alignment: isUser ? .trailing : .leading)
    }
}
