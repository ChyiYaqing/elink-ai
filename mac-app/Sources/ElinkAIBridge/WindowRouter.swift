import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

final class WindowRouter: NSObject, NSApplicationDelegate, NSWindowDelegate, AppMenuActions, NSMenuItemValidation {
    struct Hooks {
        var applyActivationPolicy: (NSApplication.ActivationPolicy) -> Void = { NSApp.setActivationPolicy($0) }
        var activateApp: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
        var installMainMenu: (NSApplication, WindowRouter) -> Void = { AppMenu.install(into: $0, target: $1) }
        var terminateApp: () -> Void = {
            Log.flush()
            NSApp.terminate(nil)
        }
        var globalHotKeyHooks: GlobalHotKeyManager.Hooks = .live
        var closePopover: (PreviewPopoverController) -> Void = { $0.close() }
        var presentMainWindow: ((NSWindow) -> Void)?
        var isWindowMiniaturized: (NSWindow) -> Bool = { $0.isMiniaturized }
        var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
        /// 还有终端开着，问用户是不是真的要退出
        var confirmClosingTerminals: ([String]) -> Bool = { names in
            let alert = NSAlert()
            alert.messageText = tr("退出会关掉正在使用的终端", "Quitting closes your open terminals")
            alert.informativeText = tr("\(names.joined(separator: "、")) 的终端还开着，里面正在运行的命令可能会中断。",
                                       "Terminals are still open for \(names.joined(separator: ", ")). Commands running in them may be interrupted.")
            alert.addButton(withTitle: tr("退出", "Quit"))
            alert.addButton(withTitle: tr("取消", "Cancel"))
            NSApp.activate(ignoringOtherApps: true)
            return alert.runModal() == .alertFirstButtonReturn
        }
    }

    let runtime: AppRuntime
    let hotKeyManager: GlobalHotKeyManager
    let popover: PreviewPopoverController
    let settingsModel = SettingsWindowModel()
    private(set) var mainWindow: MainWindowController?
    private var accountWindow: NSWindow?
    private(set) var openRegularWindows: Set<UISurfaceID> = []
    private let defaults: UserDefaults
    private let hooks: Hooks
    private var languageChanges: AnyCancellable?
    private var inputSourceChanges: AnyCancellable?
    private var currentActivationPolicy: NSApplication.ActivationPolicy?
    private var appHidden = false
    private var terminating = false
    private var quitConfirmed = false

    init(runtime: AppRuntime, defaults: UserDefaults = .standard, hooks: Hooks = Hooks()) {
        self.runtime = runtime
        self.hotKeyManager = GlobalHotKeyManager(hooks: hooks.globalHotKeyHooks)
        self.popover = PreviewPopoverController(runtime: runtime)
        self.defaults = defaults
        self.hooks = hooks
        super.init()
        runtime.isSettingsWindowOpen = { [weak self] in
            self?.mainWindow?.window != nil && self?.mainWindow?.model.destination.section == .settings
        }
        runtime.model.onPopOut = { [weak self] destination in
            _ = self?.popOut(to: destination)
        }
        runtime.updater.confirmRelaunch = { [weak self] in self?.confirmQuitting() ?? true }
        runtime.model.onQuitApp = { [weak self] in self?.quitApplication(nil) }
        runtime.model.onOpenSettings = { [weak self] section in self?.showSettings(section: section) }
        settingsModel.onSelectGlobalHotKeyEnabled = { [weak self] enabled in
            guard let self else { return }
            GlobalHotKeySettings.setEnabled(enabled, in: self.defaults)
            self.applyGlobalHotKey()
        }
        settingsModel.onSelectGlobalHotKeyBinding = { [weak self] binding in
            guard let self else { return }
            GlobalHotKeySettings.setBinding(binding, in: self.defaults)
            self.applyGlobalHotKey()
        }
        settingsModel.onSelectWindowCloseBehavior = { [weak self] in self?.setWindowCloseBehavior($0) }
        settingsModel.onSelectDockVisibilityPolicy = { [weak self] in self?.setDockVisibilityPolicy($0) }
        runtime.model.onOpenCloudAccount = { [weak self] in self?.showAccountWindow() }
    }

    func installMenuAndInitialPolicy(into app: NSApplication) {
        hooks.installMainMenu(app, self)
        applyGlobalHotKey()
        inputSourceChanges = DistributedNotificationCenter.default()
            .publisher(for: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyGlobalHotKey() }
        languageChanges = runtime.model.$language.removeDuplicates().dropFirst().sink { [weak self, weak app] language in
            guard let self, let app else { return }
            // tr 读取共享偏好，也支持直接通过模型切换语言。
            if AppLanguage.current != language { AppLanguage.current = language }
            self.hooks.installMainMenu(app, self)
            self.updateHotKeyMessages(conflict: self.hotKeyConflict)
            self.mainWindow?.updateTitle()
            self.accountWindow?.title = tr("Elink AI 账户", "Elink AI Account")
        }
        syncActivationPolicy()
    }

    private var hotKeyConflict: String? {
        settingsModel.globalHotKeyBinding.conflictDescription(
            against: NSApp.mainMenu ?? AppMenu.makeMainMenu(target: nil)
        )
    }

    private func applyGlobalHotKey() {
        let model = settingsModel
        model.globalHotKeyEnabled = GlobalHotKeySettings.isEnabled(in: defaults)
        model.globalHotKeyBinding = GlobalHotKeySettings.binding(in: defaults)
        let conflict = hotKeyConflict
        hotKeyManager.apply(enabled: model.globalHotKeyEnabled && conflict == nil,
                            binding: model.globalHotKeyBinding) { [weak self] in
            self?.showMainWindow(nil)
        }
        runtime.model.globalHotKeyDisplay = hotKeyManager.isRegistered ? model.globalHotKeyBinding.displayString : nil
        updateHotKeyMessages(conflict: conflict)
    }

    private func updateHotKeyMessages(conflict: String?) {
        let model = settingsModel
        model.globalHotKeyConflict = conflict
        switch hotKeyManager.lastError {
        case .invalidBinding:
            model.globalHotKeyError = tr("快捷键无效", "Invalid shortcut")
        case .registrationFailed(OSStatus(eventHotKeyExistsErr)):
            model.globalHotKeyError = tr("该快捷键已被其他应用占用，请尝试其他组合。",
                                         "This shortcut is already in use by another app. Try another combination.")
        case let .registrationFailed(status):
            model.globalHotKeyError = tr("无法注册快捷键（\(status)），请尝试其他组合。",
                                         "Couldn’t register shortcut (\(status)). Try another combination.")
        case nil:
            model.globalHotKeyError = nil
        }
    }

    static func desiredActivationPolicy(openRegularWindowCount: Int,
                                        dockPolicy: DockVisibilityPolicy) -> NSApplication.ActivationPolicy {
        if dockPolicy == .always || openRegularWindowCount > 0 {
            return .regular
        }
        return .accessory
    }

    static func shouldTerminateWhenLastWindowCloses(closeBehavior: WindowCloseBehavior,
                                                    isTerminating: Bool) -> Bool {
        !isTerminating && closeBehavior == .quitApp
    }

    func registerRegularWindow(_ id: UISurfaceID) {
        openRegularWindows.insert(id)
        syncActivationPolicy()
    }

    func unregisterRegularWindow(_ id: UISurfaceID) {
        guard openRegularWindows.remove(id) != nil else { return }
        if openRegularWindows.isEmpty && Self.shouldTerminateWhenLastWindowCloses(
            closeBehavior: AppBehaviorSettings.windowCloseBehavior(in: defaults), isTerminating: terminating
        ) {
            quitApplication(nil)
        } else {
            syncActivationPolicy()
        }
    }

    func syncActivationPolicy() {
        let desired = Self.desiredActivationPolicy(
            openRegularWindowCount: openRegularWindows.count,
            dockPolicy: AppBehaviorSettings.dockVisibilityPolicy(in: defaults)
        )
        guard desired != currentActivationPolicy else { return }
        currentActivationPolicy = desired
        hooks.applyActivationPolicy(desired)
    }

    func setWindowCloseBehavior(_ behavior: WindowCloseBehavior) {
        AppBehaviorSettings.setWindowCloseBehavior(behavior, in: defaults)
        syncBehaviorSettings()
        syncActivationPolicy()
    }

    func setDockVisibilityPolicy(_ policy: DockVisibilityPolicy) {
        AppBehaviorSettings.setDockVisibilityPolicy(policy, in: defaults)
        syncBehaviorSettings()
        syncActivationPolicy()
    }

    private func syncBehaviorSettings() {
        settingsModel.syncBehaviorSettings(
            closeBehavior: AppBehaviorSettings.windowCloseBehavior(in: defaults),
            dockPolicy: AppBehaviorSettings.dockVisibilityPolicy(in: defaults)
        )
    }

    func showSettings(section: SettingsSection?, anchor: SettingsWindowModel.ScrollAnchor? = nil) {
        if let mainWindow, runtime.activeSurfaces.contains(mainWindow.surfaceID) {
            runtime.refreshSettingsPresentation()
        }
        syncBehaviorSettings()
        settingsModel.focus(section: section, anchor: anchor)
        _ = openMainWindow(destination: WorkspaceDestination(section: .settings,
                                                              settingsSection: section ?? settingsModel.section))
    }

    func showAccountWindow() {
        hooks.closePopover(popover)
        registerRegularWindow(.cloudAuth)
        if let accountWindow {
            bringAccountWindowToFront(accountWindow)
            return
        }
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: CloudAuthView.size),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = tr("Elink AI 账户", "Elink AI Account")
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView: CloudAuthView(cloud: runtime.cluster.cloud) { [weak window] in
            window?.performClose(nil)
        })
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(CloudAuthView.size)
        window.center()
        accountWindow = window
        bringAccountWindowToFront(window)
    }

    private func bringAccountWindowToFront(_ window: NSWindow) {
        hooks.activateApp()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        sender !== accountWindow || shouldCloseWindow(.cloudAuth)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === accountWindow else { return }
        accountWindow = nil
        unregisterRegularWindow(.cloudAuth)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private func setMainWindowVisible(_ controller: MainWindowController, _ visible: Bool) {
        controller.model.isVisible = visible
        if visible {
            runtime.registerSurface(controller.surfaceID)
        } else {
            runtime.sessionMonitor.cancelInspection(for: controller.id)
            runtime.unregisterSurface(controller.surfaceID)
        }
    }

    func applicationDidHide(_ notification: Notification) {
        appHidden = true
        if let mainWindow { setMainWindowVisible(mainWindow, false) }
    }

    func applicationDidUnhide(_ notification: Notification) {
        appHidden = false
        if let mainWindow, let window = mainWindow.window, !hooks.isWindowMiniaturized(window) {
            setMainWindowVisible(mainWindow, true)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard quitConfirmed || confirmQuitting() else {
            terminating = false
            return .terminateCancel
        }
        // 注销或更新重启不经过 quitApplication
        terminating = true
        MainActor.assumeIsolated { runtime.terminals.closeAll() }
        return .terminateNow
    }

    /// 有终端开着时问一声。答应之后紧接着的退出不再问；没退成的话，下次还要问。
    private func confirmQuitting() -> Bool {
        let live = MainActor.assumeIsolated { runtime.terminals.live }
        guard !live.isEmpty else { return true }
        // 菜单栏面板的层级比弹窗高，不收起会挡住它
        hooks.closePopover(popover)
        guard hooks.confirmClosingTerminals(live.map(\.name)) else { return false }
        quitConfirmed = true
        DispatchQueue.main.async { [weak self] in self?.quitConfirmed = false }
        return true
    }

    /// 关掉最后一个窗口就等于退出时，要趁窗口还在的时候问。
    private func shouldCloseWindow(_ id: UISurfaceID) -> Bool {
        guard openRegularWindows == [id], Self.shouldTerminateWhenLastWindowCloses(
            closeBehavior: AppBehaviorSettings.windowCloseBehavior(in: defaults), isTerminating: terminating
        ) else { return true }
        return confirmQuitting()
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        runtime.historyChat?.shutdown()
        inputSourceChanges = nil
        hotKeyManager.unregister()
        Log.flush()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if mainWindow == nil, let accountWindow {
            bringAccountWindowToFront(accountWindow)
        } else {
            showMainWindow(nil)
        }
        return true
    }

    func togglePopover(relativeTo button: NSStatusBarButton) {
        popover.toggle(relativeTo: button)
    }

    func popOut(to destination: WorkspaceDestination? = nil) -> MainWindowController {
        openMainWindow(destination: destination)
    }

    func openMainWindow(destination: WorkspaceDestination? = nil) -> MainWindowController {
        appHidden = false
        if destination?.section == .settings, let section = destination?.settingsSection,
           settingsModel.section != section {
            settingsModel.focus(section: section)
        }
        let controller: MainWindowController
        if let mainWindow {
            controller = mainWindow
            if let destination { controller.model.navigate(to: destination) }
        } else {
            controller = MainWindowController(
                runtime: runtime, destination: destination ?? WorkspaceDestination(),
                settingsModel: settingsModel, presentWindow: hooks.presentMainWindow
            )
            mainWindow = controller
            controller.onVisibilityChange = { [weak self] id, visible in
                guard let self, let controller = self.mainWindow, controller.id == id else { return }
                self.setMainWindowVisible(controller, visible && !self.appHidden)
            }
            controller.shouldClose = { [weak self] id in self?.shouldCloseWindow(.mainWindow(id)) ?? true }
            controller.onClose = { [weak self] id in
                guard let self, self.mainWindow?.id == id else { return }
                self.mainWindow = nil
                self.runtime.sessionMonitor.cancelInspection(for: id)
                self.runtime.unregisterSurface(.mainWindow(id))
                self.unregisterRegularWindow(.mainWindow(id))
            }
        }
        setMainWindowVisible(controller, true)
        registerRegularWindow(controller.surfaceID)
        controller.show(activate: hooks.activateApp)
        // 主窗口接管轮询后再关闭弹窗，避免最后一个界面注销触发停表。
        hooks.closePopover(popover)
        return controller
    }

    func showMainWindow(_ sender: Any?) {
        _ = openMainWindow()
    }

    func openSettings(_ sender: Any?) {
        showSettings(section: nil)
    }

    func openReceipt(_ sender: Any?) {
        _ = openMainWindow(destination: WorkspaceDestination(section: .receipt))
    }

    func refreshUsage(_ sender: Any?) {
        runtime.model.onRefreshAll?()
    }

    func checkForUpdates(_ sender: Any?) {
        runtime.updater.check()
        showSettings(section: .advanced, anchor: .updates)
    }

    func isWorkspaceSectionAvailable(_ section: WorkspaceSection) -> Bool {
        WorkspaceSection.workspaceCases.contains(section)
    }

    private func availableWorkspaceSection(for item: NSMenuItem?) -> WorkspaceSection? {
        guard let raw = item?.representedObject as? String,
              let section = WorkspaceSection(rawValue: raw),
              isWorkspaceSectionAvailable(section) else { return nil }
        return section
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard menuItem.action == #selector(AppMenuActions.selectWorkspaceSection(_:)) else { return true }
        return availableWorkspaceSection(for: menuItem) != nil
    }

    func selectWorkspaceSection(_ sender: NSMenuItem?) {
        guard let section = availableWorkspaceSection(for: sender) else { return }
        if let controller = mainWindow {
            controller.model.selectSection(section)
            showMainWindow(sender)
        } else {
            _ = openMainWindow(destination: WorkspaceDestination(
                section: section, provider: section == .usage ? "claude" : nil
            ))
        }
    }

    func openLogFile(_ sender: Any?) {
        Log.flush()
        _ = hooks.openURL(Log.fileURL())
    }

    func openGitHub(_ sender: Any?) {
        _ = hooks.openURL(AppInfo.repoURL)
    }

    func quitApplication(_ sender: Any?) {
        guard !terminating else { return }
        terminating = true
        hooks.terminateApp()
    }
}
