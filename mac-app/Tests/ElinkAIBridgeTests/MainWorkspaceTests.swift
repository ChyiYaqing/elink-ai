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

    private func session(_ id: String, live: Bool = true) -> AgentSession {
        AgentSession(id: id, kind: .claude, title: "Project \(id)", snippet: "", model: "Claude",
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
                let workspace = MainWorkspaceView(model: runtime.model, windowModel: window,
                                                  cluster: runtime.cluster, mesh: runtime.mesh, kiwi: runtime.kiwi)
                for size in sizes {
                    let host = render(workspace, size: size, "\(language) \(section) \(size)")
                    XCTAssertTrue(host.descendants.contains { $0 is NSSplitView }, section.rawValue)
                }
            }
        }
    }

    @MainActor
    func testNavigationBelongsToEachWindow() throws {
        let runtime = try makeRuntime()
        let first = MainWindowController(runtime: runtime, presentWindow: { _ in })
        let second = MainWindowController(runtime: runtime, isPrimary: false, presentWindow: { _ in })
        XCTAssertNotEqual(first.surfaceID, second.surfaceID)
        XCTAssertEqual(first.model.id, first.id)
        XCTAssertEqual(second.model.id, second.id)
        first.model.navigate(to: WorkspaceDestination(section: .usage, provider: "gemini"))
        second.model.navigate(to: WorkspaceDestination(section: .sessions, sessionID: "child"))
        first.model.selectSection(.usage)
        XCTAssertEqual(first.model.destination.provider, "gemini")
        first.model.selectSection(.mesh)
        XCTAssertEqual(first.model.destination, WorkspaceDestination(section: .mesh))
        XCTAssertEqual(second.model.destination, WorkspaceDestination(section: .sessions, sessionID: "child"))
        second.model.selectSection(.usage)
        XCTAssertEqual(second.model.destination, WorkspaceDestination(section: .usage, provider: "claude"))
        XCTAssertEqual(runtime.model.overlay, .none)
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
        let view = SessionsWorkspaceView(model: model, windowModel: window, theme: theme)
        let live = view.roots(liveOnly: true)
        XCTAssertEqual(live.map(\.id), ["root"])
        XCTAssertEqual(live.first?.children.map(\.id), ["child"])
        XCTAssertEqual(view.selectedSession(in: view.roots(liveOnly: false))?.id, "old")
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
        let view = SessionsWorkspaceView(model: model, windowModel: window, theme: theme)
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
        let view = ScreenWorkspaceView(model: model, theme: theme)
        let size = NSSize(width: 588, height: 500)
        model.deviceConnectionEnabled = false
        let disabled = render(view, size: size, "disabled screen")
        XCTAssertFalse(disabled.descendants.contains { $0 is NSSegmentedControl })
        model.deviceConnectionEnabled = true
        var mode: String?
        model.onSetMode = { mode = $0 }
        view.setMode("codex")
        XCTAssertEqual(mode, "codex")
        XCTAssertEqual(model.mode, "codex")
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
                           layout: .regular, onBack: {}), size: size, "receipt")
        render(MeshDetailView(mesh: runtime.mesh, panel: runtime.model, theme: theme,
                              layout: .regular, onBack: {}), size: size, "mesh")
        render(VpsDetailView(monitor: runtime.kiwi, theme: theme, onRename: { _, _ in },
                             layout: .regular, onBack: {}), size: size, "servers")
        render(SessionDetailView(session: session("one"), theme: theme, loadInspection: { _, _ in },
                                 layout: .regular, onBack: {}), size: NSSize(width: 314, height: 500), "session")
    }
}
