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

enum PanelOverlay: Equatable {
    case none
    case stats(provider: String)
    case receipt
    case mesh
    case vps
    case session(AgentSession)

    static func == (lhs: PanelOverlay, rhs: PanelOverlay) -> Bool {
        switch (lhs, rhs) {
        case (.none, .none), (.receipt, .receipt),
             (.mesh, .mesh), (.vps, .vps):
            return true
        case let (.stats(a), .stats(b)):
            return a == b
        case let (.session(a), .session(b)):
            return a.id == b.id && a.lastModified == b.lastModified
        default:
            return false
        }
    }
}
