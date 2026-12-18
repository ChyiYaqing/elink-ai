import Combine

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

    func syncBehaviorSettings(closeBehavior: WindowCloseBehavior, dockPolicy: DockVisibilityPolicy) {
        if windowCloseBehavior != closeBehavior { windowCloseBehavior = closeBehavior }
        if dockVisibilityPolicy != dockPolicy { dockVisibilityPolicy = dockPolicy }
    }
}
