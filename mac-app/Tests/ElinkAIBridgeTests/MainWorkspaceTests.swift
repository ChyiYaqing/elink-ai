import AppKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class MainWorkspaceTests: XCTestCase {
    private let theme = PanelTheme(.light)
    private let sizes = [MainWindowController.minimumSize, NSSize(width: 1440, height: 900)]

    private func makeRuntime() throws -> AppRuntime {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return makeWindowRuntime(defaults: defaults)
    }

    private func session(_ id: String, live: Bool = true, snippet: String = "") -> AgentSession {
        AgentSession(id: id, kind: .claude, title: "Project \(id)", snippet: snippet, model: "Claude",
                     lastModified: Date(), isLive: live)
    }

    @MainActor
    @discardableResult
    private func render<V: View>(_ view: V, size: NSSize, _ label: String) -> NSHostingView<V> {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.height, 0, label)
        XCTAssertGreaterThan(host.fittingSize.width, 0, label)
        XCTAssertLessThanOrEqual(host.fittingSize.width, size.width, label)
        for control in host.descendants where control is NSControl || control is NSScrollView {
            let frame = host.convert(control.bounds, from: control)
            XCTAssertGreaterThanOrEqual(frame.minX, -0.5, label)
            XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5, label)
        }
        return host
    }

    func testSessionDetailDefaultTab() {
        var live = session("live")
        XCTAssertEqual(SessionDetailView.defaultTab(for: live), .steps)
        live.prompt = "Question"
        XCTAssertEqual(SessionDetailView.defaultTab(for: live), .transcript)
        live.prompt = ""
        live.transcript = [TranscriptEntry(id: "1", role: .tool, title: "Read", text: "README")]
        XCTAssertEqual(SessionDetailView.defaultTab(for: live), .transcript)
        XCTAssertEqual(SessionDetailView.defaultTab(for: session("old", live: false, snippet: "Answer")), .transcript)
    }

    func testFallbackSnippetHasNeutralLabelAndSkipsDuplicatePrompt() {
        var live = session("fallback", snippet: "Latest question")
        live.prompt = "First question"
        let label = SessionDetailView.fallbackSnippetLabel(for: live)
        XCTAssertEqual(label, tr("最新摘要", "Latest snippet"))
        XCTAssertNotEqual(label, live.kind.rawValue)
        live.prompt = live.snippet
        XCTAssertNil(SessionDetailView.fallbackSnippetLabel(for: live))
        XCTAssertNil(SessionDetailView.fallbackSnippetLabel(for: session("empty")))
    }

    @MainActor
    func testSessionProjectRowFitsNarrowSidebar() throws {
        var live = AgentSession(id: "test", kind: .gemini, title: "Antigravity",
                                snippet: "检查项目测试结果并整理发布说明", model: "gemini-3.1-pro-high",
                                lastModified: Date(), isLive: true, tokensPerSecond: 109,
                                projectDirectory: "/Users/example/long-parent/another-directory/elink-ai",
                                isAntigravity: true)
        XCTAssertEqual(CompactPopoverView.sessionTitle(live), "elink-ai")
        for scheme in [ColorScheme.light, .dark] {
            let palette = PanelTheme(scheme, .graphite)
            let row = SessionSummaryRow(session: live, theme: palette)
                .padding(8).rowHighlight(palette, selected: true)
                .background(palette.backgroundGradient).frame(width: 218).fixedSize(horizontal: false, vertical: true)
                .environment(\.colorScheme, scheme)
            let host = NSHostingView(rootView: row)
            XCTAssertEqual(host.fittingSize.width, 218, accuracy: 1)
            XCTAssertLessThan(host.fittingSize.height, 105)
        }
        live.nickname = "Reviewer"
        XCTAssertEqual(CompactPopoverView.sessionTitle(live), "Reviewer")
    }

    @MainActor
    func testSessionSummaryRowAndPopoverFitAllProviderIconsInSameDirectory() throws {
        let runtime = try makeRuntime()
        let dir = "/Users/example/elink-ai"
        let now = Date()
        let sessions = [
            AgentSession(id: "claude-1", kind: .claude, title: "elink-ai", snippet: "Reviewing diff",
                         model: "opus-4", lastModified: now, isLive: true, projectDirectory: dir),
            AgentSession(id: "codex-1", kind: .codex, title: "elink-ai", snippet: "Running tests",
                         model: "gpt-6-astra", lastModified: now.addingTimeInterval(-10), isLive: true,
                         projectDirectory: dir),
            AgentSession(id: "agy-1", kind: .gemini, title: "elink-ai", snippet: "Folding subagents",
                         model: "gemini-4-neon", lastModified: now.addingTimeInterval(-20), isLive: true,
                         projectDirectory: dir, isAntigravity: true),
        ]
        runtime.model.agentSessions = sessions
        for session in sessions {
            XCTAssertFalse(session.kind.pet.isEmpty)
            for scheme in [ColorScheme.light, .dark] {
                let palette = PanelTheme(scheme, .graphite)
                let row = SessionSummaryRow(session: session, theme: palette)
                    .padding(8).frame(width: 218).fixedSize(horizontal: false, vertical: true)
                let host = NSHostingView(rootView: row)
                XCTAssertEqual(host.fittingSize.width, 218, accuracy: 1)
                XCTAssertLessThan(host.fittingSize.height, 105)
            }
        }
        let popover = CompactPopoverView(model: runtime.model, operations: runtime.operations,
                                         cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi)
        render(popover, size: NSSize(width: 372, height: 600), "compact popover with provider icons")
    }

    func testSessionPreviewUsesFirstDistinctNonemptyText() {
        var live = session("live", snippet: " Answer\n")
        live.prompt = "\n Question "
        XCTAssertEqual(SessionSummaryRow.previewText(for: live), "Question")
        live.prompt = " \n"
        XCTAssertEqual(SessionSummaryRow.previewText(for: live), "Answer")
        live.prompt = live.title
        XCTAssertEqual(SessionSummaryRow.previewText(for: live), "Answer")
        live.nickname = "Answer"
        live.prompt = ""
        XCTAssertEqual(SessionSummaryRow.previewText(for: live), "")
        XCTAssertEqual(SessionSummaryRow.previewText(for: session("one", snippet: " Project one ")), "")
    }

    @MainActor
    func testLiveTranscriptFitsBothWindowSizes() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        var live = session("transcript")
        live.metrics = SessionMetrics(contextTokens: 42000, contextWindow: 200000, cacheHitRate: 0.82,
                                      sessionCost: 1.23, totalTokens: 48000)
        live.tokensPerSecond = 52
        live.transcript = [
            TranscriptEntry(id: "1", role: .user, title: "", text: "请检查这个会话的输出。"),
            TranscriptEntry(id: "2", role: .tool, title: "Read", text: String(repeating: "/sources", count: 40)),
            TranscriptEntry(id: "3", role: .assistant, title: "", text: String(repeating: "Session output\n", count: 60))
        ]
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            for size in sizes + [NSSize(width: 314, height: 500)] {
                let detail = SessionDetailView(session: live, theme: theme, loadInspection: { _, _ in },
                                               layout: .regular, onBack: {})
                let label = "\(language) transcript \(size)"
                let host = render(detail, size: size, label)
                let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first, label)
                let document = try XCTUnwrap(scroll.documentView, label)
                let frames = document.descendants.filter { !$0.bounds.isEmpty }.map {
                    document.convert($0.bounds, from: $0)
                }
                XCTAssertGreaterThanOrEqual(frames.count, live.transcript.count, label)
                XCTAssertTrue(frames.contains { $0.height > scroll.contentSize.height }, label)
                for frame in frames {
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5, label)
                    XCTAssertLessThanOrEqual(frame.maxX, scroll.contentSize.width + 0.5, label)
                }
            }
        }
    }

    @MainActor
    func testTranscriptFollowsBusyAppendAndInitialContextBar() throws {
        // 熄屏或读不到显示器时系统不推进动画，滚动会一直停在半路
        try XCTSkipIf(CGDisplayIsAsleep(CGMainDisplayID()) != 0, "No awake display to drive the scroll animation")
        try checkTranscriptScroll(appendWhileBusy: true)
    }

    @MainActor
    func testTranscriptStaysAtBottomWhenContextBarAppears() throws {
        try checkTranscriptScroll()
    }

    @MainActor
    func testTranscriptPreservesIdleScrollPositionWhenContextBarAppears() throws {
        try checkTranscriptScroll(scrollUpBeforeInspection: true)
    }

    @MainActor
    func testTranscriptStopsFollowingWhileReadingEarlierMessages() throws {
        try checkTranscriptScroll(appendWhileReading: true)
    }

    func testTranscriptFollowOnlyChangesWhenUserScrolls() {
        let size = CGSize(width: 800, height: 400)
        func follow(_ steps: (CGFloat, CGFloat)..., in viewport: CGSize? = nil) -> TranscriptFollow {
            let follow = TranscriptFollow()
            for (top, below) in steps { follow.update(.init(top: top, below: below, viewport: viewport ?? size), now: 0) }
            return follow
        }
        XCTAssertTrue(follow((100, 0), (100, 60)).active, "内容变长不算翻走")
        XCTAssertFalse(follow((100, 0), (60, 40)).active, "键盘往上翻要停")
        XCTAssertFalse(follow((100, 0), (60, 40), (80, 20)).active, "没回到底部不恢复")
        XCTAssertTrue(follow((100, 0), (60, 40), (92, 8)).active, "差几点也算回到底部")
        XCTAssertTrue(follow((180, -20), (170, 50), (160, 60)).active, "底部回弹时来了新内容不算翻走")
        XCTAssertFalse(follow((160, 0), (159.4, 0.6), (158.8, 1.2), (158.2, 1.8)).active, "很慢地往上翻也要停")

        let resized = follow((100, 0))
        resized.update(.init(top: 60, below: 0, viewport: CGSize(width: 800, height: 440)), now: 0)
        resized.update(.init(top: 60, below: 140, viewport: CGSize(width: 800, height: 300)), now: 0)
        XCTAssertTrue(resized.active, "窗口变高再变矮不算翻走")

        let animated = follow((10_940, 0))
        animated.userStartedScrolling()
        animated.userStoppedScrolling()
        animated.update(.init(top: 10_940, below: 109, viewport: size), now: 1)
        animated.autoScrollStarted(now: 1)
        animated.update(.init(top: 10_994.5, below: 54.5, viewport: size), now: 1.1)
        animated.update(.init(top: 10_987.5, below: 61.5, viewport: size), now: 1.15)
        XCTAssertTrue(animated.active, "自动滚动自己退回几点不算翻走")
        animated.userStartedScrolling()
        animated.update(.init(top: 10_960, below: 89, viewport: size), now: 1.2)
        XCTAssertFalse(animated.active, "自动滚动途中用户往上翻要停")

        let toggled = follow((600, 0))
        toggled.userToggledRow()
        toggled.update(.init(top: 600, below: 900, viewport: size), now: 0)
        XCTAssertFalse(toggled.active, "展开后看不到底部，不再跟随")
        toggled.userToggledRow()
        toggled.update(.init(top: 600, below: 0, viewport: size), now: 0)
        XCTAssertTrue(toggled.active, "折叠后又看到底部，恢复跟随")
        toggled.userToggledRow()
        toggled.contentWillGrow()
        toggled.update(.init(top: 600, below: 900, viewport: size), now: 0)
        XCTAssertFalse(toggled.active, "展开的同时来了新内容，也不能滚走")
    }

    func testReadingPositionShiftsOnlyByRemovedMessages() {
        func entry(_ id: String, _ text: String) -> TranscriptEntry { TranscriptEntry(id: id, role: .assistant, title: "", text: text) }
        func target(_ old: [TranscriptEntry], _ new: [TranscriptEntry]) -> CGFloat? {
            let follow = TranscriptFollow()
            for (index, row) in old.enumerated() { follow.rowTops[row.id] = CGFloat(index * 100) }
            follow.willShow(old, in: "s", top: nil)
            follow.update(.init(top: 900, below: 0), now: 0)
            follow.update(.init(top: 500, below: 400), now: 0)
            follow.willShow(new, in: "s", top: 500)
            return follow.readingTop?.top
        }
        let old = (0..<5).map { entry("m\($0)", "text \($0)") }
        XCTAssertEqual(target(old, Array(old.dropFirst(2)) + [entry("m5", "new")]), 300)
        XCTAssertNil(target(old, old + [entry("m5", "new")]))
        // 编号按位置生成的来源，移除开头后编号全变
        XCTAssertEqual(target(old, old.dropFirst(2).enumerated().map { entry("n\($0.offset)", $0.element.text) }), 300)
        // 按位置生成的编号可能和旧的第一条碰巧相同
        XCTAssertEqual(target(old, old.dropFirst(2).enumerated().map { entry("m\($0.offset)", $0.element.text) }), 300)
        // 文字相同的消息不能误认成开头被移除
        let same = (0..<5).map { entry("m\($0)", "ok") }
        XCTAssertNil(target(same, same + [entry("m5", "ok")]))
    }

    /// App 刷新会话时带 0.2 秒动画。
    private final class LiveSession: ObservableObject {
        @Published var session: AgentSession
        init(_ session: AgentSession) { self.session = session }
    }
    private struct LiveSessionHost: View {
        @ObservedObject var live: LiveSession
        let theme: PanelTheme
        var body: some View { SessionDetailView(session: live.session, theme: theme, loadInspection: { _, _ in }, layout: .regular, onBack: {}) }
    }
    private final class ActiveWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @MainActor
    func testTranscriptFollowsUpdatesAnimatedLikeTheApp() async throws {
        try XCTSkipIf(CGDisplayIsAsleep(CGMainDisplayID()) != 0, "No awake display to drive the scroll animation")
        func entry(_ id: Int, _ lines: Int) -> TranscriptEntry {
            TranscriptEntry(id: "\(id)", role: .assistant, title: "", text: (0..<lines).map { "message \(id) line \($0)" }.joined(separator: "\n"))
        }
        func tool(_ lines: Int) -> TranscriptEntry {
            TranscriptEntry(id: "tool", role: .tool, title: "Bash", text: "npm test", detail: (0..<lines).map { "output \($0)" }.joined(separator: "\n"))
        }
        for name in ["没碰过", "在底部碰过", "翻看时移除开头", "展开工具后改窗口", "折叠后变矮", "展开后输出才到"] {
            var item = session("animated-\(name)")
            item.isLive = true
            let tools = name.contains("工具") || name.contains("折叠") || name.contains("输出")
            item.transcript = tools ? [entry(1, 60), tool(name == "展开后输出才到" ? 2 : 120)] : (1...10).map { entry($0, 12) }
            let live = LiveSession(item)
            let host = NSHostingView(rootView: LiveSessionHost(live: live, theme: theme))
            host.frame = NSRect(x: 0, y: 0, width: 800, height: 620)
            let window = ActiveWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            func wait(_ seconds: Double) async throws { try await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
            host.layoutSubtreeIfNeeded()
            try await wait(0.6)
            let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
            let document = try XCTUnwrap(scroll.documentView)
            var top: CGFloat { scroll.documentVisibleRect.minY }
            var below: CGFloat { document.bounds.maxY - scroll.documentVisibleRect.maxY }
            func drag(to y: CGFloat) async throws {
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                document.scroll(NSPoint(x: 0, y: y))
                try await wait(0.1)
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                try await wait(0.2)
            }
            func update(_ change: (inout [TranscriptEntry]) -> Void) async throws {
                var next = live.session
                change(&next.transcript)
                withAnimation(.easeOut(duration: 0.2)) { live.session = next }
                try await wait(0.8)
            }
            func click(_ y: CGFloat) async throws {
                let point = document.convert(NSPoint(x: 60, y: y), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                        with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
                    try await wait(0.06)
                }
                try await wait(0.3)
            }
            XCTAssertEqual(below, 0, accuracy: 1, name)
            let row = document.bounds.maxY - 21, start = top
            switch name {
            case "翻看时移除开头":
                try await drag(to: 900)
                let reading = top
                let removed = document.bounds.height
                // 移除第一条、补上同样高的一条，正在看的内容应当只跟着上移一条的高度
                try await update { $0 = Array($0.dropFirst()) + [entry(11, 12)] }
                XCTAssertEqual(document.bounds.height, removed, accuracy: 1, name)
                XCTAssertGreaterThan(reading - top, 150, name)
                let shift = reading - top
                try await update { $0 = Array($0.dropFirst()) + [entry(12, 12)] }
                XCTAssertEqual(reading - top, shift * 2, accuracy: 2, name)
            case "展开工具后改窗口":
                try await click(row)
                XCTAssertGreaterThan(below, 500, name)
                window.setContentSize(NSSize(width: 800, height: 700))
                try await wait(0.4)
                XCTAssertEqual(top, start, accuracy: 2, name)
            case "折叠后变矮":
                try await click(row)
                XCTAssertGreaterThan(below, 500, name)
                try await click(row)
                XCTAssertEqual(below, 0, accuracy: 1, name)
                window.setContentSize(NSSize(width: 800, height: 480))
                try await wait(0.4)
                XCTAssertEqual(below, 0, accuracy: 1, name)
            case "展开后输出才到":
                try await click(row)
                try await drag(to: document.bounds.maxY)
                let height = document.bounds.height
                try await update { $0[1] = tool(40) }
                XCTAssertGreaterThan(document.bounds.height, height + 100, name)
                XCTAssertEqual(below, 0, accuracy: 1, name)
            default:
                if name == "在底部碰过" { try await drag(to: top) }
                for id in 11...16 {
                    try await update { $0.append(entry(id, 1 + id % 4)) }
                    XCTAssertEqual(below, 0, accuracy: 1, "\(name) \(id)")
                }
            }
        }
    }

    /// 停在底部时，可见区域变矮或用户往下滚，都要继续停在最新内容。
    @MainActor
    func testTranscriptStaysAtBottomWhenSpaceShrinksOrUserScrollsDown() async throws {
        for name in ["窗口变矮", "窗口变窄", "补全上下文上限", "等待输入时出现上下文栏", "自动滚动途中往下滚", "翻看时窗口变矮",
                     "滚回时差几点", "翻看时拉宽再拉窄", "不满一屏时往上翻"] {
            var live = session("stay-\(name)")
            live.isLive = true
            if name == "补全上下文上限" { live.metrics = SessionMetrics(contextTokens: 42_000, contextWindow: nil) }
            if name == "等待输入时出现上下文栏" { live.turn = .needsYou }
            live.transcript = [TranscriptEntry(id: "1", role: .assistant, title: "", text: String(repeating: "Output\n", count: 80))]
            if name == "窗口变窄" {
                live.transcript = (1...16).map {
                    TranscriptEntry(id: "\($0)", role: .assistant, title: "", text: String(repeating: "窗口变窄时会自动折行的长段落。", count: 24))
                }
            }
            if name == "不满一屏时往上翻" {
                live.transcript = [TranscriptEntry(id: "1", role: .assistant, title: "", text: "开头")]
            }
            if name == "翻看时拉宽再拉窄" {
                live.transcript = [TranscriptEntry(id: "1", role: .assistant, title: "", text: String(repeating: "拉宽后折行变少的段落。", count: 110))]
            }
            var completions: [(SessionInspection) -> Void] = []
            func detail() -> SessionDetailView {
                SessionDetailView(session: live, theme: theme, loadInspection: { _, done in completions.append(done) },
                                  layout: .regular, onBack: {})
            }
            let host = NSHostingView(rootView: detail())
            host.frame = NSRect(x: 0, y: 0, width: name == "翻看时拉宽再拉窄" ? 420 : 800, height: 620)
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            func settle(_ seconds: Double) async throws {
                for _ in 0..<Int(seconds / 0.02) {
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            try await settle(0.4)
            let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
            let document = try XCTUnwrap(scroll.documentView)
            func below() -> CGFloat { document.bounds.maxY - scroll.documentVisibleRect.maxY }
            if name != "不满一屏时往上翻" { XCTAssertEqual(below(), 0, accuracy: 1, name) }
            let height = scroll.contentSize.height
            let context = SessionInspection(metrics: SessionMetrics(contextTokens: 42_000, contextWindow: 200_000), steps: [])
            switch name {
            case "窗口变矮":
                window.setContentSize(NSSize(width: 800, height: 420))
            case "窗口变窄":
                window.setContentSize(NSSize(width: 420, height: 620))
            case "补全上下文上限":
                try XCTUnwrap(completions.popLast())(context)
            case "等待输入时出现上下文栏":
                try XCTUnwrap(completions.popLast())(SessionInspection(metrics: SessionMetrics(), steps: []))
                try await settle(0.2)
                live.metrics.totalTokens = 100
                host.rootView = detail()
                try await settle(0.4)
                try XCTUnwrap(completions.popLast())(context)
            case "自动滚动途中往下滚":
                live.transcript.append(TranscriptEntry(id: "2", role: .assistant, title: "", text: String(repeating: "Burst\n", count: 200)))
                host.rootView = detail()
                host.layoutSubtreeIfNeeded()
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                document.scroll(NSPoint(x: 0, y: scroll.documentVisibleRect.minY + 40))
                try await settle(0.3)
                NotificationCenter.default.post(name: NSScrollView.didEndLiveScrollNotification, object: scroll)
                live.transcript.append(TranscriptEntry(id: "3", role: .assistant, title: "", text: String(repeating: "Final\n", count: 60)))
                host.rootView = detail()
            case "滚回时差几点":
                document.scroll(NSPoint(x: 0, y: 100))
                try await settle(0.2)
                document.scroll(NSPoint(x: 0, y: document.bounds.maxY - height - 4))
                try await settle(0.2)
                XCTAssertEqual(below(), 4, accuracy: 1, name)
                live.transcript.append(TranscriptEntry(id: "2", role: .assistant, title: "", text: String(repeating: "More\n", count: 60)))
                host.rootView = detail()
            case "翻看时拉宽再拉窄":
                XCTAssertGreaterThan(document.bounds.height, height + 100, name)
                document.scroll(.zero)
                try await settle(0.2)
                window.setContentSize(NSSize(width: 1_400, height: 620))
                try await settle(0.3)
                XCTAssertLessThanOrEqual(below(), 1, "拉宽后应该一屏放得下")
                window.setContentSize(NSSize(width: 420, height: 620))
            case "不满一屏时往上翻":
                live.transcript.append(TranscriptEntry(id: "2", role: .assistant, title: "", text: String(repeating: "Burst\n", count: 200)))
                host.rootView = detail()
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                for y in [0, 260, 100] {
                    host.layoutSubtreeIfNeeded()
                    document.scroll(NSPoint(x: 0, y: y))
                }
                host.layoutSubtreeIfNeeded()
            default:
                document.scroll(NSPoint(x: 0, y: 100))
                try await settle(0.2)
                window.setContentSize(NSSize(width: 800, height: 420))
            }
            try await settle(0.7)
            if ["窗口变矮", "补全上下文上限", "等待输入时出现上下文栏", "翻看时窗口变矮"].contains(name) { XCTAssertLessThan(scroll.contentSize.height, height - 10, name) }
            if name == "翻看时拉宽再拉窄" {
                XCTAssertGreaterThan(below(), 100, name)
            } else if ["翻看时窗口变矮", "不满一屏时往上翻"].contains(name) {
                XCTAssertEqual(scroll.documentVisibleRect.minY, 100, accuracy: 1, name)
            } else {
                XCTAssertEqual(below(), 0, accuracy: 1, name)
            }
        }
    }

    @MainActor
    private func checkTranscriptScroll(appendWhileBusy: Bool = false, scrollUpBeforeInspection: Bool = false,
                                       appendWhileReading: Bool = false) throws {
        var live = session("follow")
        live.transcript = [
            TranscriptEntry(id: "1", role: .assistant, title: "", text: String(repeating: "Output\n", count: 80))
        ]
        var complete: ((SessionInspection) -> Void)?
        func detail() -> SessionDetailView {
            SessionDetailView(session: live, theme: theme, loadInspection: { _, callback in
                complete = callback
            }, layout: .regular, onBack: {})
        }
        let host = NSHostingView(rootView: detail())
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: sizes[0]), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer { window.contentView = nil }
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        func settleLayout(until done: () -> Bool = { true }) {
            let deadline = Date().addingTimeInterval(5)
            repeat {
                host.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                host.layoutSubtreeIfNeeded()
            } while !done() && Date() < deadline
        }
        func isAtBottom() -> Bool { abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1 }
        settleLayout { document.bounds.height > scroll.contentSize.height && isAtBottom() }
        let height = document.bounds.height
        XCTAssertGreaterThan(height, scroll.contentSize.height)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, height, accuracy: 1)
        if appendWhileReading {
            document.scroll(NSPoint(x: 0, y: 100))
            settleLayout()
            live.transcript.append(TranscriptEntry(id: "2", role: .assistant, title: "",
                                                   text: String(repeating: "More output\n", count: 40)))
            host.rootView = detail()
            settleLayout { document.bounds.height > height }
            for _ in 0..<10 { settleLayout() }
            XCTAssertGreaterThan(document.bounds.height, height)
            XCTAssertEqual(scroll.documentVisibleRect.minY, 100, accuracy: 1)
            return
        }
        if appendWhileBusy {
            live.transcript.append(TranscriptEntry(id: "2", role: .assistant, title: "",
                                                   text: String(repeating: "More output\n", count: 40)))
            host.rootView = detail()
            settleLayout { document.bounds.height > height && isAtBottom() }
            XCTAssertGreaterThan(document.bounds.height, height)
            XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        }

        live.lastActivity = .distantPast
        host.rootView = detail()
        settleLayout()
        if scrollUpBeforeInspection {
            document.scroll(.zero)
            settleLayout()
            XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        }
        let viewport = scroll.contentSize.height
        let metrics = SessionMetrics(contextTokens: 42000, contextWindow: 200000)
        try XCTUnwrap(complete)(SessionInspection(metrics: metrics, steps: []))
        settleLayout { scroll.contentSize.height < viewport }
        XCTAssertLessThan(scroll.contentSize.height, viewport)
        if scrollUpBeforeInspection {
            settleLayout()  // 多转一轮，让不该发生的滚动有机会暴露出来
            XCTAssertEqual(scroll.documentVisibleRect.minY, 0, accuracy: 1)
        } else {
            settleLayout(until: isAtBottom)
            XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 1)
        }
    }

    @MainActor
    func testFirstTranscriptOpensAutomaticallyAndNewSessionResetsTab() {
        func detail(_ session: AgentSession) -> SessionDetailView {
            SessionDetailView(session: session, theme: theme, loadInspection: { _, _ in },
                              layout: .regular, onBack: {})
        }
        var live = session("live")
        let host = render(detail(live), size: sizes[0], "waiting for transcript")
        func hasTranscriptScrollView() -> Bool {
            host.layoutSubtreeIfNeeded()
            return host.descendants.contains { $0 is NSScrollView }
        }
        XCTAssertFalse(hasTranscriptScrollView())
        live.transcript = [TranscriptEntry(id: "1", role: .user, title: "", text: "Hello")]
        host.rootView = detail(live)
        XCTAssertTrue(hasTranscriptScrollView())
        host.rootView = detail(session("empty"))
        XCTAssertFalse(hasTranscriptScrollView())
        host.rootView = detail(session("fallback", snippet: "Answer"))
        XCTAssertTrue(hasTranscriptScrollView())
    }

    @MainActor
    func testSessionStepsUseAvailableHeightAndFilterAnomalies() throws {
        let steps = (1...30).map { index in
            SessionStep(id: "\(index)", index: index, timestamp: Date(), model: "claude-sonnet",
                        inputTokens: 2000, cacheReadTokens: 1500, cacheWriteTokens: 0, outputTokens: 128,
                        reasoningTokens: 0, contextTokens: 3500, durationSeconds: 5, cost: 0.01,
                        anomalies: index == 1 ? [.slowResponse] : [])
        }
        XCTAssertEqual(SessionDetailView.visibleSteps(steps, onlyAnomalies: false), steps)
        XCTAssertEqual(SessionDetailView.visibleSteps(steps, onlyAnomalies: true), [steps[0]])
        let detail = SessionDetailView(session: session("steps"), theme: theme, loadInspection: { target, complete in
            complete(SessionInspection(metrics: target.metrics, steps: steps, totalStepCount: steps.count))
        }, layout: .regular, onBack: {})
        for size in [NSSize(width: 314, height: 600)] + sizes {
            let host = render(detail, size: size, "session steps")
            host.layoutSubtreeIfNeeded()
            let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
            XCTAssertGreaterThan(scroll.contentSize.height, 280)
        }
    }

    @MainActor
    func testAllWorkspacesFitBothWindowSizes() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        let runtime = try makeRuntime()
        runtime.model.gemini.tokensToday = 100
        runtime.model.agentSessions = [session("one")]
        runtime.model.deviceConnectionEnabled = true
        runtime.model.previewImage = NSImage(size: NSSize(width: 800, height: 480))
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            runtime.model.language = language
            for section in WorkspaceSection.allCases {
                let window = MainWindowModel()
                window.selectSection(section)
                let workspace = MainWorkspaceView(model: runtime.model, operations: runtime.operations, windowModel: window,
                                                  cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi,
                                                  settingsModel: SettingsWindowModel(), updater: runtime.updater,
                                                  receiptSessionCounter: { _, _ in 0 })
                for size in sizes {
                    let host = render(workspace, size: size, "\(language) \(section) \(size)")
                    XCTAssertTrue(host.descendants.contains { $0 is NSSplitView }, section.rawValue)
                    if section == .settings {
                        let pickers = host.descendants.compactMap { $0 as? NSSegmentedControl }
                        XCTAssertTrue(pickers.contains { $0.label(forSegment: 0) == AppTheme.graphite.label })
                    }
                }
            }
        }
    }

    func testSidebarToggleHidesAndRestoresTheSidebar() {
        let window = MainWindowModel()
        window.toggleSidebar()
        XCTAssertEqual(window.columnVisibility, .detailOnly)
        window.toggleSidebar()
        XCTAssertEqual(window.columnVisibility, .all)
    }

    @MainActor
    func testSettingsSidebarEntryAppearsAboveBottomCloudStatus() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        AppLanguage.current = .chinese

        let enhancedAttr = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousEnhanced = NSApplication.shared.accessibilityAttributeValue(enhancedAttr)
        NSApplication.shared.accessibilitySetValue(kCFBooleanTrue, forAttribute: enhancedAttr)
        defer {
            NSApplication.shared.accessibilitySetValue(previousEnhanced ?? kCFBooleanFalse, forAttribute: enhancedAttr)
        }

        let runtime = try makeRuntime()
        let windowModel = MainWindowModel()
        let workspace = MainWorkspaceView(model: runtime.model, operations: runtime.operations, windowModel: windowModel,
                                          cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi,
                                          settingsModel: SettingsWindowModel(), updater: runtime.updater,
                                          receiptSessionCounter: { _, _ in 0 })
        let size = NSSize(width: 1080, height: 720)
        let host = NSHostingView(rootView: workspace)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        var buttonFrames: [String: NSRect] = [:]
        var visited = Set<ObjectIdentifier>()
        func stringValue(_ obj: NSObject, _ selector: Selector) -> String? {
            guard obj.responds(to: selector) else { return nil }
            return obj.perform(selector)?.takeUnretainedValue() as? String
        }
        func frameValue(_ obj: NSObject) -> NSRect {
            if let rect = (obj.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue, !rect.isEmpty {
                return rect
            }
            if let pos = (obj.accessibilityAttributeValue(.position) as? NSValue)?.pointValue,
               let sz = (obj.accessibilityAttributeValue(.size) as? NSValue)?.sizeValue {
                return NSRect(origin: pos, size: sz)
            }
            return .zero
        }
        func collect(_ element: AnyObject) {
            let id = ObjectIdentifier(element)
            guard visited.insert(id).inserted else { return }
            if let obj = element as? NSObject {
                let role = stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityRole))
                if role == NSAccessibility.Role.button.rawValue {
                    let title = stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityTitle))
                        ?? stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityLabel))
                        ?? ""
                    let frame = frameValue(obj)
                    if !title.isEmpty, !frame.isEmpty {
                        buttonFrames[title] = frame
                    }
                }
                let childrenSel = #selector(NSAccessibilityProtocol.accessibilityChildren)
                if obj.responds(to: childrenSel),
                   let children = obj.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children { collect(child as AnyObject) }
                }
            }
            if let view = element as? NSView {
                for subview in view.subviews { collect(subview) }
            }
        }
        collect(host)

        let overview = try XCTUnwrap(buttonFrames["总览"], "Missing sidebar button 总览: \(buttonFrames)")
        let vps = try XCTUnwrap(buttonFrames["服务器"], "Missing sidebar button 服务器: \(buttonFrames)")
        let account = try XCTUnwrap(buttonFrames["未登录"], "Missing footer account button 未登录: \(buttonFrames)")
        XCTAssertNotNil(buttonFrames["收起侧栏"])
        XCTAssertNil(buttonFrames["设置"], "设置 lives in the account menu")

        // AppKit accessibilityFrame uses bottom-left screen coordinates: higher on screen = larger minY.
        XCTAssertGreaterThan(overview.minY, vps.minY, "总览 should sit above 服务器")
        XCTAssertGreaterThan(vps.minY - account.maxY, 80, "The account row is pinned to the bottom")
    }

    @MainActor
    func testSidebarAccountStates() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        let session = CloudSession(email: "a.very.long.account.name@example.com", token: "t", secret: .generate(timezone: "UTC"))
        let active = CloudIdentity.active(session)
        let states: [(CloudIdentity?, String, String)] = [
            (nil, "登录后可多设备同步", "Sign in to sync"),
            (.signedOut(active.owner), "登录后可多设备同步", "Sign in to sync"),
            (.expired(active.owner), "登录已过期", "Sign-in expired"),
            (active, "已连接云端", "Cloud connected")
        ]
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            for (identity, chinese, english) in states {
                let cluster = ClusterManager(store: UsageStore(path: ":memory:"),
                                             credentials: ClusterCredentials(nodeID: "mac", nodeName: "Mac", cloud: identity))
                XCTAssertEqual(AccountStatusLine.text(cluster.cloud), tr(chinese, english))
                // 侧栏最窄 192，去掉两侧 12
                let row = SidebarAccountView(cloud: cluster.cloud, theme: theme, onLogin: {},
                                             onOpenSettings: { _ in }, onCheckUpdates: {}).frame(width: 168)
                let host = NSHostingView(rootView: row)
                XCTAssertLessThan(host.fittingSize.height, 52, "长邮箱不能换行")
            }
        }
    }

    @MainActor
    func testSettingsReplaceOverviewInsideExistingMainWindow() throws {
        let runtime = try makeRuntime()
        let router = WindowRouter(runtime: runtime, hooks: .init(
            applyActivationPolicy: { _ in }, activateApp: {}, presentMainWindow: { _ in }
        ))
        let controller = router.openMainWindow()
        let window = try XCTUnwrap(controller.window)
        defer { window.close() }
        let host = try XCTUnwrap(window.contentView as? NSHostingView<MainWorkspaceView>)
        window.setContentSize(MainWindowController.minimumSize)
        host.layoutSubtreeIfNeeded()
        XCTAssertFalse(host.descendants.contains { $0 is NSSecureTextField })

        runtime.model.onOpenSettings?(.accounts)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(router.mainWindow?.window === window)
        XCTAssertEqual(router.openRegularWindows, [controller.surfaceID])
        XCTAssertEqual(controller.model.destination, .init(section: .settings, settingsSection: .accounts))
        XCTAssertTrue(window.contentView === host)
        XCTAssertTrue(host.descendants.contains { $0 is NSSecureTextField })
    }

    @MainActor
    func testOpenUsageAndReceiptFollowLanguageWithoutResettingRange() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        let runtime = try makeRuntime()
        let counted = expectation(description: "receipt uses injected session counter")
        counted.assertForOverFulfill = false
        for section in [WorkspaceSection.usage, .receipt] {
            AppLanguage.current = .chinese
            runtime.model.language = .chinese
            let window = MainWindowModel(destination: WorkspaceDestination(section: section))
            let workspace = MainWorkspaceView(model: runtime.model, operations: runtime.operations, windowModel: window,
                                              cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi,
                                              settingsModel: SettingsWindowModel(), updater: runtime.updater,
                                              receiptSessionCounter: { start, end in
                XCTAssertLessThanOrEqual(start, end)
                counted.fulfill()
                return 0
            })
            let host = render(workspace, size: MainWindowController.defaultSize, section.rawValue)
            func rangePicker() throws -> NSSegmentedControl {
                try XCTUnwrap(host.descendants.compactMap { $0 as? NSSegmentedControl }
                    .first { $0.segmentCount == 4 })
            }
            let picker = try rangePicker()
            XCTAssertEqual(picker.label(forSegment: 0), "日")
            picker.selectedSegment = 2
            picker.sendAction(picker.action, to: picker.target)
            for language in [AppLanguage.english, .chinese] {
                AppLanguage.current = language
                runtime.model.language = language
                host.layoutSubtreeIfNeeded()
                let updated = try rangePicker()
                XCTAssertEqual(updated.label(forSegment: 0), language == .english ? "Day" : "日", section.rawValue)
                XCTAssertEqual(updated.selectedSegment, 2, section.rawValue)
            }
        }
        wait(for: [counted], timeout: 3)
    }

    @MainActor
    func testReceiptExportPathChangesWithLanguage() {
        let receipt = UsageReceipt.make(range: .day, usage: [:], modelCategories: [:], sessions: 0, table: [:])
        var view = ReceiptView(theme: theme, clusterEnabled: false, language: .chinese)
        let chinese = view.exportURL(for: receipt, seed: 42)
        view.language = .english
        XCTAssertNotEqual(view.exportURL(for: receipt, seed: 42), chinese)
    }

    @MainActor
    func testNavigationClearsUnrelatedDestinationFields() {
        let window = MainWindowModel(destination: .init(section: .usage, provider: "gemini"))
        window.selectSection(.usage)
        XCTAssertEqual(window.destination.provider, "gemini")
        window.navigate(to: .init(section: .settings, settingsSection: .accounts))
        XCTAssertEqual(window.destination, .init(section: .settings, settingsSection: .accounts))
        window.selectSection(.mesh)
        XCTAssertEqual(window.destination, .init(section: .mesh))
        window.selectSection(.usage)
        XCTAssertEqual(window.destination, .init(section: .usage, provider: "claude"))
    }

    @MainActor
    func testOverviewDestinations() throws {
        let runtime = try makeRuntime()
        var selected: WorkspaceDestination?
        let view = OverviewWorkspaceView(model: runtime.model, mesh: runtime.mesh, kiwi: runtime.kiwi,
                                         theme: theme) { selected = $0 }
        for provider in ["claude", "codex", "gemini"] {
            view.selectProvider(provider)
            XCTAssertEqual(selected, WorkspaceDestination(section: .usage, provider: provider))
        }
        view.select(.sessions, sessionID: "one")
        XCTAssertEqual(selected, WorkspaceDestination(section: .sessions, sessionID: "one"))
        for section in [WorkspaceSection.mesh, .screen, .vps] {
            view.select(section)
            XCTAssertEqual(selected, WorkspaceDestination(section: section))
        }
    }

    @MainActor
    func testSessionFilterSelectionAndDisabledState() {
        let model = PanelModel()
        let window = MainWindowModel(destination: WorkspaceDestination(section: .sessions))
        var root = session("root", live: false)
        root.children = [session("child"), session("finished", live: false)]
        model.agentSessions = [session("old", live: false), root]
        let view = SessionsWorkspaceView(model: model, windowModel: window, history: .empty, theme: theme,
                                         localID: "local", localName: "", nodes: [])
        let live = view.roots(liveOnly: true)
        XCTAssertEqual(live.map(\.id), ["root"])
        XCTAssertEqual(live.first?.children.map(\.id), ["child"])
        XCTAssertEqual(view.roots(liveOnly: false).map(\.id), ["root", "old"], "开着的会话排在已结束的前面")
        XCTAssertEqual(view.selectedSession(in: view.roots(liveOnly: false))?.id, "root")
        view.select(root.children[0])
        XCTAssertEqual(window.destination.sessionID, "child")
        XCTAssertEqual(view.selectedSession(in: live)?.id, "child")
        let size = NSSize(width: 588, height: 500)
        render(view, size: size, "selected subagent")
        model.agentSessions = [session("replacement")]
        XCTAssertEqual(view.selectedSession(in: view.roots(liveOnly: true))?.id, "replacement")
        model.agentSessionsEnabled = false
        XCTAssertTrue(view.roots(liveOnly: false).isEmpty)
        let host = render(view, size: size, "disabled sessions")
        XCTAssertEqual(host.descendants.compactMap { $0 as? NSSegmentedControl }.first?.isEnabled, false)
    }

    @MainActor
    func testLiveFilterDefaultsToLiveChildOfFinishedParent() throws {
        let model = PanelModel()
        let window = MainWindowModel(destination: WorkspaceDestination(section: .sessions))
        var root = session("root", live: false)
        root.children = [session("child")]
        model.agentSessions = [root]
        var inspected: String?
        model.onInspectSession = { session, _, _ in inspected = session.id }
        let view = SessionsWorkspaceView(model: model, windowModel: window, history: .empty, theme: theme,
                                         localID: "local", localName: "", nodes: [])
        let host = render(view, size: NSSize(width: 588, height: 500), "live filter")
        XCTAssertEqual(inspected, "root")
        let picker = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSegmentedControl }.first)
        picker.selectedSegment = 1
        picker.sendAction(picker.action, to: picker.target)
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(inspected, "child")
    }

    @MainActor
    func testAccountScopeChangesOnLogoutAccountSwitchAndClusterToggle() {
        let first = CloudSession(email: "first@example.com", token: "one", secret: .generate(timezone: "UTC"))
        let second = CloudSession(email: "second@example.com", token: "two", secret: .generate(timezone: "UTC"))
        let reset = CloudSession(email: first.email, token: "three", secret: .generate(timezone: "UTC"))
        let identity = CloudIdentity.active(first)
        let key = MainWorkspaceView.accountScopeKey(identity: identity, clusterEnabled: true)
        XCTAssertNotEqual(key, MainWorkspaceView.accountScopeKey(identity: .signedOut(identity.owner), clusterEnabled: true))
        XCTAssertNotEqual(key, MainWorkspaceView.accountScopeKey(identity: .active(second), clusterEnabled: true))
        XCTAssertNotEqual(key, MainWorkspaceView.accountScopeKey(identity: .active(reset), clusterEnabled: true))
        XCTAssertNotEqual(key, MainWorkspaceView.accountScopeKey(identity: identity, clusterEnabled: false))
    }

    @MainActor
    func testLiveRefreshDeliversRunningInspectionAndCoalescesPendingUpdates() {
        let started = expectation(description: "first parse started")
        let release = DispatchSemaphore(value: 0)
        var parses = 0
        let monitor = AgentSessionMonitor { session in
            parses += 1
            if parses == 1 {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
            }
            return SessionInspection(metrics: session.metrics, steps: [], totalStepCount: parses)
        }
        let window = UUID()
        var live = session("live")
        var deliveries: [Int] = []
        let latest = expectation(description: "latest refresh delivered")
        for version in 1...3 {
            live.metrics.totalTokens = version
            monitor.inspect(session: live, consumer: window) { result in
                deliveries.append(version)
                XCTAssertEqual(result.metrics.totalTokens, version)
                XCTAssertEqual(result.totalStepCount, deliveries.count)
                if version == 3 { latest.fulfill() }
            }
            if version == 1 { wait(for: [started], timeout: 3) }
        }
        release.signal()
        wait(for: [latest], timeout: 3)
        XCTAssertEqual(deliveries, [1, 3])
    }

    @MainActor
    func testQueuedConsumerRunsBeforeSameSessionRefreshes() {
        let started = expectation(description: "first parse started")
        let release = DispatchSemaphore(value: 0)
        var parses = 0
        let monitor = AgentSessionMonitor { session in
            parses += 1
            if parses == 1 {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
            }
            return SessionInspection(metrics: session.metrics, steps: [], totalStepCount: parses)
        }
        let live = session("live")
        let other = expectation(description: "queued consumer parsed second")
        let refreshed = expectation(description: "coalesced refresh parsed third")
        monitor.inspect(session: live, consumer: "A") { XCTAssertEqual($0.totalStepCount, 1) }
        wait(for: [started], timeout: 3)
        monitor.inspect(session: session("other"), consumer: "B") { result in
            XCTAssertEqual(result.totalStepCount, 2)
            other.fulfill()
        }
        for _ in 0..<10 {
            monitor.inspect(session: live, consumer: "A") { result in
                XCTAssertEqual(result.totalStepCount, 3)
                refreshed.fulfill()
            }
        }
        release.signal()
        wait(for: [other, refreshed], timeout: 3)
    }

    @MainActor
    func testCancelDropsRunningAndQueuedInspectionsWithoutAffectingOtherWindows() {
        let started = expectation(description: "first window parsing")
        let release = DispatchSemaphore(value: 0)
        let monitor = AgentSessionMonitor { session in
            XCTAssertNotEqual(session.id, "queued")
            if session.id == "running" {
                started.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 3), .success)
            }
            return SessionInspection(metrics: session.metrics, steps: [])
        }
        let window = UUID()
        let other = expectation(description: "other window delivered")
        let resumed = expectation(description: "reopened window delivered")
        monitor.inspect(session: session("running"), consumer: window) { _ in XCTFail("Cancelled result") }
        wait(for: [started], timeout: 3)
        monitor.inspect(session: session("queued"), consumer: window) { _ in XCTFail("Cancelled follow-up") }
        monitor.inspect(session: session("other"), consumer: UUID()) { _ in other.fulfill() }
        monitor.cancelInspection(for: window)
        monitor.inspect(session: session("resumed"), consumer: window) { _ in resumed.fulfill() }
        release.signal()
        wait(for: [other, resumed], timeout: 3, enforceOrder: true)
    }

    @MainActor
    func testLatestSessionInspectionWins() {
        let monitor = AgentSessionMonitor()
        let window = UUID()
        let latest = expectation(description: "latest session loaded")
        monitor.inspect(session: session("/nonexistent/one"), consumer: window) { _ in
            XCTFail("Superseded inspection delivered")
        }
        monitor.inspect(session: session("/nonexistent/two"), consumer: window) { _ in latest.fulfill() }
        wait(for: [latest], timeout: 3)
    }

    @MainActor
    func testClearedInspectionCannotDeliverAfterRetry() {
        let monitor = AgentSessionMonitor()
        let target = session("/nonexistent/finished", live: false)
        let retried = expectation(description: "inspection retried after clear")
        monitor.inspect(session: target) { _ in XCTFail("Cleared inspection delivered") }
        monitor.clearInspectionCache()
        monitor.inspect(session: target) { _ in retried.fulfill() }
        wait(for: [retried], timeout: 3)
    }

    @MainActor
    func testRemoteSessionDetailNeverInspectsLocalFiles() {
        var remote = session("/remote/path")
        remote.remoteDevice = "Mini"
        XCTAssertEqual(SessionDetailView.defaultTab(for: remote), .transcript)
        remote.transcript = [TranscriptEntry(id: "1", role: .assistant, title: "", text: "answer")]
        let model = PanelModel()
        model.agentSessions = [remote]
        model.onInspectSession = { _, _, _ in XCTFail("Remote inspection") }
        let window = MainWindowModel(destination: WorkspaceDestination(section: .sessions))
        window.isVisible = true
        let view = SessionsWorkspaceView(model: model, windowModel: window, history: .empty, theme: theme,
                                         localID: "local", localName: "", nodes: [])
        render(view, size: NSSize(width: 588, height: 500), "remote session")
    }

    @MainActor
    func testSessionInspectionResumesWhenWindowBecomesVisible() {
        let model = PanelModel()
        let window = MainWindowModel(destination: WorkspaceDestination(section: .sessions))
        window.isVisible = false
        model.agentSessions = [session("finished", live: false)]
        var requests = 0
        model.onInspectSession = { _, consumer, completion in
            XCTAssertEqual(consumer, AnyHashable(window.id))
            requests += 1
            // 模拟窗口隐藏时清理缓存，首次请求没有回调。
            if requests > 1 { completion(SessionInspection(metrics: SessionMetrics(), steps: [])) }
        }
        let view = SessionsWorkspaceView(model: model, windowModel: window, history: .empty, theme: theme,
                                         localID: "local", localName: "", nodes: [])
        let host = render(view, size: NSSize(width: 588, height: 500), "hidden sessions")
        func setVisible(_ visible: Bool) {
            window.isVisible = visible
            host.layoutSubtreeIfNeeded()
        }
        XCTAssertEqual(requests, 0)
        setVisible(true)
        XCTAssertEqual(requests, 1)
        setVisible(false)
        XCTAssertEqual(requests, 1)
        setVisible(true)
        XCTAssertEqual(requests, 2)
    }

    func testConcurrentSessionInspectionsBothComplete() {
        let monitor = AgentSessionMonitor()
        let completions = expectation(description: "both session details loaded")
        completions.expectedFulfillmentCount = 2
        for id in ["one", "two"] {
            monitor.inspect(session: session("/nonexistent/\(id)"), consumer: UUID()) { _ in completions.fulfill() }
        }
        wait(for: [completions], timeout: 3)
    }

    @MainActor
    func testScreenModeAndDisabledState() throws {
        let model = PanelModel()
        let view = ScreenWorkspaceView(model: model, operations: AsyncOperationStore(), theme: theme)
        let size = NSSize(width: 588, height: 500)
        model.deviceConnectionEnabled = false
        let disabled = render(view, size: size, "disabled screen")
        XCTAssertFalse(disabled.descendants.contains { $0 is NSSegmentedControl })
        model.deviceConnectionEnabled = true
        var mode: String?
        model.onSetMode = { mode = $0 }
        view.setMode("codex")
        XCTAssertEqual(mode, "codex")
        XCTAssertEqual(model.mode, "dashboard")
        model.mode = "codex"
        let enabled = render(view, size: size, "enabled screen")
        let picker = try XCTUnwrap(enabled.descendants.compactMap { $0 as? NSSegmentedControl }.first)
        XCTAssertEqual(picker.segmentCount, 4)
        XCTAssertEqual(picker.selectedSegment, 2)
    }

    @MainActor
    func testRegularDetailLayoutsFitTheNarrowestDetailPane() throws {
        let runtime = try makeRuntime()
        let size = NSSize(width: 586, height: 500)
        let nodes = ["local", "remote"].map { ClusterNodeRecord(nodeID: $0, name: $0) }
        var provider: String?
        let usage = UsageStatsView(provider: "claude", title: "Claude", pet: PixelPet.claude,
                                   accent: theme.controlAccent, theme: theme, clusterNodes: nodes,
                                   store: runtime.cluster.store, layout: .regular,
                                   onSelectProvider: { provider = $0 }, onBack: {})
        let host = render(usage, size: size, "usage")
        let pickers = host.descendants.compactMap { $0 as? NSSegmentedControl }
        XCTAssertEqual(pickers.map(\.segmentCount).sorted(), [3, 4])
        let selector = try XCTUnwrap(pickers.first { $0.segmentCount == 3 })
        selector.selectedSegment = 1
        selector.sendAction(selector.action, to: selector.target)
        XCTAssertEqual(provider, "codex")
        render(ReceiptView(theme: theme, clusterEnabled: false, store: runtime.cluster.store,
                           sessionCounter: { _, _ in 0 }), size: size, "receipt")
        render(MeshDetailView(mesh: runtime.mesh, panel: runtime.model, theme: theme,
                              layout: .regular, onBack: {}), size: size, "mesh")
        render(VpsDetailView(monitor: runtime.kiwi, theme: theme, onRename: { _, _ in },
                             layout: .regular, onBack: {}), size: size, "servers")
        render(SessionDetailView(session: session("one"), theme: theme, loadInspection: { _, _ in },
                                 layout: .regular, onBack: {}), size: NSSize(width: 314, height: 500), "session")
    }
}
