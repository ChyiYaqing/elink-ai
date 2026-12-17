import AppKit
import XCTest
@testable import ElinkAIBridge

final class WindowLifecycleTests: XCTestCase {
    private var defaults: UserDefaults!
    private var policies: [NSApplication.ActivationPolicy] = []
    private var menuTitles: [String] = []
    private var settingsPresentations = 0
    private var settingsMiniaturized = false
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
        runtimeHooks.localIPv4 = { "192.0.2.1" }
        runtimeHooks.reloadSnapshot = { _ in }
        runtimeHooks.pollSessions = { _, completion in completion([]) }
        runtimeHooks.meshRefreshIfStale = { _ in }
        let runtime = AppRuntime(
            status: StatusService(usage: usage, store: store, cluster: cluster), usage: usage, cluster: cluster,
            link: LinkMonitor(store: store, nodeID: { "local" }),
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            kiwi: KiwiVMMonitor(credentials: [], requestHandler: { _ in nil }),
            port: 8765, updater: UpdateChecker(session: session, defaults: defaults),
            vpsStore: KiwiVMCredentialStore(store: store), hooks: runtimeHooks
        )
        runtime.updater.setAutomaticallyChecks(false)
        let hooks = WindowRouter.Hooks(
            applyActivationPolicy: { self.policies.append($0) },
            activateApp: { XCTFail("路由测试不应激活应用") },
            installMainMenu: { app, router in
                XCTAssertTrue(app === NSApplication.shared)
                self.menuTitles.append(AppMenu.makeMainMenu(target: router).items[1].title)
            },
            terminateApp: { self.terminations += 1 },
            presentSettingsWindow: { window in
                XCTAssertFalse(window.isVisible)
                XCTAssertEqual(window.frameAutosaveName, "")
                self.settingsPresentations += 1
            },
            isWindowMiniaturized: { self.settingsMiniaturized || $0.isMiniaturized },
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
        router.openSettings(nil)
        XCTAssertEqual(router.settingsWindow.window?.title, "设置")
        router.runtime.model.language = .english
        XCTAssertEqual(router.settingsWindow.window?.title, "Settings")
        router.runtime.model.language = .english
        router.runtime.model.language = .chinese
        XCTAssertEqual(menuTitles, ["文件", "File", "文件"])
        XCTAssertEqual(router.settingsWindow.window?.title, "设置")
        router.settingsWindow.close()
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
            model.overlay = .session(session)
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

    func testSessionInspectionClosesOnceOnExitAndSurvivesOpeningSettings() {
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

        let main = UISurfaceID.mainWindow(UUID())
        router.runtime.registerSurface(main)
        defer { router.runtime.unregisterSurface(main) }
        model.inspectedSession = session
        closes = 0
        router.openSettings(nil)
        XCTAssertEqual(closes, 0)
        router.settingsWindow.close()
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
        router.settingsWindow.close()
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

    func testSettingsReuseRoutingAndLastClose() throws {
        let router = makeRouter()
        router.openSettings(nil)
        let controller = router.settingsWindow
        let first = try XCTUnwrap(controller.window)
        XCTAssertEqual(first.contentView?.frame.size, NSSize(width: 720, height: 520))
        XCTAssertEqual(first.minSize, NSSize(width: 640, height: 460))
        XCTAssertFalse(first.isReleasedWhenClosed)
        XCTAssertEqual(controller.model.section, .general)
        router.runtime.model.onOpenSettings?(.network)
        XCTAssertEqual(controller.model.section, .network)
        XCTAssertTrue(first === controller.window)
        XCTAssertEqual(router.runtime.activeSurfaces, [.settings])
        XCTAssertEqual(router.openRegularWindows, [.settings])
        XCTAssertEqual(policies, [.accessory, .regular])

        controller.close()
        XCTAssertNil(controller.window)
        XCTAssertTrue(router.runtime.activeSurfaces.isEmpty)
        XCTAssertNil(router.runtime.uiPollTimer)
        XCTAssertTrue(router.openRegularWindows.isEmpty)
        XCTAssertEqual(policies, [.accessory, .regular, .accessory])
        XCTAssertEqual(terminations, 0)
        router.openSettings(nil)
        XCTAssertNotNil(controller.window)
        XCTAssertFalse(first === controller.window)
        XCTAssertEqual(controller.model.section, .network)
        controller.close()
    }

    func testMinimizingSettingsPausesPollingWithoutClosingTheWindow() throws {
        let router = makeRouter()
        router.setWindowCloseBehavior(.quitApp)
        router.openSettings(nil)
        let controller = router.settingsWindow
        let window = try XCTUnwrap(controller.window)
        let runtime = router.runtime
        let timer = try XCTUnwrap(runtime.uiPollTimer)
        runtime.model.deviceHost = "draft.local:9999"

        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [.settings])
        XCTAssertTrue(controller.window === window)
        XCTAssertEqual(policies, [.accessory, .regular])
        XCTAssertEqual(terminations, 0)

        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        XCTAssertEqual(runtime.activeSurfaces, [.settings])
        XCTAssertTrue(try XCTUnwrap(runtime.uiPollTimer).isValid)
        XCTAssertEqual(runtime.model.deviceHost, "draft.local:9999")
        XCTAssertEqual(policies, [.accessory, .regular])
        XCTAssertEqual(terminations, 0)
        controller.close()
        XCTAssertEqual(terminations, 1)
    }

    func testHidingAppPausesSettingsPollingWithoutClosingTheWindow() throws {
        let router = makeRouter()
        router.setWindowCloseBehavior(.quitApp)
        router.openSettings(nil)
        let controller = router.settingsWindow
        defer { controller.close() }
        let window = try XCTUnwrap(controller.window)
        let runtime = router.runtime
        let timer = try XCTUnwrap(runtime.uiPollTimer)
        let hide = Notification(name: NSApplication.didHideNotification, object: NSApplication.shared)
        let unhide = Notification(name: NSApplication.didUnhideNotification, object: NSApplication.shared)

        router.applicationDidHide(hide)
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [.settings])
        XCTAssertEqual(policies, [.accessory, .regular])
        XCTAssertEqual(terminations, 0)

        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        router.applicationDidUnhide(unhide)
        XCTAssertEqual(runtime.activeSurfaces, [.settings])
        XCTAssertTrue(try XCTUnwrap(runtime.uiPollTimer).isValid)

        settingsMiniaturized = true
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        router.applicationDidHide(hide)
        router.applicationDidUnhide(unhide)
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [.settings])
        XCTAssertEqual(terminations, 0)
    }

    func testSettingsBehaviorSyncAndQuitOnLastClose() {
        let router = makeRouter()
        AppBehaviorSettings.setDockVisibilityPolicy(.always, in: defaults)
        router.runtime.model.onOpenSettings?(.accounts)
        let model = router.settingsWindow.model
        XCTAssertEqual(model.section, .accounts)
        XCTAssertEqual(model.dockVisibilityPolicy, .always)
        model.selectDockVisibilityPolicy(.whileWindowsOpen)
        XCTAssertEqual(AppBehaviorSettings.dockVisibilityPolicy(in: defaults), .whileWindowsOpen)
        router.setDockVisibilityPolicy(.always)
        XCTAssertEqual(model.dockVisibilityPolicy, .always)
        router.setWindowCloseBehavior(.quitApp)
        XCTAssertEqual(model.windowCloseBehavior, .quitApp)
        router.setWindowCloseBehavior(.keepRunningInMenuBar)
        model.selectWindowCloseBehavior(.quitApp)
        XCTAssertEqual(AppBehaviorSettings.windowCloseBehavior(in: defaults), .quitApp)
        router.settingsWindow.close()
        XCTAssertEqual(terminations, 1)
        XCTAssertTrue(router.runtime.activeSurfaces.isEmpty)
        XCTAssertTrue(router.openRegularWindows.isEmpty)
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
        let model = router.settingsWindow.model
        for requestID in 1...3 {
            router.checkForUpdates(nil)
            XCTAssertEqual(model.section, .advanced)
            XCTAssertEqual(model.scrollAnchor, .updates)
            XCTAssertEqual(model.scrollRequestID, requestID)
            model.scrollAnchor = nil
        }
        XCTAssertEqual(router.runtime.activeSurfaces, [.settings])
        XCTAssertEqual(router.openRegularWindows, [.settings])
        router.settingsWindow.close()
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
        XCTAssertEqual(router.runtime.model.overlay, .receipt)
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertEqual(settingsPresentations, 2)
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: true))
        XCTAssertEqual(settingsPresentations, 2)
        XCTAssertEqual(presentations, 3)
        router.settingsWindow.close()
        var refreshes = 0
        router.runtime.model.onRefreshAll = { refreshes += 1 }
        router.refreshUsage(nil)
        XCTAssertEqual(refreshes, 1)
        router.openGitHub(nil)
        XCTAssertEqual(openedURLs, [AppInfo.repoURL])
    }
}
