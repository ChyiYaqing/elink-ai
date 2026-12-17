import AppKit
import SwiftUI

final class SettingsWindowModel: ObservableObject {
    enum ScrollAnchor: Hashable { case updates }

    @Published var section: SettingsSection
    @Published var scrollAnchor: ScrollAnchor?
    @Published var scrollRequestID = 0
    @Published var windowCloseBehavior: WindowCloseBehavior = .keepRunningInMenuBar
    @Published var dockVisibilityPolicy: DockVisibilityPolicy = .whileWindowsOpen
    @Published var globalHotKeyEnabled = true
    @Published var globalHotKeyBinding = HotKeyBinding.defaultMainWindow
    @Published var globalHotKeyError: String?
    @Published var globalHotKeyConflict: String?
    var onSelectGlobalHotKeyEnabled: ((Bool) -> Void)?
    var onSelectGlobalHotKeyBinding: ((HotKeyBinding) -> Void)?
    var onSelectWindowCloseBehavior: ((WindowCloseBehavior) -> Void)?
    var onSelectDockVisibilityPolicy: ((DockVisibilityPolicy) -> Void)?

    init(section: SettingsSection = .general) {
        self.section = section
    }

    func focus(section: SettingsSection?, anchor: ScrollAnchor? = nil) {
        if let section { self.section = section }
        if let anchor {
            scrollAnchor = anchor
            scrollRequestID += 1
        }
    }

    func selectGlobalHotKeyEnabled(_ enabled: Bool) {
        globalHotKeyEnabled = enabled
        onSelectGlobalHotKeyEnabled?(enabled)
    }

    func selectGlobalHotKeyBinding(_ binding: HotKeyBinding) {
        globalHotKeyBinding = binding
        onSelectGlobalHotKeyBinding?(binding)
    }

    func selectWindowCloseBehavior(_ behavior: WindowCloseBehavior) {
        windowCloseBehavior = behavior
        onSelectWindowCloseBehavior?(behavior)
    }

    func selectDockVisibilityPolicy(_ policy: DockVisibilityPolicy) {
        dockVisibilityPolicy = policy
        onSelectDockVisibilityPolicy?(policy)
    }
}

final class SettingsWindowController: NSObject, NSWindowDelegate {
    static let defaultSize = NSSize(width: 720, height: 520)
    static let minimumSize = NSSize(width: 640, height: 460)

    let model = SettingsWindowModel()
    private(set) var window: NSWindow?
    var onClose: (() -> Void)?
    var onVisibilityChange: ((Bool) -> Void)?
    private let runtime: AppRuntime
    private let frameAutosaveName: String?
    private let presentWindow: ((NSWindow) -> Void)?

    init(runtime: AppRuntime, frameAutosaveName: String? = "ElinkAISettingsWindow",
         presentWindow: ((NSWindow) -> Void)? = nil) {
        self.runtime = runtime
        self.frameAutosaveName = presentWindow == nil ? frameAutosaveName : nil
        self.presentWindow = presentWindow
    }

    func show(section: SettingsSection?, anchor: SettingsWindowModel.ScrollAnchor? = nil, activate: () -> Void) {
        model.focus(section: section, anchor: anchor)
        let window = self.window ?? makeWindow()
        self.window = window
        updateTitle()
        if let presentWindow {
            presentWindow(window)
            return
        }
        activate()
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: Self.defaultSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView: SettingsView(
            model: runtime.model, operations: runtime.operations, windowModel: model, updater: runtime.updater,
            cluster: runtime.cluster, mesh: runtime.mesh
        ))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(Self.defaultSize)
        window.minSize = Self.minimumSize
        window.center()
        if let frameAutosaveName { window.setFrameAutosaveName(frameAutosaveName) }
        return window
    }

    func updateTitle() {
        window?.title = tr("设置", "Settings")
    }

    func close() {
        window?.close()
    }

    func windowDidMiniaturize(_ notification: Notification) {
        guard let minimized = notification.object as? NSWindow, minimized === window else { return }
        onVisibilityChange?(false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard let restored = notification.object as? NSWindow, restored === window else { return }
        onVisibilityChange?(true)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        window = nil
        onClose?()
    }

    func syncBehaviorSettings(closeBehavior: WindowCloseBehavior, dockPolicy: DockVisibilityPolicy) {
        if model.windowCloseBehavior != closeBehavior { model.windowCloseBehavior = closeBehavior }
        if model.dockVisibilityPolicy != dockPolicy { model.dockVisibilityPolicy = dockPolicy }
    }
}
