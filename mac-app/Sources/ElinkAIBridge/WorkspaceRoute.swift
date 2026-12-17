import Foundation

enum WorkspaceLayoutStyle: Equatable { case compact, regular }

enum WorkspaceSection: String, CaseIterable, Identifiable, Hashable {
    case overview, usage, sessions, receipt, mesh, vps, screen
    var id: String { rawValue }
}

struct WorkspaceDestination: Equatable, Hashable {
    var section: WorkspaceSection = .overview
    var provider: String? = nil
    var sessionID: String? = nil
    var showAllSessions = false
}

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general, accounts, device, network, advanced
    var id: String { rawValue }
}

enum UISurfaceID: Hashable {
    case popover
    case mainWindow(UUID)
    case settings
    case cloudAuth
}
