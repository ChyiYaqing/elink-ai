import AppKit
import XCTest
@testable import ElinkAIBridge

func makeWindowRuntime(defaults: UserDefaults, session: URLSession = .shared,
                       updater: UpdateChecker? = nil,
                       terminals: SSHTerminalSessions = SSHTerminalSessions(command: { _, _ in ["/bin/cat"] }),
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
        port: 8765, updater: updater ?? UpdateChecker(session: session, defaults: defaults),
        vpsStore: KiwiVMCredentialStore(store: store), terminals: terminals, hooks: runtimeHooks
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
    private var terminations = 0
    private var openedURLs: [URL] = []
    private var confirmations: [[String]] = []
    private var popoverCloses = 0
    private var popoverClosesBeforeAsking: [Int] = []
    private var confirmsQuit = true
    private let session = AgentSession(id: "one", kind: .claude, title: "Project", snippet: "", model: "Claude",
                                       lastModified: Date(), isLive: true)

    override func setUpWithError() throws {
        try super.setUpWithError()
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults = preferences
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
    }

    private func makeRouter(session: URLSession = .shared, updater: UpdateChecker? = nil) -> WindowRouter {
        let runtime = makeWindowRuntime(defaults: defaults, session: session, updater: updater)
        let hooks = WindowRouter.Hooks(
            applyActivationPolicy: { self.policies.append($0) },
            activateApp: { XCTFail("路由测试不应激活应用") },
            installMainMenu: { app, router in
                XCTAssertTrue(app === NSApplication.shared)
                self.menuTitles.append(AppMenu.makeMainMenu(target: router).items[1].title)
            },
            terminateApp: { self.terminations += 1 },
            globalHotKeyHooks: .init(register: { _, _ in .success(NSObject()) }, unregister: { _ in }),
            closePopover: { self.popoverCloses += 1; $0.close() },
            presentMainWindow: { window in
                XCTAssertFalse(window.isVisible)
                XCTAssertEqual(window.frameAutosaveName, "")
                self.mainPresentations.append(window)
            },
            isWindowMiniaturized: { $0 === self.minimized || $0.isMiniaturized },
            openURL: { self.openedURLs.append($0); return true },
            confirmClosingTerminals: {
                self.popoverClosesBeforeAsking.append(self.popoverCloses)
                self.confirmations.append($0)
                return self.confirmsQuit
            }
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

    /// 确认只管紧接着的那次退出，下一轮事件循环就作废。
    private func nextTurn() {
        let turn = expectation(description: "下一轮")
        DispatchQueue.main.async { turn.fulfill() }
        wait(for: [turn], timeout: 5)
    }

    @MainActor
    private func openTerminal(in router: WindowRouter) throws -> SSHTerminalSessions {
        let terminals = router.runtime.terminals
        let server = SSHServer(name: "web", host: "203.0.113.7", user: "demo")
        try router.runtime.sshServers.save(server)
        terminals.open(server)
        addTeardownBlock { @MainActor in terminals.closeAll() }
        return terminals
    }

    @MainActor
    func testQuittingAsksOnlyWhileTerminalsAreOpen() {
        let router = makeRouter()
        XCTAssertEqual(router.applicationShouldTerminate(.shared), .terminateNow)
        XCTAssertTrue(confirmations.isEmpty)
    }

    @MainActor
    func testCancellingQuitKeepsTerminalsAndAsksAgain() throws {
        let router = makeRouter(), terminals = try openTerminal(in: router)
        confirmsQuit = false
        router.quitApplication(nil)
        XCTAssertEqual(router.applicationShouldTerminate(.shared), .terminateCancel)
        XCTAssertEqual(terminals.live.count, 1)
        router.quitApplication(nil)
        XCTAssertEqual(terminations, 2, "取消之后还能再退出")
        confirmsQuit = true
        XCTAssertEqual(router.applicationShouldTerminate(.shared), .terminateNow)
        XCTAssertEqual(confirmations, [["web"], ["web"]])
        XCTAssertEqual(popoverClosesBeforeAsking, [1, 2], "菜单栏面板会挡住弹窗，要先收起")
        XCTAssertTrue(terminals.live.isEmpty)
    }

    @MainActor
    func testRelaunchAsksOnceAndKeepsTerminalsIfItFails() throws {
        var relaunches = 0
        let updater = UpdateChecker(defaults: defaults, relaunch: { _ in
            relaunches += 1
            throw UpdateInstallError.relaunchFailed
        })
        let router = makeRouter(updater: updater), terminals = try openTerminal(in: router)
        confirmsQuit = false
        updater.relaunchInstalledUpdate()
        XCTAssertEqual(relaunches, 0)
        guard case .relaunchFailed = updater.installState else { return XCTFail("要留下重新启动的入口") }
        confirmsQuit = true
        updater.relaunchInstalledUpdate()
        XCTAssertEqual(relaunches, 1)
        XCTAssertEqual(terminals.live.count, 1, "没能重新启动，终端要还在")
        XCTAssertEqual(router.applicationShouldTerminate(.shared), .terminateNow)
        XCTAssertEqual(confirmations.count, 2, "刚答应过，不再问")
    }

    @MainActor
    func testClosingTheLastWindowAsksWhileItIsStillOpen() throws {
        let router = makeRouter(), terminals = try openTerminal(in: router)
        let controller = router.openMainWindow()
        let window = try XCTUnwrap(controller.window)
        XCTAssertTrue(controller.windowShouldClose(window), "关掉窗口只是留在菜单栏，不用问")
        XCTAssertTrue(confirmations.isEmpty)

        router.setWindowCloseBehavior(.quitApp)
        confirmsQuit = false
        XCTAssertFalse(controller.windowShouldClose(window))
        confirmsQuit = true
        XCTAssertTrue(controller.windowShouldClose(window))
        nextTurn()
        XCTAssertTrue(controller.windowShouldClose(window))
        XCTAssertEqual(confirmations.count, 3, "上次答应了但没退出，要重新问")
        window.close()
        XCTAssertEqual(terminations, 1)
        XCTAssertEqual(router.applicationShouldTerminate(.shared), .terminateNow)
        XCTAssertEqual(confirmations.count, 3)
        XCTAssertTrue(terminals.live.isEmpty)
    }

    @MainActor
    func testDeletingAServerClosesItsTerminal() throws {
        let router = makeRouter(), terminals = try openTerminal(in: router)
        nextTurn()
        XCTAssertEqual(terminals.live.count, 1, "启动时排队的空列表不能关掉它")
        try router.runtime.sshServers.remove(id: terminals.live[0].id)
        nextTurn()
        XCTAssertTrue(terminals.states.isEmpty)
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
        let main = UISurfaceID.mainWindow(UUID())
        router.registerRegularWindow(main)
        router.unregisterRegularWindow(main)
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
        defer { first.window?.close() }
        XCTAssertEqual(first.window?.title, "Elink AI — 总览")
        router.openSettings(nil)
        XCTAssertEqual(first.window?.title, "Elink AI — 设置")
        router.runtime.model.language = .english
        XCTAssertEqual(first.window?.title, "Elink AI — Settings")
        router.runtime.model.language = .english
        router.runtime.model.language = .chinese
        XCTAssertEqual(menuTitles, ["文件", "File", "文件"])
        XCTAssertEqual(first.window?.title, "Elink AI — 设置")
    }

    func testWorkspaceMenuTargetsMainWindowEvenWhenServicesAreDisabled() throws {
        let router = makeRouter()
        let model = router.runtime.model
        model.agentSessionsEnabled = false
        model.deviceConnectionEnabled = false
        let item = NSMenuItem()
        item.action = #selector(AppMenuActions.selectWorkspaceSection(_:))
        XCTAssertFalse(router.validateMenuItem(item))
        for section in WorkspaceSection.workspaceCases {
            item.representedObject = section.rawValue
            XCTAssertTrue(router.validateMenuItem(item))
            router.selectWorkspaceSection(item)
            XCTAssertEqual(router.mainWindow?.model.destination,
                           WorkspaceDestination(section: section, provider: section == .usage ? "claude" : nil))
        }
        let controller = try XCTUnwrap(router.mainWindow)
        defer { controller.window?.close() }
        for invalid in ["unknown", "settings", 42] as [Any] {
            item.representedObject = invalid
            XCTAssertFalse(router.validateMenuItem(item))
            router.selectWorkspaceSection(item)
        }
        router.selectWorkspaceSection(nil)
        XCTAssertEqual(controller.model.destination.section, WorkspaceSection.workspaceCases.last)
        XCTAssertEqual(mainPresentations.count, WorkspaceSection.workspaceCases.count)
    }

    func testEmbeddedSettingsRefreshExternalStateAndPreserveDrafts() {
        let router = makeRouter()
        let controller = router.openMainWindow()
        defer { controller.window?.close() }
        let model = router.runtime.model
        model.bridgeAddress = "http://192.0.2.99:8765/v1/status"
        model.claudeCredentialState = .configured
        model.deviceHost = "draft.local:9999"
        model.lighthouseURL = "https://draft.invalid"

        router.showSettings(section: .device)

        XCTAssertTrue(router.mainWindow === controller)
        XCTAssertEqual(model.bridgeAddress, "http://192.0.2.1:8765/v1/status")
        XCTAssertEqual(model.claudeCredentialState, .automatic)
        XCTAssertEqual(model.deviceHost, "draft.local:9999")
        XCTAssertEqual(model.lighthouseURL, "https://draft.invalid")
    }

    func testSettingsReplaceSessionDestinationAndProtectDraftsOnlyWhileSelected() {
        let router = makeRouter()
        let destination = WorkspaceDestination(section: .sessions, sessionID: session.id)
        let controller = router.openMainWindow(destination: destination)
        defer { controller.window?.close() }
        router.openSettings(nil)
        XCTAssertTrue(router.mainWindow === controller)
        XCTAssertEqual(controller.model.destination, .init(section: .settings, settingsSection: .general))
        XCTAssertTrue(router.runtime.isSettingsWindowOpen())
        router.settingsModel.section = .device
        XCTAssertEqual(controller.model.destination.settingsSection, .device)
        router.openReceipt(nil)
        XCTAssertFalse(router.runtime.isSettingsWindowOpen())
        XCTAssertEqual(controller.model.destination, .init(section: .receipt))
    }

    func testUsageMenuKeepsTheActiveProviderAndDefaultsToClaude() throws {
        let router = makeRouter()
        let item = NSMenuItem()
        item.representedObject = WorkspaceSection.usage.rawValue
        router.selectWorkspaceSection(item)
        let controller = try XCTUnwrap(router.mainWindow)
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
        let first = try XCTUnwrap(router.mainWindow)
        let window = try XCTUnwrap(first.window)
        XCTAssertEqual(window.minSize, MainWindowController.minimumSize)
        XCTAssertEqual(window.contentView?.frame.size, MainWindowController.defaultSize)
        XCTAssertTrue(window.collectionBehavior.contains(.fullScreenPrimary))
        XCTAssertTrue(window.styleMask.isSuperset(of: [.titled, .resizable, .miniaturizable, .closable]))
        XCTAssertFalse(window.isReleasedWhenClosed)
        let timer = try XCTUnwrap(router.runtime.uiPollTimer)
        router.openReceipt(nil)
        router.showMainWindow(nil)
        XCTAssertTrue(router.mainWindow === first)
        XCTAssertEqual(first.model.destination.section, .receipt)
        let item = NSMenuItem()
        item.representedObject = WorkspaceSection.mesh.rawValue
        router.selectWorkspaceSection(item)
        XCTAssertEqual(first.model.destination.section, .mesh)
        XCTAssertTrue(mainPresentations.allSatisfy { $0 === window })
        XCTAssertEqual(router.runtime.activeSurfaces, [first.surfaceID])
        XCTAssertEqual(router.openRegularWindows, [first.surfaceID])
        XCTAssertTrue(router.runtime.uiPollTimer === timer && timer.isValid)
        XCTAssertEqual(policies, [.accessory, .regular])
        window.close()
        XCTAssertNil(first.window)
        XCTAssertNil(router.mainWindow)
        XCTAssertTrue(router.runtime.activeSurfaces.isEmpty)
        XCTAssertTrue(router.openRegularWindows.isEmpty)
        XCTAssertNil(router.runtime.uiPollTimer)
        XCTAssertFalse(timer.isValid)
        XCTAssertEqual(policies, [.accessory, .regular, .accessory])
    }

    @MainActor
    func testMinimizeAndCloseCancelMainWindowInspection() throws {
        let router = makeRouter()
        let controller = router.openMainWindow()
        let window = try XCTUnwrap(controller.window)
        let monitor = router.runtime.sessionMonitor
        func waitForOtherConsumer() {
            let delivered = expectation(description: "other consumer received result")
            monitor.inspect(session: session, consumer: UUID()) { _ in delivered.fulfill() }
            wait(for: [delivered], timeout: 3)
        }
        monitor.inspect(session: session, consumer: controller.id) { _ in XCTFail("Minimized window received result") }
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        XCTAssertFalse(controller.model.isVisible)
        waitForOtherConsumer()
        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        XCTAssertTrue(controller.model.isVisible)
        monitor.inspect(session: session, consumer: controller.id) { _ in XCTFail("Closed window received result") }
        window.close()
        waitForOtherConsumer()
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
        let controller = try XCTUnwrap(router.mainWindow)
        let first = try XCTUnwrap(controller.window)
        XCTAssertEqual(controller.model.destination, .init(section: .settings, settingsSection: .general))
        router.runtime.model.onOpenSettings?(.network)
        XCTAssertEqual(router.settingsModel.section, .network)
        XCTAssertEqual(controller.model.destination, .init(section: .settings, settingsSection: .network))
        XCTAssertTrue(first === router.mainWindow?.window)
        XCTAssertEqual(router.runtime.activeSurfaces, [controller.surfaceID])
        XCTAssertEqual(router.openRegularWindows, [controller.surfaceID])
        XCTAssertEqual(policies, [.accessory, .regular])

        first.close()
        XCTAssertNil(router.mainWindow)
        XCTAssertFalse(router.runtime.isSettingsWindowOpen())
        XCTAssertTrue(router.runtime.activeSurfaces.isEmpty)
        XCTAssertNil(router.runtime.uiPollTimer)
        XCTAssertTrue(router.openRegularWindows.isEmpty)
        XCTAssertEqual(policies, [.accessory, .regular, .accessory])
        XCTAssertEqual(terminations, 0)
        router.openSettings(nil)
        let reopened = try XCTUnwrap(router.mainWindow)
        XCTAssertNotNil(reopened.window)
        XCTAssertFalse(first === reopened.window)
        XCTAssertEqual(reopened.model.destination, .init(section: .settings, settingsSection: .network))
        reopened.window?.close()
    }

    func testMinimizingSettingsPausesPollingWithoutClosingTheWindow() throws {
        let router = makeRouter()
        router.setWindowCloseBehavior(.quitApp)
        router.openSettings(nil)
        let controller = try XCTUnwrap(router.mainWindow)
        let window = try XCTUnwrap(controller.window)
        let runtime = router.runtime
        let timer = try XCTUnwrap(runtime.uiPollTimer)
        runtime.model.deviceHost = "draft.local:9999"
        runtime.model.lighthouseURL = "https://draft.invalid"

        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [controller.surfaceID])
        XCTAssertTrue(controller.window === window)
        XCTAssertEqual(policies, [.accessory, .regular])
        XCTAssertEqual(terminations, 0)

        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        XCTAssertEqual(runtime.activeSurfaces, [controller.surfaceID])
        XCTAssertTrue(try XCTUnwrap(runtime.uiPollTimer).isValid)
        XCTAssertEqual(runtime.model.deviceHost, "draft.local:9999")
        XCTAssertEqual(runtime.model.lighthouseURL, "https://draft.invalid")
        XCTAssertEqual(policies, [.accessory, .regular])
        XCTAssertEqual(terminations, 0)
        controller.window?.close()
        XCTAssertEqual(terminations, 1)
    }

    func testHidingAppPausesSettingsPollingWithoutClosingTheWindow() throws {
        let router = makeRouter()
        router.setWindowCloseBehavior(.quitApp)
        router.openSettings(nil)
        let controller = try XCTUnwrap(router.mainWindow)
        defer { controller.window?.close() }
        let window = try XCTUnwrap(controller.window)
        let runtime = router.runtime
        let timer = try XCTUnwrap(runtime.uiPollTimer)
        let hide = Notification(name: NSApplication.didHideNotification, object: NSApplication.shared)
        let unhide = Notification(name: NSApplication.didUnhideNotification, object: NSApplication.shared)

        router.applicationDidHide(hide)
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertFalse(timer.isValid)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [controller.surfaceID])
        XCTAssertEqual(policies, [.accessory, .regular])
        XCTAssertEqual(terminations, 0)

        controller.windowDidDeminiaturize(Notification(name: NSWindow.didDeminiaturizeNotification, object: window))
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        router.applicationDidUnhide(unhide)
        XCTAssertEqual(runtime.activeSurfaces, [controller.surfaceID])
        XCTAssertTrue(try XCTUnwrap(runtime.uiPollTimer).isValid)

        minimized = window
        controller.windowDidMiniaturize(Notification(name: NSWindow.didMiniaturizeNotification, object: window))
        router.applicationDidHide(hide)
        router.applicationDidUnhide(unhide)
        XCTAssertTrue(runtime.activeSurfaces.isEmpty)
        XCTAssertNil(runtime.uiPollTimer)
        XCTAssertEqual(router.openRegularWindows, [controller.surfaceID])
        XCTAssertEqual(terminations, 0)
    }

    func testSettingsBehaviorSyncAndQuitOnLastClose() {
        let router = makeRouter()
        AppBehaviorSettings.setDockVisibilityPolicy(.always, in: defaults)
        router.runtime.model.onOpenSettings?(.accounts)
        let model = router.settingsModel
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
        router.mainWindow?.window?.close()
        XCTAssertEqual(terminations, 1)
        XCTAssertTrue(router.runtime.activeSurfaces.isEmpty)
        XCTAssertTrue(router.openRegularWindows.isEmpty)
    }

    func testCheckForUpdatesTargetsSoftwareUpdateInSettings() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        let requested = expectation(description: "check for updates")
        CloudAPIStub.handler = { _ in
            requested.fulfill()
            return (200, "[]")
        }
        defer { CloudAPIStub.handler = nil }
        let router = makeRouter(session: URLSession(configuration: config))
        let model = router.settingsModel
        for requestID in 1...3 {
            router.checkForUpdates(nil)
            XCTAssertEqual(model.section, .advanced)
            XCTAssertEqual(model.scrollAnchor, .updates)
            XCTAssertEqual(model.scrollRequestID, requestID)
            model.scrollAnchor = nil
        }
        let controller = try XCTUnwrap(router.mainWindow)
        XCTAssertEqual(controller.model.destination, .init(section: .settings, settingsSection: .advanced))
        XCTAssertEqual(router.runtime.activeSurfaces, [controller.surfaceID])
        XCTAssertEqual(router.openRegularWindows, [controller.surfaceID])
        controller.window?.close()
        wait(for: [requested], timeout: 2)
    }

    func testDockReopenFocusesMainWindowAndCreatesItWhenNeeded() throws {
        let router = makeRouter()
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        let window = try XCTUnwrap(mainPresentations.first)
        router.openSettings(nil)
        for visible in [true, false] {
            XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: visible))
            XCTAssertTrue(mainPresentations.last === window)
            XCTAssertEqual(router.mainWindow?.model.destination.section, .settings)
        }
        XCTAssertEqual(mainPresentations.count, 4)
        window.close()
        XCTAssertTrue(router.applicationShouldHandleReopen(.shared, hasVisibleWindows: false))
        XCTAssertFalse(mainPresentations.last === window)
        XCTAssertEqual(router.mainWindow?.model.destination.section, .overview)
        router.mainWindow?.window?.close()
        var refreshes = 0
        router.runtime.model.onRefreshAll = { refreshes += 1 }
        router.refreshUsage(nil)
        XCTAssertEqual(refreshes, 1)
        router.openGitHub(nil)
        XCTAssertEqual(openedURLs, [AppInfo.repoURL])
    }
}
