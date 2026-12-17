import AppKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class PopOutRoutingTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults = preferences
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
    }

    @MainActor
    func testHandoffKeepsPollingUntilLastWindowCloses() throws {
        var stops = 0
        let runtime = makeWindowRuntime(defaults: defaults, kiwiStop: { _ in stops += 1 })
        runtime.registerSurface(.popover)
        let timer = try XCTUnwrap(runtime.uiPollTimer)
        var events: [String] = []
        let router = WindowRouter(runtime: runtime, defaults: defaults, hooks: .init(
            applyActivationPolicy: { policy in
                if policy == .regular {
                    XCTAssertEqual(runtime.activeSurfaces.count, 2)
                    events.append("regular")
                }
            },
            activateApp: { XCTFail("不应激活应用") },
            closePopover: { popover in
                XCTAssertEqual(runtime.activeSurfaces.count, 2)
                popover.popoverDidClose(Notification(name: NSPopover.didCloseNotification))
                XCTAssertTrue(timer.isValid)
                events.append("close")
            },
            presentMainWindow: { window in
                XCTAssertFalse(window.isVisible)
                XCTAssertTrue(runtime.activeSurfaces.contains(.popover))
                XCTAssertTrue(runtime.uiPollTimer === timer)
                events.append("show")
            }
        ))
        let main = router.popOut()
        XCTAssertEqual(events, ["regular", "show", "close"])
        XCTAssertEqual(runtime.activeSurfaces, [main.surfaceID])
        XCTAssertEqual(router.openRegularWindows, [main.surfaceID])
        XCTAssertEqual(stops, 0)
        XCTAssertTrue(runtime.uiPollTimer === timer)
        main.window?.close()
        XCTAssertEqual(stops, 1)
        XCTAssertFalse(timer.isValid)
    }

    @MainActor
    func testPopOutRoutesAndIndependentWindows() throws {
        let runtime = makeWindowRuntime(defaults: defaults)
        var quits = 0
        let router = WindowRouter(runtime: runtime, defaults: defaults, hooks: .init(
            applyActivationPolicy: { _ in }, activateApp: { XCTFail("不应激活应用") },
            terminateApp: { quits += 1 }, presentMainWindow: { XCTAssertFalse($0.isVisible) }
        ))
        let first = router.popOut()
        let destinations: [WorkspaceDestination] = [
            .init(section: .overview), .init(section: .usage, provider: "claude"),
            .init(section: .usage, provider: "codex"), .init(section: .usage, provider: "gemini"),
            .init(section: .sessions, sessionID: "live-child"), .init(section: .receipt),
            .init(section: .mesh), .init(section: .vps), .init(section: .screen),
        ]
        let popOut = try XCTUnwrap(runtime.model.onPopOut)
        for destination in destinations {
            popOut(destination, false)
            XCTAssertEqual(first.model.destination, destination)
            XCTAssertEqual(router.mainWindows.count, 1)
            XCTAssertEqual(runtime.model.overlay, .none)
        }
        let second = router.popOut(to: .init(section: .receipt), createNew: true)
        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.model.destination, destinations.last)
        XCTAssertEqual(second.model.destination, .init(section: .receipt))
        XCTAssertEqual(runtime.activeSurfaces, [first.surfaceID, second.surfaceID])
        second.window?.close()
        first.window?.close()
        runtime.model.onQuitApp?()
        XCTAssertEqual(quits, 1)
    }

    func testOptionOpensANewWindow() {
        XCTAssertFalse(CompactPopoverView.shouldCreateNewWindow(modifierFlags: []))
        XCTAssertFalse(CompactPopoverView.shouldCreateNewWindow(modifierFlags: [.command, .shift]))
        XCTAssertTrue(CompactPopoverView.shouldCreateNewWindow(modifierFlags: [.option, .command]))
    }

    private func session(_ id: String, _ time: TimeInterval, live: Bool = false) -> AgentSession {
        AgentSession(id: id, kind: .claude, title: id, snippet: "", model: "Claude",
                     lastModified: Date(timeIntervalSince1970: time), isLive: live)
    }

    func testCompactSessionsPrioritizeLiveChildrenAndFallBackToRecentRoots() {
        var parent = session("parent", 100)
        parent.children = [session("child", 6, live: true), session("old", 200)]
        let roots = [parent, session("one", 1, live: true), session("two", 2, live: true),
                     session("three", 3, live: true), session("recent", 300)]
        XCTAssertEqual(CompactPopoverView.compactSessions(from: roots).map(\.id), ["child", "three", "two"])
        XCTAssertEqual(CompactPopoverView.compactSessions(from: roots, limit: 1).first?.id, "child")
        XCTAssertTrue(CompactPopoverView.compactSessions(from: roots, limit: -1).isEmpty)
        parent.children.removeFirst()
        let inactive = [parent, session("latest", 400), session("older", 0), session("other", 101)]
        XCTAssertEqual(CompactPopoverView.compactSessions(from: inactive).map(\.id), ["latest", "other", "parent"])
    }

    @MainActor
    func testOffscreenWidthsAndDeviceControls() throws {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        let runtime = makeWindowRuntime(defaults: defaults)
        let kiwi = KiwiVMMonitor(credentials: [.init(veid: "1", label: "Test", apiKey: "")], requestHandler: { _ in nil })
        let model = runtime.model
        model.agentSessionsEnabled = true
        model.agentSessions = [session("Process usage history", Date().timeIntervalSince1970, live: true)]
        model.claude.needsInput = true
        model.claude.primary.percent = 100
        model.codex = model.claude
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            model.language = language
            model.updatedText = AppRuntime.updatedText(nil)
            model.deviceBadge = tr("连接中", "Connecting")
            for gemini in [false, true] {
                model.gemini = gemini ? model.claude : AgentStatus()
                let width: CGFloat = gemini ? 600 : 440
                for enabled in [false, true] {
                    model.deviceConnectionEnabled = enabled
                    let view = CompactPopoverView(model: model, cluster: runtime.cluster, mesh: runtime.mesh, kiwi: kiwi)
                    let host = NSHostingView(rootView: view)
                    let size = host.fittingSize
                    XCTAssertEqual(size.width, width)
                    XCTAssertGreaterThan(size.height, 180)
                    XCTAssertLessThanOrEqual(size.height, model.panelMaxHeight)
                    host.frame = NSRect(origin: .zero, size: size)
                    host.layoutSubtreeIfNeeded()
                    let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
                    let document = try XCTUnwrap(scroll.documentView)
                    XCTAssertLessThanOrEqual(document.frame.width, scroll.contentSize.width)
                    let row = NSHostingController(rootView: view.providers(PanelTheme(.light)))
                    let available = scroll.contentSize.width - 6
                    let required = row.sizeThatFits(in: NSSize(width: available, height: 700))
                    XCTAssertLessThanOrEqual(required.width, available)
                    // 最长英文状态和三位百分比不应把卡片标题挤成两行。
                    let wide = row.sizeThatFits(in: NSSize(width: 900, height: 700))
                    XCTAssertEqual(required.height, wide.height, accuracy: 1)
                    let pickers = host.descendants.compactMap { $0 as? NSSegmentedControl }
                    XCTAssertEqual(pickers.map(\.segmentCount), enabled ? [4] : [])
                    for control in host.descendants where control is NSControl || control is NSScrollView {
                        let frame = host.convert(control.bounds, from: control)
                        XCTAssertGreaterThanOrEqual(frame.minX, 0)
                        XCTAssertLessThanOrEqual(frame.maxX, width)
                    }
                }
            }
        }
    }
}
