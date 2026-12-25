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
        let model = try await sampleModel()
        for scheme in [ColorScheme.light, .dark] {
            for size in [NSSize(width: 640, height: 500), NSSize(width: 1000, height: 650)] {
                let host = host(model, size: size, scheme: scheme)
                XCTAssertGreaterThan(host.fittingSize.width, 0)
                XCTAssertLessThanOrEqual(host.fittingSize.width, size.width)
                XCTAssertGreaterThanOrEqual(host.descendants.filter { $0 is NSScrollView }.count, 2)
                let popups = host.descendants.compactMap { $0 as? NSPopUpButton }
                XCTAssertEqual(popups.count, 3)
                let projects = try XCTUnwrap(popups.first { $0.itemArray.contains { $0.title.hasPrefix("同名工程") } })
                let duplicates = projects.itemArray.filter { $0.title.hasPrefix("同名工程") }
                XCTAssertEqual(duplicates.count, 2)
                XCTAssertEqual(Set(duplicates.map(\.title)).count, 2)
                XCTAssertTrue(duplicates.allSatisfy { $0.toolTip?.hasPrefix("/demo/") == true })
                for popup in popups {
                    let rect = host.convert(popup.bounds, from: popup)
                    XCTAssertEqual(rect.minX, 76, accuracy: 1)
                    XCTAssertEqual(rect.maxX, 234, accuracy: 1)
                }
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
        model.select(item.key)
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
    func testHistoryScreenshotsWhenRequested() async throws {
        guard let path = ProcessInfo.processInfo.environment["ELINK_HISTORY_SHOT"], !path.isEmpty else {
            throw XCTSkip("需要设置 ELINK_HISTORY_SHOT")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let browser = try await sampleModel()
        let search = try await sampleModel(keyword: "同步")
        let empty = try await sampleModel(empty: true)
        let key = try XCTUnwrap(browser.selected)
        var answering = HistoryChatCoordinator.Turn(source: key, prompt: "请用两句话列出接下来的工作。")
        answering.answer = "先确认审阅意见，再更新同步后的草稿。"
        answering.answerSentAt = answering.sentAt
        var failed = HistoryChatCoordinator.Turn(source: key, prompt: "继续检查这份草稿。")
        failed.running = false
        failed.error = "额度已用完，请稍后再试。"
        let cases: [(String, HistoryWorkspaceModel, Bool, HistoryChatCoordinator.Turn?)] = [
            ("list", browser, false, nil), ("search", search, false, nil), ("empty", empty, false, nil),
            ("chat-input", browser, true, nil), ("chat-replying", browser, true, answering),
            ("chat-error", browser, true, failed),
        ]
        for (name, model, chat, turn) in cases {
            for scheme in [ColorScheme.light, .dark] {
                let appearance = scheme == .dark ? "dark" : "light"
                let view = host(model, size: NSSize(width: 920, height: 580), scheme: scheme,
                                chat: chat, turn: turn)
                let image = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
                view.cacheDisplay(in: view.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: directory.appendingPathComponent("history-\(name)-\(appearance).png"))
            }
        }

    }

    @MainActor
    private func sampleModel(keyword: String = "", empty: Bool = false) async throws -> HistoryWorkspaceModel {
        let archive = try archive()
        let extra = (0..<11).map { n in
            session("long-\(n)", project: "/demo/" + String(repeating: "parent-\(n)-", count: 12)
                    + (n < 2 ? "/同名工程" : "/工程-" + String(repeating: "long-", count: 12) + "\(n)"),
                    updated: 1_789_000_000, title: "合成项目 \(n)")
        }
        let main = session("atlas", project: extra[0].projectDirectory ?? "/demo/atlas")
        if !empty {
            for item in [main, session("dispatch", provider: .codex, device: "mini", project: "/demo/dispatch",
                                       updated: 1_789_920_000, title: "整理导出任务的重试规则"),
                         session("library", provider: .grok, project: "/demo/library",
                                 updated: 1_789_850_000, title: "列出文档索引的验收步骤")] + extra {
                let texts = [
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

    @MainActor
    private func host(_ model: HistoryWorkspaceModel, size: NSSize, scheme: ColorScheme,
                      chat: Bool = false, turn: HistoryChatCoordinator.Turn? = nil)
        -> NSHostingView<some View> {
        let theme = PanelTheme(scheme, .graphite)
        let view = HistoryWorkspaceView(model: model, theme: theme, localID: "local", localName: "MacBook",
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
