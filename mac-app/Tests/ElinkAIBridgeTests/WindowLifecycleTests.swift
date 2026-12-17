import AppKit
import XCTest
@testable import ElinkAIBridge

final class WindowLifecycleTests: XCTestCase {
    private var defaults: UserDefaults!
    private var policies: [NSApplication.ActivationPolicy] = []
    private var menuTitles: [String] = []
    private var terminations = 0
    private var openedURLs: [URL] = []
    private let session = AgentSession(id: "one", kind: .claude, title: "Project", snippet: "", model: "Claude",
                                       lastModified: Date(), isLive: true)

    override func setUpWithError() throws {
        try super.setUpWithError()
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults = preferences
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
    }

    private func makeRouter(session: URLSession = .shared) -> WindowRouter {
        let store = UsageStore(path: ":memory:")
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil
        ))
        let usage = UsageFetcher(accounts: QuotaConfiguration(invalid: true), requestHandler: { _ in nil })
        var runtimeHooks = AppRuntime.Hooks()
        runtimeHooks.readClaudeToken = { nil }
        runtimeHooks.deviceConnectionEnabled = { false }
        let runtime = AppRuntime(
            status: StatusService(usage: usage, store: store, cluster: cluster), usage: usage, cluster: cluster,
            link: LinkMonitor(store: store, nodeID: { "local" }),
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: [], requestHandler: { _ in nil }),
            port: 8765, updater: UpdateChecker(session: session, defaults: defaults),
            vpsStore: KiwiVMCredentialStore(store: store), hooks: runtimeHooks
        )
        let hooks = WindowRouter.Hooks(
            applyActivationPolicy: { self.policies.append($0) },
            activateApp: { XCTFail("路由测试不应激活应用") },
            installMainMenu: { app, router in
                XCTAssertTrue(app === NSApplication.shared)
                self.menuTitles.append(AppMenu.makeMainMenu(target: router).items[1].title)
            },
            terminateApp: { self.terminations += 1 },
            openURL: { self.openedURLs.append($0); return true }
        )
        let router = WindowRouter(runtime: runtime, defaults: defaults, hooks: hooks)
        router.installMenuAndInitialPolicy(into: .shared)
        return router
    }

    func testPreferencesDefaultRoundTripAndRecoverFromUnknownValues() {
        XCTAssertEqual(AppBehaviorSettings.windowCloseBehavior(in: defaults), .keepRunningInMenuBar)
        XCTAssertEqual(AppBehaviorSettings.dockVisibilityPolicy(in: defaults), .whileWindowsOpen)
        AppBehaviorSettings.setWindowCloseBehavior(.quitApp, in: defaults)
        AppBehaviorSettings.setDockVisibilityPolicy(.always, in: defaults)
        XCTAssertEqual(defaults.string(forKey: "elink_window_close_behavior"), "quitApp")
        XCTAssertEqual(defaults.string(forKey: "elink_dock_visibility_policy"), "always")
        XCTAssertEqual(AppBehaviorSettings.windowCloseBehavior(in: defaults), .quitApp)
        XCTAssertEqual(AppBehaviorSettings.dockVisibilityPolicy(in: defaults), .always)
        defaults.set("unknown", forKey: AppBehaviorSettings.windowCloseBehaviorKey)
        defaults.set("unknown", forKey: AppBehaviorSettings.dockVisibilityPolicyKey)
        XCTAssertEqual(AppBehaviorSettings.windowCloseBehavior(in: defaults), .keepRunningInMenuBar)
        XCTAssertEqual(AppBehaviorSettings.dockVisibilityPolicy(in: defaults), .whileWindowsOpen)
    }

    func testPolicyMatrix() {
        for count in 0...2 {
            XCTAssertEqual(WindowRouter.desiredActivationPolicy(openRegularWindowCount: count, dockPolicy: .always),
                           .regular)
            XCTAssertEqual(WindowRouter.desiredActivationPolicy(openRegularWindowCount: count, dockPolicy: .whileWindowsOpen),
                           count == 0 ? .accessory : .regular)
        }
        for behavior in WindowCloseBehavior.allCases {
            XCTAssertEqual(WindowRouter.shouldTerminateWhenLastWindowCloses(closeBehavior: behavior, isTerminating: false),
                           behavior == .quitApp)
            XCTAssertFalse(WindowRouter.shouldTerminateWhenLastWindowCloses(closeBehavior: behavior, isTerminating: true))
        }
    }

    func testDefaultResidencyOnlySwitchesOnFirstOpenAndLastClose() {
        let router = makeRouter()
        XCTAssertEqual(policies, [.accessory])
        router.registerRegularWindow(.cloudAuth)
        XCTAssertEqual(policies, [.accessory, .regular])
        router.registerRegularWindow(.cloudAuth)
        let main = UISurfaceID.mainWindow(UUID())
        router.registerRegularWindow(main)
        XCTAssertEqual(router.openRegularWindows, [.cloudAuth, main])
        router.unregisterRegularWindow(.cloudAuth)
        XCTAssertEqual(router.openRegularWindows, [main])
        XCTAssertEqual(policies, [.accessory, .regular])
        router.unregisterRegularWindow(main)
        XCTAssertTrue(router.openRegularWindows.isEmpty)
        XCTAssertEqual(policies, [.accessory, .regular, .accessory])
        XCTAssertEqual(terminations, 0)
        XCTAssertTrue(router.runtime.activeSurfaces.isEmpty)
    }

    func testAlwaysShowsDockEvenBeforeOpeningAndAfterClosing() {
        AppBehaviorSettings.setDockVisibilityPolicy(.always, in: defaults)
        let router = makeRouter()
        XCTAssertEqual(policies, [.regular])
        router.registerRegularWindow(.cloudAuth)
        router.unregisterRegularWindow(.cloudAuth)
        XCTAssertEqual(policies, [.regular])
        XCTAssertEqual(terminations, 0)
    }

    func testChangingDockPolicyTakesEffectImmediately() {
        let router = makeRouter()
        router.setDockVisibilityPolicy(.always)
        XCTAssertEqual(AppBehaviorSettings.dockVisibilityPolicy(in: defaults), .always)
        XCTAssertEqual(policies, [.accessory, .regular])
        router.setDockVisibilityPolicy(.whileWindowsOpen)
        XCTAssertEqual(policies, [.accessory, .regular, .accessory])
        router.registerRegularWindow(.cloudAuth)
        router.setDockVisibilityPolicy(.always)
        router.setDockVisibilityPolicy(.whileWindowsOpen)
        XCTAssertEqual(policies, [.accessory, .regular, .accessory, .regular])
    }

    func testQuitOnLastCloseOnlyForRegisteredWindows() {
        let router = makeRouter()
        router.setWindowCloseBehavior(.quitApp)
        XCTAssertEqual(AppBehaviorSettings.windowCloseBehavior(in: defaults), .quitApp)
        XCTAssertFalse(router.applicationShouldTerminateAfterLastWindowClosed(.shared))
        router.unregisterRegularWindow(.cloudAuth)
        router.registerRegularWindow(.cloudAuth)
        router.registerRegularWindow(.settings)
        router.unregisterRegularWindow(.settings)
        XCTAssertEqual(terminations, 0)
        router.unregisterRegularWindow(.cloudAuth)
        router.unregisterRegularWindow(.cloudAuth)
        XCTAssertEqual(terminations, 1)
        XCTAssertEqual(policies, [.accessory, .regular])
    }

    func testExplicitQuitDoesNotTerminateAgainWhenWindowCloses() {
        let router = makeRouter()
        router.setWindowCloseBehavior(.quitApp)
        router.registerRegularWindow(.cloudAuth)
        router.quitApplication(nil)
        XCTAssertEqual(terminations, 1)
        router.unregisterRegularWindow(.cloudAuth)
        XCTAssertEqual(terminations, 1)
    }

    func testLanguageChangeReinstallsLocalizedMenuOncePerChange() {
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        defer { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        AppLanguage.current = .chinese
        let router = makeRouter()
        XCTAssertEqual(menuTitles, ["文件"])
        router.runtime.model.language = .english
        router.runtime.model.language = .english
        router.runtime.model.language = .chinese
        XCTAssertEqual(menuTitles, ["文件", "File", "文件"])
    }

    func testWorkspaceMenuRoutesEachSectionAndIgnoresInvalidValues() {
        let router = makeRouter()
        let model = router.runtime.model
        model.agentSessionsEnabled = true
        model.agentSessions = [session]
        model.deviceConnectionEnabled = true
        let expected: [WorkspaceSection: PanelOverlay] = [
            .overview: .none, .usage: .stats(provider: "claude"), .sessions: .none,
            .receipt: .receipt, .mesh: .mesh, .vps: .vps, .screen: .none,
        ]
        let item = NSMenuItem()
        for section in WorkspaceSection.allCases {
            model.overlay = .settings
            let targetsOverview = [WorkspaceSection.overview, .sessions, .screen].contains(section)
            model.pendingOverviewSection = targetsOverview ? nil : .overview
            item.representedObject = section.rawValue
            router.selectWorkspaceSection(item)
            XCTAssertEqual(model.overlay, expected[section])
            XCTAssertEqual(model.pendingOverviewSection, targetsOverview ? section : nil)
        }
        model.overlay = .mesh
        item.representedObject = "unknown"
        router.selectWorkspaceSection(item)
        item.representedObject = 42
        router.selectWorkspaceSection(item)
        router.selectWorkspaceSection(nil)
        XCTAssertEqual(model.overlay, .mesh)
    }

    func testWorkspaceMenuRequiresAvailableOverviewCards() {
        let router = makeRouter()
        let model = router.runtime.model
        let item = NSMenuItem()
        XCTAssertTrue(router.validateMenuItem(item))
        item.action = #selector(AppMenuActions.selectWorkspaceSection(_:))
        XCTAssertFalse(router.validateMenuItem(item))
        model.overlay = .receipt
        item.representedObject = WorkspaceSection.sessions.rawValue
        model.agentSessions = [session]
        model.agentSessionsEnabled = false
        XCTAssertFalse(router.validateMenuItem(item))
        router.selectWorkspaceSection(item)
        XCTAssertEqual(model.overlay, .receipt)
        XCTAssertNil(model.pendingOverviewSection)

        model.agentSessionsEnabled = true
        model.agentSessions = []
        XCTAssertFalse(router.validateMenuItem(item))
        router.selectWorkspaceSection(item)
        XCTAssertEqual(model.overlay, .receipt)
        XCTAssertNil(model.pendingOverviewSection)

        model.agentSessions = [session]
        XCTAssertTrue(router.validateMenuItem(item))
        router.selectWorkspaceSection(item)
        XCTAssertEqual(model.pendingOverviewSection, .sessions)

        item.representedObject = WorkspaceSection.screen.rawValue
        model.overlay = .receipt
        model.deviceConnectionEnabled = false
        XCTAssertFalse(router.validateMenuItem(item))
        router.selectWorkspaceSection(item)
        XCTAssertEqual(model.overlay, .receipt)
        XCTAssertEqual(model.pendingOverviewSection, .sessions)

        model.deviceConnectionEnabled = true
        XCTAssertTrue(router.validateMenuItem(item))
        router.selectWorkspaceSection(item)
        XCTAssertEqual(model.pendingOverviewSection, .screen)
    }

    func testSessionInspectionClosesOnceOnExitAndSurvivesSettingsBack() {
        let router = makeRouter()
        let model = router.runtime.model
        var closes = 0
        model.onCloseSessionInspection = { closes += 1 }
        let item = NSMenuItem()
        for section in [WorkspaceSection.overview, .usage, .receipt, .mesh, .vps] {
            model.inspectedSession = session
            closes = 0
            item.representedObject = section.rawValue
            router.selectWorkspaceSection(item)
            XCTAssertEqual(closes, 1, section.rawValue)
        }

        model.inspectedSession = session
        closes = 0
        router.openSettings(nil)
        XCTAssertEqual(closes, 0)
        model.showSettings = false
        XCTAssertEqual(model.overlay, .session(session))
        XCTAssertEqual(closes, 0)
        model.inspectedSession = nil
        XCTAssertEqual(closes, 1)

        model.inspectedSession = session
        router.openSettings(nil)
        XCTAssertEqual(closes, 1)
        item.representedObject = WorkspaceSection.receipt.rawValue
        router.selectWorkspaceSection(item)
        XCTAssertEqual(model.overlay, .receipt)
        XCTAssertEqual(closes, 2)
    }

    func testUsageMenuKeepsTheActiveProviderAndDefaultsToClaude() {
        let router = makeRouter()
        let item = NSMenuItem()
        item.representedObject = WorkspaceSection.usage.rawValue
        for provider in ["codex", "gemini"] {
            router.runtime.model.overlay = .stats(provider: provider)
            router.selectWorkspaceSection(item)
            XCTAssertEqual(router.runtime.model.overlay, .stats(provider: provider))
        }
        router.runtime.model.overlay = .vps
        router.selectWorkspaceSection(item)
        XCTAssertEqual(router.runtime.model.overlay, .stats(provider: "claude"))
    }

    func testUnattachedStatusButtonDoesNotStartPopoverPolling() {
        let router = makeRouter()
        let button = NSStatusBarButton(frame: .zero)
        XCTAssertNil(button.window)
        router.popover.show(relativeTo: button)
        XCTAssertFalse(router.runtime.activeSurfaces.contains(.popover))
        XCTAssertNil(router.runtime.uiPollTimer)
    }

    func testCheckForUpdatesTargetsSoftwareUpdateInSettings() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let requested = expectation(description: "check for updates")
        CloudAPIStub.handler = { _ in
            requested.fulfill()
            return (200, "[]")
        }
        defer { CloudAPIStub.handler = nil }
        let router = makeRouter(session: URLSession(configuration: config))
        router.checkForUpdates(nil)
        XCTAssertEqual(router.runtime.model.pendingSettingsTarget, .updates)
        XCTAssertEqual(router.runtime.model.overlay, .settings)
        wait(for: [requested], timeout: 2)
    }

    func testReopenAndMenuActionsWithoutAStatusButton() {
        let router = makeRouter()
        var presentations = 0
        router.statusBarButtonProvider = { presentations += 1; return nil }
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: true))
        XCTAssertEqual(presentations, 0)
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertEqual(presentations, 1)
        router.newMainWindow(nil)
        router.openReceipt(nil)
        XCTAssertEqual(router.runtime.model.overlay, .receipt)
        router.openSettings(nil)
        XCTAssertEqual(router.runtime.model.overlay, .settings)
        XCTAssertEqual(presentations, 4)
        var refreshes = 0
        router.runtime.model.onRefreshAll = { refreshes += 1 }
        router.refreshUsage(nil)
        XCTAssertEqual(refreshes, 1)
        router.openGitHub(nil)
        XCTAssertEqual(openedURLs, [AppInfo.repoURL])
    }
}
