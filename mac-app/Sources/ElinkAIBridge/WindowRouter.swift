import AppKit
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
        var presentSettingsWindow: ((NSWindow) -> Void)?
        var isWindowMiniaturized: (NSWindow) -> Bool = { $0.isMiniaturized }
        var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    }

    let runtime: AppRuntime
    let popover: PreviewPopoverController
    let settingsWindow: SettingsWindowController
    var statusBarButtonProvider: (() -> NSStatusBarButton?)?
    private var accountWindow: NSWindow?
    private(set) var openRegularWindows: Set<UISurfaceID> = []
    private let defaults: UserDefaults
    private let hooks: Hooks
    private var languageChanges: AnyCancellable?
    private var currentActivationPolicy: NSApplication.ActivationPolicy?
    private var appHidden = false
    private var terminating = false

    init(runtime: AppRuntime, defaults: UserDefaults = .standard, hooks: Hooks = Hooks()) {
        self.runtime = runtime
        self.popover = PreviewPopoverController(runtime: runtime)
        self.settingsWindow = SettingsWindowController(runtime: runtime, presentWindow: hooks.presentSettingsWindow)
        self.defaults = defaults
        self.hooks = hooks
        super.init()
        runtime.isSettingsWindowOpen = { [weak self] in self?.settingsWindow.window != nil }
        runtime.model.onOpenSettings = { [weak self] section in self?.showSettingsWindow(section: section) }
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
        languageChanges = runtime.model.$language.removeDuplicates().dropFirst().sink { [weak self, weak app] language in
            guard let self, let app else { return }
            // tr 读取共享偏好，也支持直接通过模型切换语言。
            if AppLanguage.current != language { AppLanguage.current = language }
            self.hooks.installMainMenu(app, self)
            self.settingsWindow.updateTitle()
            self.accountWindow?.title = tr("Elink AI 账户", "Elink AI Account")
        }
        syncActivationPolicy()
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
        popover.close()
        appHidden = false
        runtime.registerSurface(.settings)
        registerRegularWindow(.settings)
        syncBehaviorSettings()
        settingsWindow.show(section: section, anchor: anchor, activate: hooks.activateApp)
    }

    func showAccountWindow() {
        popover.close()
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

    func applicationDidHide(_ notification: Notification) {
        appHidden = true
        if settingsWindow.window != nil {
            runtime.unregisterSurface(.settings)
        }
    }

    func applicationDidUnhide(_ notification: Notification) {
        appHidden = false
        if let window = settingsWindow.window, !hooks.isWindowMiniaturized(window) {
            runtime.registerSurface(.settings)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        terminating = true
        Log.flush()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows else { return true }
        if let accountWindow {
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

    // 主窗口接入前，菜单命令共用现有面板。
    func showMainWindow(_ sender: Any?) {
        guard let button = statusBarButtonProvider?() else { return }
        popover.show(relativeTo: button)
    }

    func newMainWindow(_ sender: Any?) {
        showMainWindow(sender)
    }

    func openSettings(_ sender: Any?) {
        showSettingsWindow(section: nil)
    }

    func openReceipt(_ sender: Any?) {
        runtime.model.showReceipt = true
        showMainWindow(sender)
    }

    func refreshUsage(_ sender: Any?) {
        runtime.model.onRefreshAll?()
    }

    func checkForUpdates(_ sender: Any?) {
        runtime.updater.check()
        showSettingsWindow(section: .advanced, anchor: .updates)
    }

    func isWorkspaceSectionAvailable(_ section: WorkspaceSection) -> Bool {
        switch section {
        case .sessions: return runtime.model.agentSessionsEnabled && !runtime.model.agentSessions.isEmpty
        case .screen: return runtime.model.deviceConnectionEnabled
        case .overview, .usage, .receipt, .mesh, .vps: return true
        }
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
        let overlay: PanelOverlay
        switch section {
        case .overview, .sessions, .screen: overlay = .none
        case .usage: overlay = .stats(provider: runtime.model.statsProvider ?? "claude")
        case .receipt: overlay = .receipt
        case .mesh: overlay = .mesh
        case .vps: overlay = .vps
        }
        runtime.model.overlay = overlay
        runtime.model.pendingOverviewSection = overlay == .none ? section : nil
        showMainWindow(sender)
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
