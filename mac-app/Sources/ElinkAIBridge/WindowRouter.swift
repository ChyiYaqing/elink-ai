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
        var presentSettingsWindow: ((NSWindow) -> Void)?
        var isWindowMiniaturized: (NSWindow) -> Bool = { $0.isMiniaturized }
        var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    }

    let runtime: AppRuntime
    let hotKeyManager: GlobalHotKeyManager
    let popover: PreviewPopoverController
    let settingsWindow: SettingsWindowController
    private(set) var mainWindows: [UUID: MainWindowController] = [:]
    private(set) var lastFocusedMainWindowID: UUID?
    private var accountWindow: NSWindow?
    private(set) var openRegularWindows: Set<UISurfaceID> = []
    private let defaults: UserDefaults
    private let hooks: Hooks
    private var languageChanges: AnyCancellable?
    private var inputSourceChanges: AnyCancellable?
    private var currentActivationPolicy: NSApplication.ActivationPolicy?
    private var appHidden = false
    private var terminating = false

    init(runtime: AppRuntime, defaults: UserDefaults = .standard, hooks: Hooks = Hooks()) {
        self.runtime = runtime
        self.hotKeyManager = GlobalHotKeyManager(hooks: hooks.globalHotKeyHooks)
        self.popover = PreviewPopoverController(runtime: runtime)
        self.settingsWindow = SettingsWindowController(runtime: runtime, presentWindow: hooks.presentSettingsWindow)
        self.defaults = defaults
        self.hooks = hooks
        super.init()
        runtime.isSettingsWindowOpen = { [weak self] in self?.settingsWindow.window != nil }
        runtime.model.onPopOut = { [weak self] destination, createNew in
            _ = self?.popOut(to: destination, createNew: createNew)
        }
        runtime.model.onQuitApp = { [weak self] in self?.quitApplication(nil) }
        runtime.model.onOpenSettings = { [weak self] section in self?.showSettingsWindow(section: section) }
        settingsWindow.model.onSelectGlobalHotKeyEnabled = { [weak self] enabled in
            guard let self else { return }
            GlobalHotKeySettings.setEnabled(enabled, in: self.defaults)
            self.applyGlobalHotKey()
        }
        settingsWindow.model.onSelectGlobalHotKeyBinding = { [weak self] binding in
            guard let self else { return }
            GlobalHotKeySettings.setBinding(binding, in: self.defaults)
            self.applyGlobalHotKey()
        }
        settingsWindow.model.onSelectWindowCloseBehavior = { [weak self] in self?.setWindowCloseBehavior($0) }
        settingsWindow.model.onSelectDockVisibilityPolicy = { [weak self] in self?.setDockVisibilityPolicy($0) }
        settingsWindow.onVisibilityChange = { [weak self] visible in
            guard let self else { return }
            if visible {
                guard !self.appHidden else { return }
                self.runtime.registerSurface(.settings)
            } else {
                self.runtime.unregisterSurface(.settings)
            }
        }
        settingsWindow.onClose = { [weak self] in
            self?.runtime.unregisterSurface(.settings)
            self?.unregisterRegularWindow(.settings)
        }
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
            self.settingsWindow.updateTitle()
            for controller in self.mainWindows.values { controller.updateTitle() }
            self.accountWindow?.title = tr("Elink AI 账户", "Elink AI Account")
        }
        syncActivationPolicy()
    }

    private var hotKeyConflict: String? {
        settingsWindow.model.globalHotKeyBinding.conflictDescription(
            against: NSApp.mainMenu ?? AppMenu.makeMainMenu(target: nil)
        )
    }

    private func applyGlobalHotKey() {
        let model = settingsWindow.model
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
        let model = settingsWindow.model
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
        settingsWindow.syncBehaviorSettings(
            closeBehavior: AppBehaviorSettings.windowCloseBehavior(in: defaults),
            dockPolicy: AppBehaviorSettings.dockVisibilityPolicy(in: defaults)
        )
    }

    func showSettingsWindow(section: SettingsSection?, anchor: SettingsWindowModel.ScrollAnchor? = nil) {
        appHidden = false
        runtime.registerSurface(.settings)
        registerRegularWindow(.settings)
        syncBehaviorSettings()
        settingsWindow.show(section: section, anchor: anchor, activate: hooks.activateApp)
        hooks.closePopover(popover)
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
            window?.close()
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
        for controller in mainWindows.values { setMainWindowVisible(controller, false) }
        if settingsWindow.window != nil {
            runtime.unregisterSurface(.settings)
        }
    }

    func applicationDidUnhide(_ notification: Notification) {
        appHidden = false
        for controller in mainWindows.values {
            if let window = controller.window, !hooks.isWindowMiniaturized(window) {
                setMainWindowVisible(controller, true)
            }
        }
        if let window = settingsWindow.window, !hooks.isWindowMiniaturized(window) {
            runtime.registerSurface(.settings)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        inputSourceChanges = nil
        hotKeyManager.unregister()
        Log.flush()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows else { return true }
        if focusedOrAnyMainWindow() != nil {
            showMainWindow(nil)
        } else if let accountWindow {
            bringAccountWindowToFront(accountWindow)
        } else if settingsWindow.window != nil {
            showSettingsWindow(section: nil)
        } else {
            showMainWindow(nil)
        }
        return true
    }

    func togglePopover(relativeTo button: NSStatusBarButton) {
        popover.toggle(relativeTo: button)
    }

    private func focusedOrAnyMainWindow() -> MainWindowController? {
        lastFocusedMainWindowID.flatMap { mainWindows[$0] } ?? mainWindows.values.first
    }

    func popOut(to destination: WorkspaceDestination? = nil,
                createNew: Bool = false) -> MainWindowController {
        openMainWindow(destination: destination, createNew: createNew)
    }

    func openMainWindow(destination: WorkspaceDestination? = nil, createNew: Bool = false) -> MainWindowController {
        appHidden = false
        let controller: MainWindowController
        if !createNew, let existing = focusedOrAnyMainWindow() {
            controller = existing
            if let destination { controller.model.navigate(to: destination) }
        } else {
            controller = MainWindowController(
                runtime: runtime, destination: destination ?? WorkspaceDestination(),
                isPrimary: mainWindows.isEmpty, presentWindow: hooks.presentMainWindow,
                onNewWindow: { [weak self] in _ = self?.openMainWindow(createNew: true) }
            )
            mainWindows[controller.id] = controller
            controller.onBecomeKey = { [weak self] id in self?.lastFocusedMainWindowID = id }
            controller.onVisibilityChange = { [weak self] id, visible in
                guard let self, let controller = self.mainWindows[id] else { return }
                self.setMainWindowVisible(controller, visible && !self.appHidden)
            }
            controller.onClose = { [weak self] id in
                guard let self else { return }
                self.runtime.sessionMonitor.cancelInspection(for: id)
                self.mainWindows.removeValue(forKey: id)
                if self.lastFocusedMainWindowID == id {
                    self.lastFocusedMainWindowID = self.mainWindows.keys.first
                }
                self.runtime.unregisterSurface(.mainWindow(id))
                self.unregisterRegularWindow(.mainWindow(id))
            }
        }
        lastFocusedMainWindowID = controller.id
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

    func newMainWindow(_ sender: Any?) {
        _ = openMainWindow(createNew: true)
    }

    func openSettings(_ sender: Any?) {
        showSettingsWindow(section: nil)
    }

    func openReceipt(_ sender: Any?) {
        _ = openMainWindow(destination: WorkspaceDestination(section: .receipt))
    }

    func refreshUsage(_ sender: Any?) {
        runtime.model.onRefreshAll?()
    }

    func checkForUpdates(_ sender: Any?) {
        runtime.updater.check()
        showSettingsWindow(section: .advanced, anchor: .updates)
    }

    func isWorkspaceSectionAvailable(_ section: WorkspaceSection) -> Bool {
        true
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
        if let controller = focusedOrAnyMainWindow() {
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
