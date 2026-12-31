import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class HistoryWorkspaceTests: XCTestCase {
    private func session(_ id: String, provider: HistoryProvider = .claude, device: String = "local",
                         project: String = "/demo/atlas", updated: Double = 1_790_000_000,
                         title: String = "同步草稿与审阅意见") -> HistorySession {
        HistorySession(key: HistoryKey(nodeID: device, provider: provider, sessionID: id), title: title,
                       projectDirectory: project, model: "Demo", startedAt: Date(timeIntervalSince1970: updated),
                       updatedAt: Date(timeIntervalSince1970: updated), continuedFrom: nil)
    }

    private func messages(_ texts: [String]) -> [HistoryMessage] {
        texts.enumerated().map { HistoryMessage(seq: $0.offset, role: $0.offset.isMultiple(of: 2) ? .user : .assistant,
                                                   sentAt: nil, text: $0.element) }
    }

    private func archive() throws -> HistoryArchive {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-ui-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return HistoryArchive(store: UsageStore(path: root.appendingPathComponent("usage.db").path))
    }

    @MainActor
    func testListShowsCleanTitleAndKeepsStoredOne() async throws {
        let archive = try archive()
        let stored = "me in ~ at Host on \u{E0A0} main"
        let saved = session("prompt", title: stored)
        _ = try archive.save(.init(session: saved, messages: messages([stored + "\n➜ ping host", "回答"])))
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        model.refresh()
        await model.listTask?.value
        XCTAssertEqual(model.rows.map { model.title(for: $0.session) }, ["ping host"])
        XCTAssertEqual(try archive.sessions().map(\.title), [stored])
    }

    @MainActor
    func testListShowsTotalAndHowManyMatch() async throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        AppLanguage.current = .chinese
        let archive = try archive()
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        let recent = AgentSession(id: "/demo/a.jsonl", kind: .claude, title: "", snippet: "", model: "", lastModified: Date())
        func count(_ recent: [AgentSession] = []) -> String? {
            model.countText(model.library(recent: recent, localID: "local"))
        }
        XCTAssertNil(count(), "没读完之前不显示")
        model.refresh()
        await model.listTask?.value
        XCTAssertNil(count())

        _ = try archive.save(.init(session: session("a"), messages: messages(["同步"])))
        _ = try archive.save(.init(session: session("b", provider: .codex), messages: messages(["其他"])))
        model.refresh()
        await model.listTask?.value
        XCTAssertEqual(count(), "共 2 条会话")
        XCTAssertEqual(count([recent]), "共 2 条会话", "已保存的近期会话不重复计数")
        model.filter.provider = .codex
        XCTAssertEqual(count(), "共 2 条会话", "新结果到之前，数字和条件要对得上")
        await model.listTask?.value
        XCTAssertEqual(count(), "找到 1 条，共 2 条会话")
        model.filter = .init()
        model.searchText = "没有这句话"
        await model.listTask?.value
        XCTAssertEqual(count(), "找到 0 条，共 2 条会话")
    }

    @MainActor
    func testFiltersGroupedCountsAndNavigationPastSearchLimit() async throws {
        let archive = try archive()
        let local = session("local")
        let remote = session("remote", provider: .codex, device: "remote", project: "/demo/other", updated: 1_790_000_001)
        let long = String(repeating: "草", count: 100_000) + "同步 50%_\\"
        let body = messages(Array(repeating: "同步 50%_\\", count: 205) + [long])
        _ = try archive.save(.init(session: local, messages: body))
        _ = try archive.save(.init(session: remote, messages: messages(["同步测试"])))
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        model.refresh()
        await model.listTask?.value
        XCTAssertEqual(model.rows.map(\.id), [remote.key, local.key])

        model.filter = .init(provider: .claude, nodeID: "local", project: "/demo/atlas")
        model.searchText = "同步"
        await model.listTask?.value
        XCTAssertEqual(model.rows.map(\.id), [local.key])
        XCTAssertEqual(model.rows.first?.hits, body.filter { $0.text.contains("同步") }.count)
        XCTAssertEqual(try archive.search("同步").count, 200)
        XCTAssertEqual(try archive.sessionHits("50%_\\").first?.count, 206)

        model.select(local.key)
        await model.detailTask?.value
        XCTAssertEqual(model.jump?.sequence, 0)
        for _ in 0..<205 { model.moveHit(by: 1) }
        XCTAssertEqual(model.currentHit, 205)
        XCTAssertEqual(model.jump?.sequence, 205)
        XCTAssertTrue(model.detail?.excerpts[205]?.contains("同步") == true)
        XCTAssertEqual(model.detail?.messages.last?.shortened?.count, 1500)
        model.moveHit(by: 1)
        XCTAssertEqual(model.currentHit, 205)
        model.moveHit(by: -1)
        XCTAssertEqual(model.currentHit, 204)

        let jump = model.jump
        _ = try archive.save(.init(session: local, messages: body + [
            HistoryMessage(seq: 206, role: .assistant, sentAt: nil, text: "附加同步内容")
        ]))
        model.refresh()
        await model.listTask?.value
        await model.detailTask?.value
        XCTAssertEqual(model.selected, local.key)
        XCTAssertEqual(model.currentHit, 204)
        XCTAssertEqual(model.jump, jump)
        XCTAssertEqual(model.detail?.hitSequences.last, 206)
        model.searchText = ""
        await model.listTask?.value
        await model.detailTask?.value
        XCTAssertNil(model.rows.first?.hits)
        XCTAssertNil(model.currentHit)
    }

    func testGroupedChineseSearchAgreesWithLinearScanAtArchiveScale() throws {
        let archive = try archive()
        let paragraph = String(repeating: "合成归档仅用于验证查询。", count: 33)
        var expected: [HistoryKey: Int] = [:]
        for index in 0..<40 {
            let item = session("archive-\(index)", updated: Double(index))
            let body = messages((0..<225).map { row in
                paragraph + ((row + index).isMultiple(of: 7) ? "同步完成。" : "结束。")
            })
            expected[item.key] = body.filter { $0.text.contains("同步") }.count
            _ = try archive.save(.init(session: item, messages: body))
        }
        let start = ContinuousClock.now
        let matches = try archive.sessionHits("同步")
        let duration = start.duration(to: .now)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: matches.map { ($0.session.key, $0.count) }), expected)
        XCTAssertEqual(matches.first?.session.key.sessionID, "archive-39")
        print("historyGroupedSearch=\(duration)")
    }

    @MainActor
    func testDebounceAndDiscardsLateResult() async {
        let oldSession = session("old")
        let newSession = session("new")
        let began = expectation(description: "旧查询已开始")
        var oldReply: CheckedContinuation<HistoryWorkspaceModel.Listing, Never>?
        var queries: [String] = []
        let model = HistoryWorkspaceModel(reader: .init(list: { keyword, _ in
            queries.append(keyword)
            if keyword == "旧" {
                return await withCheckedContinuation {
                    oldReply = $0
                    began.fulfill()
                }
            }
            return .init(allSessions: [newSession], rows: [.init(session: newSession)])
        }, detail: { _, _ in .init(messages: [], excerpts: [:]) }), debounceNanoseconds: 20_000_000)

        model.searchText = "草稿"
        model.searchText = "旧"
        let oldTask = model.listTask
        XCTAssertTrue(queries.isEmpty)
        await fulfillment(of: [began], timeout: 2)
        model.searchText = "新"
        await model.listTask?.value
        oldReply?.resume(returning: .init(allSessions: [oldSession], rows: [.init(session: oldSession)]))
        await oldTask?.value
        XCTAssertEqual(queries, ["旧", "新"])
        XCTAssertEqual(model.keyword, "新")
        XCTAssertEqual(model.rows.map(\.id), [newSession.key])
    }

    @MainActor
    func testEmptyStatesAndScanRefresh() async throws {
        let archive = try archive()
        let scannerHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let scanner = HistoryScanner(archive: archive, home: scannerHome, nodeID: "local")
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), scans: scanner.scanResults,
                                          debounceNanoseconds: 0)
        model.refresh()
        await model.listTask?.value
        XCTAssertEqual(model.emptyState, .firstScan)

        let first = expectation(description: "完成首轮扫描")
        let firstObserver = model.$allSessions.dropFirst().sink { _ in first.fulfill() }
        _ = try await Task.detached { try scanner.scan() }.value
        await fulfillment(of: [first], timeout: 2)
        await model.listTask?.value
        XCTAssertEqual(model.emptyState, .noSessions)
        firstObserver.cancel()

        let found = expectation(description: "扫描后更新列表")
        let foundObserver = model.$rows.first(where: { !$0.isEmpty }).sink { _ in found.fulfill() }
        let path = scannerHome.appendingPathComponent(".claude/projects/demo/synthetic.jsonl")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scannerHome) }
        try Data(("{\"type\":\"user\",\"entrypoint\":\"cli\",\"message\":{\"content\":\"合成对话\"}}\n").utf8).write(to: path)
        _ = try await Task.detached { try scanner.scan() }.value
        await fulfillment(of: [found], timeout: 2)
        foundObserver.cancel()

        // 没有变化的扫描不能让打开着的页面重绘
        await model.listTask?.value
        var redraws = 0
        let redrawObserver = model.objectWillChange.sink { redraws += 1 }
        let scanned = expectation(description: "无变化的扫描")
        let scanObserver = scanner.scanResults.dropFirst().receive(on: DispatchQueue.main).sink { _ in scanned.fulfill() }
        let idle = try await Task.detached { try scanner.scan() }.value
        XCTAssertEqual(idle.writes, 0)
        await fulfillment(of: [scanned], timeout: 2)
        XCTAssertEqual(redraws, 0)
        redrawObserver.cancel()
        scanObserver.cancel()

        model.searchText = "无匹配"
        await model.listTask?.value
        XCTAssertEqual(model.emptyState, .noResults)
    }

    func testHistoryMessageTimeUsesCalendarDayAndYear() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        func date(_ year: Int, _ day: Int) throws -> Date {
            try XCTUnwrap(calendar.date(from: DateComponents(year: year, month: 9, day: day, hour: 14, minute: 37)))
        }
        let now = try date(2026, 25)
        func label(_ date: Date) -> String {
            HistoryMessageTime.label(date, now: now, calendar: calendar, locale: Locale(identifier: "en_US"))
        }
        XCTAssertTrue(label(now).contains(":37"))
        XCTAssertFalse(label(now).contains("Sep"))
        XCTAssertTrue(label(try date(2026, 24)).contains("Sep"))
        XCTAssertFalse(label(try date(2026, 24)).contains("2026"))
        XCTAssertTrue(label(try date(2025, 24)).contains("2025"))
    }

    @MainActor
    func testHistoryViewFitsWorkspaceAtMinimumAndRegularSizes() async throws {
        let model = try await sampleModel(scale: true)
        XCTAssertEqual(model.allSessions.count, 501)
        XCTAssertEqual(Set(model.allSessions.compactMap(\.projectDirectory)).count, 46)
        for scheme in [ColorScheme.light, .dark] {
            for size in [NSSize(width: 640, height: 500), NSSize(width: 1000, height: 650)] {
                let host = host(model, size: size, scheme: scheme)
                XCTAssertGreaterThan(host.fittingSize.width, 0)
                XCTAssertLessThanOrEqual(host.fittingSize.width, size.width)
                XCTAssertGreaterThanOrEqual(host.descendants.filter { $0 is NSScrollView }.count, 2)
                for control in host.descendants where control is NSControl || control is NSScrollView {
                    let frame = host.convert(control.bounds, from: control)
                    XCTAssertGreaterThanOrEqual(frame.minX, -0.5)
                    XCTAssertLessThanOrEqual(frame.maxX, size.width + 0.5)
                }
            }
        }
    }

    @MainActor
    func testLongConversationScrollsToFirstMatchAndRefreshKeepsPosition() async throws {
        let archive = try archive()
        let item = session("long")
        let body = messages(Array(repeating: "编号之外的合成消息。", count: 1_000)
                            + [String(repeating: "文", count: 100_000) + "同步命中"]
                            + Array(repeating: "结尾合成消息。", count: 30))
        _ = try archive.save(.init(session: item, messages: body))
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        model.searchText = "同步命中"
        await model.listTask?.value
        let size = NSSize(width: 920, height: 580)
        let view = host(model, size: size, scheme: .light)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        open(item.key, in: model)
        await model.detailTask?.value
        func transcriptScroll() -> NSScrollView? {
            view.descendants.compactMap { $0 as? NSScrollView }.max { $0.frame.width < $1.frame.width }
        }
        for _ in 0..<30 {
            view.layoutSubtreeIfNeeded()
            if (transcriptScroll()?.documentVisibleRect.minY ?? 0) > 1_000 { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let scroll = try XCTUnwrap(transcriptScroll())
        let before = scroll.documentVisibleRect.minY
        XCTAssertGreaterThan(before, 1_000)
        XCTAssertEqual(model.currentHit, 1_000)
        XCTAssertTrue(model.detail?.excerpts[1_000]?.contains("同步命中") == true)
        model.refresh()
        await model.listTask?.value
        await model.detailTask?.value
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(scroll.documentVisibleRect.minY, before, accuracy: 1)
    }

    @MainActor
    func testOpeningConversationShowsNewestMessageAndRefreshKeepsPosition() async throws {
        let archive = try archive()
        let item = session("newest"), other = session("other")
        let markdown = "## 标题\n\n- 第一项\n- 第二项\n\n```swift\nlet a = 1\nlet b = 2\n```\n\n| 列 | 值 |\n|---|---|\n| 甲 | 乙 |"
        let bodies = (0..<1_100).map { $0 % 3 == 0 ? markdown : String(repeating: "长短不一的合成消息。", count: 1 + $0 % 40) }
        _ = try archive.save(.init(session: item, messages: messages(bodies)))
        _ = try archive.save(.init(session: other, messages: messages(bodies.reversed())))
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        model.refresh()
        await model.listTask?.value
        let size = NSSize(width: 920, height: 580)
        let view = host(model, size: size, scheme: .light)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        func transcript() throws -> NSScrollView {
            try XCTUnwrap(view.descendants.compactMap { $0 as? NSScrollView }
                .filter { $0.frame.height > 200 }.max { $0.frame.width < $1.frame.width })
        }
        func gap(_ scroll: NSScrollView) -> CGFloat {
            (scroll.documentView?.bounds.maxY ?? 0) - scroll.documentVisibleRect.maxY
        }
        for key in [item.key, other.key, item.key] {
            open(key, in: model)
            await model.detailTask?.value
            for _ in 0..<40 {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            let scroll = try transcript()
            XCTAssertGreaterThan(scroll.documentVisibleRect.minY, 1_000)
            XCTAssertLessThanOrEqual(gap(scroll), 24)
        }
        // 用户往上翻后，后台刷新不能把位置拉回末尾。
        let scroll = try transcript()
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.documentVisibleRect.minY - 900))
        scroll.reflectScrolledClipView(scroll.contentView)
        try await Task.sleep(nanoseconds: 100_000_000)
        let jump = model.jump
        model.refresh()
        await model.listTask?.value
        await model.detailTask?.value
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(model.jump, jump)
        XCTAssertGreaterThan(gap(scroll), 300)
    }

    func testChatInputGrowsToSixLinesThenScrolls() {
        let one = ChatPromptEditor.height(for: "", width: 500)
        let two = ChatPromptEditor.height(for: "第一行\n", width: 500)
        let six = ChatPromptEditor.height(for: String(repeating: "行\n", count: 5) + "行", width: 500)
        XCTAssertEqual(one, ChatPromptEditor.height(for: "一行", width: 500))
        XCTAssertGreaterThan(two, one)
        XCTAssertGreaterThan(six, two)
        XCTAssertEqual(ChatPromptEditor.height(for: String(repeating: "长", count: 50_000), width: 500), six, accuracy: 1)
        XCTAssertGreaterThan(ChatPromptEditor.height(for: String(repeating: "长", count: 60), width: 200),
                             ChatPromptEditor.height(for: String(repeating: "长", count: 60), width: 900))
    }

    @MainActor
    func testStreamingFollowsGrowthButDoesNotOverrideUpwardScroll() throws {
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 250, height: 100))
        let document = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 300))
        let probe = NSView()
        document.addSubview(probe)
        scroll.documentView = document
        let position = HistoryChatScrollPosition()
        position.probe = probe
        scroll.contentView.scroll(to: .zero)
        let bottomOffset = try XCTUnwrap(position.followOffset)
        document.setFrameSize(NSSize(width: 250, height: 350))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 50))
        XCTAssertNil(position.followOffset)
        XCTAssertEqual(position.stillFollowing(bottomOffset), bottomOffset)
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 150))
        XCTAssertNil(position.stillFollowing(bottomOffset))
    }

    @MainActor
    func testHiddenMarkdownLinkHitStillNavigatesWithVisibleExcerpt() async throws {
        let archive = try archive()
        let item = session("hidden-link")
        _ = try archive.save(.init(session: item, messages: messages([
            "合成提问", "打开 **[可见文字](https://example.test/hidden-path)** 查阅。"
        ])))
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        model.searchText = "hidden-path"
        await model.listTask?.value
        XCTAssertEqual(model.rows.first?.hits, 1)
        XCTAssertEqual(model.rows.first?.snippet, "打开 可见文字 查阅。")
        model.select(item.key)
        await model.detailTask?.value
        XCTAssertEqual(model.currentHit, 1)
        XCTAssertEqual(model.jump?.sequence, 1)
    }

    /// 非活动窗口会忽略第一次点击，测试又不能真的抢用户的焦点。
    private final class ActiveWindow: NSWindow {
        override var isKeyWindow: Bool { true }
    }

    @MainActor
    func testJumpShowsTheMatchedLineInsideLongMessages() async throws {
        let lines = (0..<300).map { $0 == 225 ? "独特词" : "行\($0)" }
        let wrapped = String(repeating: "会自动换行的 mixed text 说明。", count: 90)
        let cells = (0..<24).map { $0 == 20 ? "独特词" : "很长的单元格内容 \($0)" }.joined(separator: " | ")
        let paragraph = String(wrapped.prefix(1_100)) + "独特词" + String(wrapped.prefix(300))
        let filler = String(repeating: "其他内容\n", count: 60)
        let code = "```\n" + lines.joined(separator: "\n") + "\n```"
        let list = lines.map { "- " + $0 }.joined(separator: "\n")
        let wideCode = "```\n" + String(repeating: "x", count: 900) + "独特词" + String(repeating: "x", count: 300) + "\n```"
        let wideTable = "| \(cells) |\n|" + String(repeating: "---|", count: 24)
        // 粗体、行内代码和正文宽度不同，量错字体就会差出很多行
        let mixed = String(repeating: "**粗体 WWWW 文字** 和 `inline_code_iiii()`、*斜体* 与普通说明。", count: 60)
        let cases: [(String, [String])] = [
            ("代码", [filler, code, filler]), ("列表", [filler, list, filler]), ("长段落", [filler, paragraph, filler]),
            ("提问", [filler, filler, paragraph, filler]), ("宽代码", [filler, wideCode, filler]),
            ("宽表格", [filler, wideTable, filler]), ("折叠的长回答", [filler, wrapped + wrapped + "独特词", filler]),
            ("展开的长回答", [filler, mixed + "独特词" + mixed, filler]),
            ("连续切换", [filler, code, filler, list, filler]),
            ("用户滚走", [filler, code, filler, list, filler]),
            ("清空搜索", [filler, code, filler, list, filler]),
            ("横向滚动代码块", ["开头", wideCode, "间隔", wideCode]),
            ("折叠里拆在两格的词", [filler, "| 独特 | 词 |\n|---|---|\n| a | b |\n\n" + wrapped + wrapped + "独特词", filler]),
            ("拆在两格的词", [filler, "| 独特 | 词 |\n|---|---|\n| a | b |\n\n" + list, filler]),
            ("跳转途中多打空格", [filler, code, filler, code, filler]),
            // 这些符号用后备字体，行高算法不对就会越差越远
            ("后备字体", [filler, (0..<40).map { "log \($0)" }.joined(separator: "\n") + "\n独特词\n"
                + (0..<110).map { "⏺ नमस्ते \($0)" }.joined(separator: "\n"), filler]),
            ("折叠里带编号的步骤", [filler, wrapped + wrapped + "\n\n" + (1...14).map { "\($0). \($0 == 12 ? "重启服务" : "步骤")" }.joined(separator: "\n"), filler])
        ]
        for (name, texts) in cases {
            let archive = try archive()
            let item = session("long-hit")
            _ = try archive.save(.init(session: item, messages: messages(texts)))
            // 用 App 里真实的搜索延迟。清空搜索不能等它过去才停，那一项把延迟拉长，留出时间在新结果回来前检查
            let model = HistoryWorkspaceModel(reader: .init(archive: archive),
                                              debounceNanoseconds: name == "清空搜索" ? 1_000_000_000 : 200_000_000)
            model.searchText = name == "折叠里带编号的步骤" ? "12. 重启" : "独特词"
            await model.listTask?.value
            model.select(item.key)
            await model.detailTask?.value
            let view = host(model, size: NSSize(width: 760, height: name == "横向滚动代码块" ? 460 : 360), scheme: .light)
            let window = ActiveWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = view
            // 窗口要真的排上才收得到点击，放在屏幕外不打扰用户
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderBack(nil)
            defer { window.orderOut(nil); window.contentView = nil }
            // 没显示出来的窗口不会自己布局，等待时要主动触发
            func settle(_ seconds: Double) async throws {
                for _ in 0..<Int(seconds / 0.02) {
                    view.layoutSubtreeIfNeeded()
                    try await Task.sleep(nanoseconds: 20_000_000)
                }
            }
            // 锚点那一小块画面里要真的有搜索高亮的颜色
            func highlightIsVisible() throws -> Bool {
                guard let probe = view.descendants.first(where: { $0 is HistoryHitProbeView }) as? HistoryHitProbeView else { return false }
                let shown = probe.visibleRect.intersection(probe.hitRect)
                guard shown.height > 4, shown.width > 4 else { return false }
                let area = probe.convert(shown, to: view)
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let scale = CGFloat(image.pixelsWide) / view.bounds.width
                let top = view.isFlipped ? area.minY : view.bounds.height - area.maxY
                return stride(from: area.minX, to: area.maxX, by: 1).contains { x in
                    stride(from: top, to: top + area.height, by: 1).contains { y in
                        guard let color = image.colorAt(x: Int(x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB) else { return false }
                        return color.redComponent - color.greenComponent > 0.03
                    }
                }
            }
            if name == "连续切换" {
                try await settle(0.2)
                for step in [1, -1, 1] { model.moveHit(by: step) }
                try await settle(0.3)
                XCTAssertEqual(model.currentHit, 3)
            }
            if name == "跳转途中多打空格" {
                try await settle(0.3)
                model.moveHit(by: 1)
                try await Task.sleep(nanoseconds: 10_000_000)
                model.searchText = "独特词 "
                try await settle(0.4)
                XCTAssertEqual(model.currentHit, 3)
            }
            if name == "用户滚走" {
                try await settle(0.3)
                let probe = try XCTUnwrap(view.descendants.first { $0 is HistoryHitProbeView })
                // 代码块自己也是滚动区，要取最外层的对话列表
                var scroll = try XCTUnwrap(probe.enclosingScrollView)
                while let outer = scroll.enclosingScrollView { scroll = outer }
                model.moveHit(by: 1)
                // 只等跳转开始，不等它走完
                try await Task.sleep(nanoseconds: 10_000_000)
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
                try await settle(0.6)
                XCTAssertFalse(try highlightIsVisible(), "用户动手后还在自动滚动")
                continue
            }
            if name == "清空搜索" {
                try await settle(0.3)
                model.moveHit(by: 1)
                try await Task.sleep(nanoseconds: 10_000_000)
                model.searchText = ""
                // 已经发出的那次滚动，机器忙时要等列表下次排版才走完，所以不比位置，只看有没有继续找到命中行
                for _ in 0..<30 where model.keyword == "独特词" {
                    try await settle(0.02)
                    XCTAssertFalse(try highlightIsVisible(), "清空搜索后还在自动滚动")
                }
                await model.listTask?.value
                await model.detailTask?.value
                XCTAssertNil(model.currentHit)
                continue
            }
            if name == "横向滚动代码块" {
                try await settle(0.3)
                let first = try XCTUnwrap(view.descendants.first { $0 is HistoryHitProbeView }?.enclosingScrollView)
                let second = try XCTUnwrap(view.descendants.compactMap { $0 as? NSScrollView }.first {
                    $0 !== first && $0.enclosingScrollView != nil && $0.enclosingScrollView === first.enclosingScrollView
                })
                model.moveHit(by: 1)
                try await Task.sleep(nanoseconds: 10_000_000)
                NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: second)
                try await settle(0.5)
                XCTAssertEqual(second.documentVisibleRect.minX, 0, accuracy: 2, "用户在横向滚动，代码块还被拉走")
                continue
            }
            if name == "展开的长回答" {
                try await settle(0.3)
                let probe = try XCTUnwrap(view.descendants.first { $0 is HistoryHitProbeView } as? HistoryHitProbeView)
                XCTAssertEqual(probe.id, "1-false")
                let scroll = try XCTUnwrap(probe.enclosingScrollView)
                let height = try XCTUnwrap(scroll.documentView).bounds.height
                // 「展开全文」在卡片左下方，命中行往下约两行半
                let row = probe.convert(probe.hitRect, to: nil), left = scroll.convert(scroll.bounds, to: nil).minX + 40
                for offset in stride(from: CGFloat(40), through: 56, by: 4) where scroll.documentView!.bounds.height == height {
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(
                            with: type, location: NSPoint(x: left, y: row.minY - offset), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
                        try await settle(0.06)
                    }
                    try await settle(0.06)
                }
                XCTAssertGreaterThan(try XCTUnwrap(scroll.documentView).bounds.height, height + 300, "没有点到展开按钮")
                try await settle(0.3)
                XCTAssertTrue(view.descendants.contains { ($0 as? HistoryHitProbeView)?.id == "1-true" })
            }
            let deadline = Date().addingTimeInterval(3)
            repeat { try await settle(0.1) } while try !highlightIsVisible() && Date() < deadline
            XCTAssertTrue(try highlightIsVisible(), name)
            if let shot = ProcessInfo.processInfo.environment["ELINK_HISTORY_SHOT"], !shot.isEmpty {
                try FileManager.default.createDirectory(atPath: shot, withIntermediateDirectories: true)
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                try image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: shot).appendingPathComponent("hit-\(name).png"))
            }
        }
    }

    /// 量出来的高度要和正文实际画出来的一样，不然长文里会越差越远。
    @MainActor
    func testHitLineMatchesRenderedText() {
        for line in ["log line", "日志一行", "⏺ Bash(ls)", "नमस्ते दुनिया", "สวัสดี", "✅ 🚀 ok"] {
            for (spacing, font, swiftUIFont) in [(CGFloat(4), NSFont.systemFont(ofSize: 13), Font.system(size: 13)),
                                                 (0, .monospacedSystemFont(ofSize: 12, weight: .regular), .system(size: 12, design: .monospaced))] {
                let text = Array(repeating: line, count: 200).joined(separator: "\n") + "\n独特词"
                let height = NSHostingView(rootView: Text(text).font(swiftUIFont).lineSpacing(spacing).fixedSize()).fittingSize.height
                let marker = HistoryHitMarker(id: "1", text: AttributedString(text), keyword: "独特词", font: font, lineSpacing: spacing)
                XCTAssertEqual(marker.measure(CGSize(width: 500, height: height)).maxY, height, accuracy: 6, "\(line) \(spacing)")
            }
        }
    }

    /// 改窗口宽度时不能重排整段长文，只在跳转时量一次。
    @MainActor
    func testResizingDoesNotMeasureLongText() {
        let text = String(repeating: "很长的正文 long text。", count: 60_000) + "独特词"
        let probe = HistoryHitProbeView(marker: HistoryHitMarker(id: "1", text: AttributedString(text), keyword: "独特词"))
        let start = Date()
        for width in 400..<440 { probe.setFrameSize(NSSize(width: width, height: 10_000)); probe.layoutSubtreeIfNeeded() }
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.2)
    }

    @MainActor
    func testJumpToAnswerStillBeingWrittenDoesNotScrollThroughOldMessages() async throws {
        let archive = try archive()
        let item = session("streaming-hit")
        let old = String(repeating: "旧消息\n", count: 35)
        _ = try archive.save(.init(session: item, messages: messages(["独特词"] + Array(repeating: old, count: 30) + ["还在写的独特词"])))
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        model.searchText = "独特词"
        await model.listTask?.value
        model.select(item.key)
        await model.detailTask?.value
        var turn = HistoryChatCoordinator.Turn(source: item.key, prompt: "继续")
        turn.target = item.key
        turn.baseline = 31
        turn.running = true
        let view = host(model, size: NSSize(width: 760, height: 360), scheme: .light, chat: true, turn: turn)
        let window = ActiveWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        func settle(_ steps: Int) async throws {
            for _ in 0..<steps {
                view.layoutSubtreeIfNeeded()
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
        try await settle(20)
        let scroll = try XCTUnwrap(view.descendants.first { $0 is HistoryHitProbeView }?.enclosingScrollView)
        let top = scroll.documentVisibleRect.minY
        model.moveHit(by: 1)
        XCTAssertEqual(model.currentHit, 31)
        try await settle(40)
        XCTAssertEqual(scroll.documentVisibleRect.minY, top, accuracy: 2)
    }

    func testFilterCountsFollowOtherFiltersButIgnoreTheirOwn() {
        let sessions = [session("a", project: "/demo/x"), session("b", project: "/demo/y"),
                        session("c", provider: .codex, project: "/demo/x"),
                        session("d", provider: .codex, device: "mini", project: "/demo/x")]
        let local = sessions[0].key.nodeID
        let filter = HistoryWorkspaceModel.Filter(provider: .codex, nodeID: local)
        XCTAssertEqual(filter.counts(sessions, for: \.provider) { $0.key.provider }, [.claude: 2, .codex: 1])
        XCTAssertEqual(filter.counts(sessions, for: \.nodeID) { $0.key.nodeID }, [local: 1, "mini": 1])
        XCTAssertEqual(filter.counts(sessions, for: \.project) { $0.projectDirectory }, ["/demo/x": 1])
    }

    @MainActor
    func testProjectSearchTextDoesNotCoverTheIcons() throws {
        let panel = HistoryFilterPanel(filter: .constant(.init()), sessions: [], providers: [.claude], devices: [], projects: [],
                                       theme: PanelTheme(.light, .graphite), providerName: { $0.rawValue })
        let host = NSHostingView(rootView: panel)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 300)
        host.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSearchField }.first)
        let cell = try XCTUnwrap(field.cell as? NSSearchFieldCell)
        XCTAssertNil(cell.searchButtonCell, "无边框时系统图标会和文字重叠")
        XCTAssertNil(cell.cancelButtonCell)
        // 面板内边距 14，搜索框内边距 7，左侧还要放下图标
        XCTAssertGreaterThan(field.convert(field.bounds, to: host).minX, 14 + 7 + 10)
    }

    func testDeviceSymbolFollowsTheModelInTheName() {
        let symbol = { SessionsWorkspaceView.deviceSymbol(name: $0, local: $1) }
        XCTAssertEqual(symbol("示例的 MacBook Pro", false), "laptopcomputer")
        XCTAssertEqual(symbol("Demo’s Mac mini", true), "desktopcomputer")
        XCTAssertEqual(symbol("Demo’s iMac", false), "desktopcomputer")
        XCTAssertEqual(symbol("书房", true), "laptopcomputer")
        XCTAssertEqual(symbol("书房", false), "desktopcomputer")
    }

    @MainActor
    func testProjectPopoverKeyboardKeepsNativeTabTraversal() throws {
        var filter = HistoryWorkspaceModel.Filter()
        var didClose = false
        let panel = HistoryFilterPanel(filter: Binding(get: { filter }, set: { filter = $0 }),
                                       sessions: [session("one", project: "/demo/first"), session("two", project: "/demo/second")],
                                       providers: [.claude], devices: [],
                                       projects: HistoryFilterOption.projects(["/demo/first", "/demo/second"]),
                                       theme: PanelTheme(.light, .graphite), providerName: { $0.rawValue },
                                       close: { didClose = true })
        let host = NSHostingView(rootView: panel)
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 500)
        host.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSearchField }.first)
        let delegate = try XCTUnwrap(field.delegate)
        let editor = NSTextView()
        func command(_ selector: Selector) -> Bool {
            delegate.control?(field, textView: editor, doCommandBy: selector) ?? false
        }
        XCTAssertFalse(command(#selector(NSResponder.insertTab(_:))))
        XCTAssertTrue(command(#selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(command(#selector(NSResponder.moveDown(_:))))
        XCTAssertTrue(command(#selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(filter.project, "/demo/second")
        XCTAssertTrue(command(#selector(NSResponder.cancelOperation(_:))))
        XCTAssertTrue(didClose)
    }

    @MainActor
    func testReturnIgnoresCursorOnProjectHiddenByAnotherFilter() throws {
        final class Box: ObservableObject { @Published var filter = HistoryWorkspaceModel.Filter() }
        struct Host: View {
            @ObservedObject var box: Box
            let sessions: [HistorySession]
            var body: some View {
                HistoryFilterPanel(filter: $box.filter, sessions: sessions, providers: [.claude, .codex], devices: [],
                                   projects: HistoryFilterOption.projects(["/demo/first", "/demo/second"]),
                                   theme: PanelTheme(.light, .graphite), providerName: { $0.rawValue })
            }
        }
        let box = Box()
        let host = NSHostingView(rootView: Host(box: box, sessions: [
            session("one", project: "/demo/first"), session("two", provider: .codex, project: "/demo/second")
        ]))
        host.frame = NSRect(x: 0, y: 0, width: 300, height: 500)
        host.layoutSubtreeIfNeeded()
        let field = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSearchField }.first)
        func command(_ selector: Selector) {
            _ = field.delegate?.control?(field, textView: NSTextView(), doCommandBy: selector)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            host.layoutSubtreeIfNeeded()
        }
        command(#selector(NSResponder.moveDown(_:)))
        box.filter.provider = .codex
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        host.layoutSubtreeIfNeeded()
        command(#selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(box.filter.project, "/demo/second")
    }

    @MainActor
    func testProjectSearchReportsFinalFocus() throws {
        var focused: Bool?
        let search = HistoryProjectSearch(query: .constant(""), theme: PanelTheme(.light, .graphite), up: {}, down: {},
                                          submit: {}, close: {}, focusChanged: { focused = $0 })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 60), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: search)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func settle() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        let field = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSearchField }.first)
        let deadline = Date().addingTimeInterval(5)
        while focused != true, Date() < deadline { settle() }
        XCTAssertEqual(focused, true)
        // 鼠标点回搜索框时，AppKit 会在字段编辑器仍活动时发出一次结束编辑。
        field.delegate?.controlTextDidEndEditing?(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        settle()
        XCTAssertNotNil(field.currentEditor())
        XCTAssertEqual(focused, true)
        window.makeFirstResponder(nil)
        settle()
        XCTAssertEqual(focused, false)
    }

    @MainActor
    func testHistoryScreenshotsWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["ELINK_HISTORY_SHOT"], !path.isEmpty else {
            throw XCTSkip("需要设置 ELINK_HISTORY_SHOT")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let browser = try await sampleModel()
        let filtered = try await sampleModel()
        filtered.filter.provider = .claude
        filtered.filter.project = filtered.selectedSession?.projectDirectory
        await filtered.listTask?.value
        let search = try await sampleModel(keyword: "同步")
        let empty = try await sampleModel(keyword: "不存在的合成关键词")
        let markdown = try await sampleModel(markdown: true)
        for scheme in [ColorScheme.light, .dark] {
            let appearance = scheme == .dark ? "dark" : "light"
            let theme = PanelTheme(scheme, .graphite)
            func save<V: View>(_ view: NSHostingView<V>, as name: String) throws {
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("history-\(name)-\(appearance).png"))
            }
            for (name, model) in [("default", browser), ("filtered", filtered),
                                  ("search", search), ("no-results", empty), ("markdown", markdown)] {
                try save(host(model, size: NSSize(width: 1040, height: 820), scheme: scheme), as: name)
            }
            let projects = HistoryFilterOption.projects(HistoryFilterOption.recentProjectPaths(browser.allSessions))
            let panel = HistoryFilterPanel(filter: .constant(filtered.filter), sessions: browser.allSessions,
                                           providers: [.antigravity, .claude, .codex, .gemini, .grok],
                                           devices: [.init(id: "local", title: "MacBook", suffix: "本机", symbol: "laptopcomputer"),
                                                     .init(id: "mini", title: "Mac mini 工作站", symbol: "desktopcomputer"),
                                                     .init(id: "third", title: "someone-long-name’s MacBook Pro", symbol: "desktopcomputer")],
                                           projects: projects, theme: theme, providerName: { $0.rawValue.capitalized })
            let popover = NSHostingView(rootView: panel.environment(\.colorScheme, scheme))
            popover.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            popover.frame = NSRect(x: 0, y: 0, width: 300, height: 500)
            popover.layoutSubtreeIfNeeded()
            try save(popover, as: "popover")
            func input(_ text: String, _ status: HistoryChatCoordinator.Availability = .ready(resume: true),
                       running: Bool = false) -> some View {
                HistoryChatInput(text: .constant(text), availability: status,
                                 turn: running ? .init(source: filtered.rows[0].id, prompt: "问题") : nil,
                                 provider: "Claude", models: [.init(id: "opus", name: "Opus")],
                                 model: text.isEmpty ? nil : "opus", theme: theme, send: {}, stop: {})
            }
            let inputs = NSHostingView(rootView: VStack(spacing: 6) {
                input("")
                input("这份草稿还差哪一步？")
                input(String(repeating: "较长的提问会自动换行，输入框随之变高。", count: 9))
                input(String(repeating: "超过六行后在框内滚动。\n", count: 20))
                input("", running: true)
                input("", .terminal)
            }.frame(width: 780).background(theme.backgroundGradient).environment(\.colorScheme, scheme))
            inputs.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            inputs.frame = NSRect(x: 0, y: 0, width: 780, height: 700)
            inputs.layoutSubtreeIfNeeded()
            try save(inputs, as: "input")
        }
    }

    @MainActor
    private func sampleModel(keyword: String = "", empty: Bool = false, markdown: Bool = false, scale: Bool = false) async throws -> HistoryWorkspaceModel {
        let archive = try archive()
        let extra = (0..<43).map { n in
            session("long-\(n)", project: "/demo/" + String(repeating: "parent-\(n)-", count: 12)
                    + (n < 2 ? "/同名工程" : "/工程-" + String(repeating: "long-", count: 12) + "\(n)"),
                    updated: 1_789_000_000, title: "合成项目 \(n)")
        }
        let main = session("atlas", project: extra[0].projectDirectory ?? "/demo/atlas")
        if !empty {
            let scaleRows = scale ? (0..<454).map { index in
                session("scaled-\(index)", project: extra[index % extra.count].projectDirectory ?? "/demo", updated: 1_780_000_000)
            } : []
            for item in [main, session("dispatch", provider: .codex, device: "mini", project: "/demo/dispatch",
                                       updated: 1_789_920_000, title: "整理导出任务的重试规则"),
                         session("library", provider: .grok, project: "/demo/library",
                                 updated: 1_789_850_000, title: "列出文档索引的验收步骤"), session("paper", project: "/demo/paper", updated: 1_780_000_000)] + extra + scaleRows {
                let texts = markdown && item.key == main.key ? [
                    "请排版这份文档。", HistoryMarkdownTests.sample,
                    "长消息还能展开吗？", "~~~~text\n" + String(repeating: "长行", count: 25_000)
                ] : [
                    "请检查这次同步后，审阅意见和草稿是否还能逐条对应。",
                    "草稿与审阅意见按会话归组。设备恢复联网后，先更新列表，再根据消息序号定位原文。",
                    "同步失败时，能否在下次打开页面时看到最新结果？",
                    "可以。归档完成后会刷新列表，当前会话会保持选中。"
                ]
                let now = Date()
                let stamps = [now, Calendar.current.date(byAdding: .day, value: -1, to: now),
                              Date(timeIntervalSince1970: 1_700_000_000), nil]
                let rows = zip(messages(texts), stamps).map { message, stamp in
                    HistoryMessage(seq: message.seq, role: message.role, sentAt: stamp, text: message.text)
                }
                _ = try archive.save(.init(session: item, messages: rows))
            }
        }
        let model = HistoryWorkspaceModel(reader: .init(archive: archive), debounceNanoseconds: 0)
        if keyword.isEmpty { model.refresh() } else { model.searchText = keyword }
        await model.listTask?.value
        if !empty {
            model.select(main.key)
            await model.detailTask?.value
        }
        return model
    }

    private var page = MainWindowModel()

    /// 与点击列表里的一行相同
    @MainActor
    private func open(_ key: HistoryKey, in model: HistoryWorkspaceModel) {
        page.navigate(to: .init(section: .sessions, historyKey: key))
        model.select(key)
    }

    @MainActor
    private func host(_ model: HistoryWorkspaceModel, size: NSSize, scheme: ColorScheme,
                      chat: Bool = false, turn: HistoryChatCoordinator.Turn? = nil)
        -> NSHostingView<some View> {
        let theme = PanelTheme(scheme, .graphite)
        page = MainWindowModel(destination: .init(section: .sessions, historyKey: model.selected))
        let view = SessionsWorkspaceView(model: PanelModel(), windowModel: page, history: model, theme: theme,
                                        localID: "local", localName: "MacBook",
                                        nodes: [.init(nodeID: "mini", name: String(repeating: "Long Mac mini device name ", count: 8))],
                                        showChatPreview: chat, previewTurn: turn)
            .environment(\.colorScheme, scheme)
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        return host
    }
}
