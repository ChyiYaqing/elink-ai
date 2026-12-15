import Foundation

enum WindowCloseBehavior: String, CaseIterable, Identifiable {
    case keepRunningInMenuBar
    case quitApp

    var id: String { rawValue }
}

enum DockVisibilityPolicy: String, CaseIterable, Identifiable {
    case whileWindowsOpen
    case always

    var id: String { rawValue }
}

enum AppBehaviorSettings {
    static let windowCloseBehaviorKey = "elink_window_close_behavior"
    static let dockVisibilityPolicyKey = "elink_dock_visibility_policy"

    static func windowCloseBehavior(in defaults: UserDefaults = .standard) -> WindowCloseBehavior {
        defaults.string(forKey: windowCloseBehaviorKey).flatMap(WindowCloseBehavior.init(rawValue:))
            ?? .keepRunningInMenuBar
    }

    static func setWindowCloseBehavior(_ behavior: WindowCloseBehavior, in defaults: UserDefaults = .standard) {
        defaults.set(behavior.rawValue, forKey: windowCloseBehaviorKey)
    }

    static func dockVisibilityPolicy(in defaults: UserDefaults = .standard) -> DockVisibilityPolicy {
        defaults.string(forKey: dockVisibilityPolicyKey).flatMap(DockVisibilityPolicy.init(rawValue:))
            ?? .whileWindowsOpen
    }

    static func setDockVisibilityPolicy(_ policy: DockVisibilityPolicy, in defaults: UserDefaults = .standard) {
        defaults.set(policy.rawValue, forKey: dockVisibilityPolicyKey)
    }

    static var windowCloseBehavior: WindowCloseBehavior {
        get { windowCloseBehavior(in: .standard) }
        set { setWindowCloseBehavior(newValue) }
    }

    static var dockVisibilityPolicy: DockVisibilityPolicy {
        get { dockVisibilityPolicy(in: .standard) }
        set { setDockVisibilityPolicy(newValue) }
    }
}
