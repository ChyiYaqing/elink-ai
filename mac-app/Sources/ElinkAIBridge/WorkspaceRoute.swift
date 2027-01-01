import Foundation

enum WorkspaceLayoutStyle: Equatable { case compact, regular }

enum WorkspaceSection: String, CaseIterable, Identifiable, Hashable {
    case overview, usage, sessions, receipt, mesh, vps, screen, workflow, settings
    static let workspaceCases = allCases.filter { $0 != .settings }
    var id: String { rawValue }
}

struct WorkspaceDestination: Equatable, Hashable {
    var section: WorkspaceSection = .overview
    var provider: String? = nil
    var sessionID: String? = nil
    var showAllSessions = false
    /// “Agent 会话”页的已保存对话。没有 `sessionID` 时直接显示对话
    var historyKey: HistoryKey? = nil
    var settingsSection: SettingsSection? = nil
    /// “服务器”页正在显示哪一台的终端
    var terminalServerID: String? = nil
}

enum SettingsSection: String, CaseIterable, Identifiable, Hashable {
    case general, accounts, device, network, advanced
    var id: String { rawValue }
}

enum UISurfaceID: Hashable {
    case popover
    case mainWindow(UUID)
    case cloudAuth
}
