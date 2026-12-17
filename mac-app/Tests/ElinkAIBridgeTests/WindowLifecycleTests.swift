import AppKit
import XCTest
@testable import ElinkAIBridge

func makeWindowRuntime(defaults: UserDefaults, session: URLSession = .shared,
                       kiwiStop: @escaping (KiwiVMMonitor) -> Void = { $0.stop() }) -> AppRuntime {
    let store = UsageStore(path: ":memory:")
    let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
        nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil
    ))
    let usage = UsageFetcher(accounts: QuotaConfiguration(invalid: true), requestHandler: { _ in nil })
    var runtimeHooks = AppRuntime.Hooks()
    runtimeHooks.kiwiStop = kiwiStop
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
    return runtime
}

final class WindowLifecycleTests: XCTestCase {
    private var defaults: UserDefaults!
    private var policies: [NSApplication.ActivationPolicy] = []
    private var menuTitles: [String] = []
    private var mainPresentations: [NSWindow] = []
    private var minimized: NSWindow?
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
        let runtime = makeWindowRuntime(defaults: defaults, session: session)
        let hooks = WindowRouter.Hooks(
            applyActivationPolicy: { self.policies.append($0) },
            activateApp: { XCTFail("路由测试不应激活应用") },
            installMainMenu: { app, router in
                XCTAssertTrue(app === NSApplication.shared)
                self.menuTitles.append(AppMenu.makeMainMenu(target: router).items[1].title)
            },
            terminateApp: { self.terminations += 1 },
            globalHotKeyHooks: .init(register: { _, _ in .success(NSObject()) }, unregister: { _ in }),
            presentMainWindow: { window in
                XCTAssertFalse(window.isVisible)
                XCTAssertEqual(window.frameAutosaveName, "")
                self.mainPresentations.append(window)
            },
            presentSettingsWindow: { window in
                XCTAssertFalse(window.isVisible)
                XCTAssertEqual(window.frameAutosaveName, "")
                self.settingsPresentations += 1
            },
            isWindowMiniaturized: { self.settingsMiniaturized || $0 === self.minimized || $0.isMiniaturized },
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
        let first = router.openMainWindow()
        let second = router.openMainWindow(destination: WorkspaceDestination(section: .usage), createNew: true)
        defer { first.window?.close(); second.window?.close() }
        XCTAssertEqual(first.window?.title, "Elink AI — 总览")
        router.openSettings(nil)
        XCTAssertEqual(router.settingsWindow.window?.title, "设置")
        router.runtime.model.language = .english
        XCTAssertEqual(router.settingsWindow.window?.title, "Settings")
        XCTAssertEqual(first.window?.title, "Elink AI — Overview")
        XCTAssertEqual(second.window?.title, "Elink AI — Usage")
        router.runtime.model.language = .english
        router.runtime.model.language = .chinese
        XCTAssertEqual(menuTitles, ["文件", "File", "文件"])
        XCTAssertEqual(router.settingsWindow.window?.title, "设置")
        router.settingsWindow.close()
    }

    func testWorkspaceMenuTargetsMainWindowEvenWhenServicesAreDisabled() throws {
        let router = makeRouter()
        let model = router.runtime.model
        model.agentSessionsEnabled = false
        model.deviceConnectionEnabled = false
        model.overlay = .mesh
        let item = NSMenuItem()
        item.action = #selector(AppMenuActions.selectWorkspaceSection(_:))
        XCTAssertFalse(router.validateMenuItem(item))
        for section in WorkspaceSection.allCases {
            item.representedObject = section.rawValue
            XCTAssertTrue(router.validateMenuItem(item))
            router.selectWorkspaceSection(item)
            XCTAssertEqual(router.mainWindows.count, 1)
            XCTAssertEqual(router.mainWindows.values.first?.model.destination,
                           WorkspaceDestination(section: section, provider: section == .usage ? "claude" : nil))
            XCTAssertEqual(model.overlay, .mesh)
        }
        let controller = try XCTUnwrap(router.mainWindows.values.first)
        defer { controller.window?.close() }
        for invalid in ["unknown", 42] as [Any] {
            item.representedObject = invalid
            XCTAssertFalse(router.validateMenuItem(item))
            router.selectWorkspaceSection(item)
        }
        router.selectWorkspaceSection(nil)
        XCTAssertEqual(controller.model.destination.section, .screen)
        XCTAssertEqual(mainPresentations.count, 7)
    }

    func testSessionInspectionIsIndependentOfMainAndSettingsNavigation() {
        let router = makeRouter()
        let controller = router.openMainWindow()
        defer { controller.window?.close() }
        let model = router.runtime.model
        var closes = 0
        model.onCloseSessionInspection = { closes += 1 }
        model.inspectedSession = session
        router.openSettings(nil)
        router.settingsWindow.close()
        router.openReceipt(nil)
        XCTAssertEqual(model.overlay, .session(session))
        XCTAssertEqual(closes, 0)
        model.inspectedSession = nil
        XCTAssertEqual(closes, 1)
    }

    func testUsageMenuKeepsTheActiveProviderAndDefaultsToClaude() throws {
        let router = makeRouter()
        let item = NSMenuItem()
        item.representedObject = WorkspaceSection.usage.rawValue
        router.selectWorkspaceSection(item)
        let controller = try XCTUnwrap(router.mainWindows.values.first)
        defer { controller.window?.close() }
        XCTAssertEqual(controller.model.destination.provider, "claude")
        for provider in ["codex", "gemini"] {
            controller.model.destination.provider = provider
            router.selectWorkspaceSection(item)
            XCTAssertEqual(controller.model.destination, WorkspaceDestination(section: .usage, provider: provider))
        }
        router.openReceipt(nil)
        router.selectWorkspaceSection(item)
        XCTAssertEqual(controller.model.destination.provider, "claude")
    }

    func testMainWindowFocusAndLastClose() throws {
        let router = makeRouter()
        router.showMainWindow(nil)
        let first = try XCTUnwrap(router.mainWindows.values.first)
        let window = try XCTUnwrap(first.window)
        XCTAssertEqual(window.minSize, MainWindowController.minimumSize)
        XCTAssertEqual(window.contentView?.frame.size, MainWindowController.defaultSize)
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertTrue(window.styleMask.isSuperset(of: [.titled, .resizable, .miniaturizable, .closable]))
        XCTAssertFalse(window.isReleasedWhenClosed)
        let timer = try XCTUnwrap(router.runtime.uiPollTimer)
        router.newMainWindow(nil)
        let second = try XCTUnwrap(router.mainWindows.values.first { $0.id != first.id })
        XCTAssertEqual(router.lastFocusedMainWindowID, second.id)
        router.openReceipt(nil)
        XCTAssertEqual(second.model.destination.section, .receipt)
        first.windowDidBecomeKey(Notification(name: NSWindow.didBecomeKeyNotification, object: window))
        router.showMainWindow(nil)
        XCTAssertTrue(mainPresentations.last === window)
        let item = NSMenuItem()
        item.representedObject = WorkspaceSection.mesh.rawValue
        router.selectWorkspaceSection(item)
        XCTAssertEqual(first.model.destination.section, .mesh)
        XCTAssertEqual(second.model.destination.section, .receipt)
        XCTAssertEqual(router.runtime.activeSurfaces, [first.surfaceID, second.surfaceID])
        window.close()
        XCTAssertNil(first.window)
        XCTAssertEqual(router.lastFocusedMainWindowID, second.id)
        XCTAssertEqual(router.runtime.activeSurfaces, [second.surfaceID])
        XCTAssertEqual(router.openRegularWindows, [second.surfaceID])
        XCTAssertTrue(router.runtime.uiPollTimer === timer && timer.isValid)
        XCTAssertEqual(policies, [.accessory, .regular])
        second.window?.close()
        XCTAssertNil(router.lastFocusedMainWindowID)
        XCTAssertTrue(router.mainWindows.isEmpty)
        XCTAssertTrue(router.runtime.activeSurfaces.isEmpty)
        XCTAssertTrue(router.openRegularWindows.isEmpty)
        XCTAssertNil(router.runtime.uiPollTimer)
        XCTAssertFalse(timer.isValid)
        XCTAssertEqual(policies, [.accessory, .regular, .accessory])
    }

    @MainActor
    func testMinimizeAndCloseCancelOnlyTheAffectedWindowInspection() throws {
        let router = makeRouter()
        let first = router.openMainWindow()
        let second = router.openMainWindow(createNew: true)
        let window = try XCTUnwrap(first.window)
        defer { second.window?.close() }
        let monitor = router.runtime.sessionMonitor
        func waitForSecondWindow() {
            let delivered = expectation(description: "remaining window received result")
            monitor.inspect(session: session, consumer: second.id) { _ in delivered.fulfill() }
            wait(for: [delivered], timeout: 3)
        }
        monitor.inspect(session: session, consumer: first.id) { _ in XCTFail("Minimized window received result") }
        first.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        waitForSecondWindow()
        first.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        monitor.inspect(session: session, consumer: first.id) { _ in XCTFail("Closed window received result") }
        window.close()
        waitForSecondWindow()
    }

    func testMinimizeAndHideRestoreOnlyVisibleMainWindowsAndSettings() throws {
        let router = makeRouter()
        let first = router.openMainWindow()
        let second = router.openMainWindow(createNew: true)
        let a = try XCTUnwrap(first.window)
        let b = try XCTUnwrap(second.window)
        defer { a.close(); b.close(); router.settingsWindow.close() }
        let runtime = router.runtime
        first.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: a))
        XCTAssertEqual(runtime.activeSurfaces, [second.surfaceID])
        second.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: b))
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [first.surfaceID, second.surfaceID])
        let restore = Notification(name: NSWindow.didDeminiaturizeNotification, object: b)
        second.windowDidDeminiaturize(restore)
        XCTAssertEqual(runtime.activeSurfaces, [second.surfaceID])
        XCTAssertTrue(try XCTUnwrap(runtime.uiPollTimer).isValid)
        router.openSettings(nil)
        minimized = a
        let hide = Notification(name: NSApplication.didHideNotification)
        let unhide = Notification(name: NSApplication.didUnhideNotification)
        router.applicationDidHide(hide)
        second.windowDidDeminiaturize(restore)
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [.settings, first.surfaceID, second.surfaceID])
        router.applicationDidUnhide(unhide)
        XCTAssertEqual(runtime.activeSurfaces, [.settings, second.surfaceID])
        XCTAssertFalse(first.model.isVisible)
        XCTAssertTrue(second.model.isVisible)
        minimized = nil
        router.applicationDidHide(hide)
        router.applicationDidUnhide(unhide)
        XCTAssertEqual(runtime.activeSurfaces, router.openRegularWindows)
        XCTAssertTrue(first.model.isVisible && second.model.isVisible)
        XCTAssertTrue(try XCTUnwrap(runtime.uiPollTimer).isValid)
        XCTAssertEqual(policies, [.accessory, .regular])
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

    func testDockReopenPrefersMainThenSettingsAndCreatesMainWhenNeeded() throws {
        let router = makeRouter()
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: true))
        XCTAssertTrue(mainPresentations.isEmpty)
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        let window = try XCTUnwrap(mainPresentations.first)
        router.openSettings(nil)
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertEqual(mainPresentations.count, 2)
        XCTAssertTrue(mainPresentations.last === window)
        XCTAssertEqual(settingsPresentations, 1)
        window.close()
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertEqual(settingsPresentations, 2)
        XCTAssertTrue(router.mainWindows.isEmpty)
        router.settingsWindow.close()
        var refreshes = 0
        router.runtime.model.onRefreshAll = { refreshes += 1 }
        router.refreshUsage(nil)
        XCTAssertEqual(refreshes, 1)
        router.openGitHub(nil)
        XCTAssertEqual(openedURLs, [AppInfo.repoURL])
    }
}
