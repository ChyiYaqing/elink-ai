import AppKit
import Combine
import SwiftUI

final class MainWindowModel: ObservableObject {
    let id: UUID
    @Published var destination: WorkspaceDestination
    @Published var isVisible = true
    @Published var columnVisibility: NavigationSplitViewVisibility = .all

    init(id: UUID = UUID(), destination: WorkspaceDestination = WorkspaceDestination()) {
        self.id = id
        self.destination = destination
    }

    func navigate(to destination: WorkspaceDestination) {
        self.destination = destination
    }

    func toggleSidebar() {
        columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
    }

    func selectSection(_ section: WorkspaceSection) {
        let provider = destination.section == .usage ? destination.provider : nil
        navigate(to: WorkspaceDestination(section: section, provider: section == .usage ? provider ?? "claude" : nil))
    }
}

final class MainWindowController: NSObject, NSWindowDelegate {
    static let defaultSize = NSSize(width: 1080, height: 720)
    static let minimumSize = NSSize(width: 880, height: 600)

    let id: UUID
    var surfaceID: UISurfaceID { .mainWindow(id) }
    let model: MainWindowModel
    private(set) var window: NSWindow?
    var onVisibilityChange: ((UUID, Bool) -> Void)?
    var shouldClose: ((UUID) -> Bool)?
    var onClose: ((UUID) -> Void)?

    private let runtime: AppRuntime
    private let frameAutosaveName: String?
    private let presentWindow: ((NSWindow) -> Void)?
    private let settingsModel: SettingsWindowModel
    private var settingsChanges: AnyCancellable?
    private var titleChanges: AnyCancellable?

    init(id: UUID = UUID(), runtime: AppRuntime, destination: WorkspaceDestination = WorkspaceDestination(),
         settingsModel: SettingsWindowModel, frameAutosaveName: String? = "ElinkAIMainWindow",
         presentWindow: ((NSWindow) -> Void)? = nil) {
        self.id = id
        self.runtime = runtime
        self.model = MainWindowModel(id: id, destination: destination)
        self.frameAutosaveName = presentWindow == nil ? frameAutosaveName : nil
        self.presentWindow = presentWindow
        self.settingsModel = settingsModel
        super.init()
        settingsChanges = settingsModel.$section.dropFirst().sink { [weak self] section in
            guard let self, self.model.destination.section == .settings,
                  self.model.destination.settingsSection != section else { return }
            self.model.destination.settingsSection = section
        }
        titleChanges = model.$destination.map(\.section).removeDuplicates().sink { [weak self] section in
            self?.updateTitle(section)
        }
    }

    func updateTitle(_ section: WorkspaceSection? = nil) {
        window?.title = "Elink AI — " + AppMenu.title(for: section ?? model.destination.section)
    }

    func show(activate: () -> Void) {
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
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.delegate = self
        let host = NSHostingView(rootView: MainWorkspaceView(
            model: runtime.model, operations: runtime.operations, windowModel: model, cluster: runtime.cluster,
            mesh: runtime.mesh, kiwi: runtime.kiwi, sshServers: runtime.sshServers, terminals: runtime.terminals,
            settingsModel: settingsModel, updater: runtime.updater,
            historyScanner: runtime.historyScanner, historyChat: runtime.historyChat, workflow: runtime.workflow
        ))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(Self.defaultSize)
        window.minSize = Self.minimumSize
        window.center()
        if let frameAutosaveName { window.setFrameAutosaveName(frameAutosaveName) }
        return window
    }

    func windowDidMiniaturize(_ notification: Notification) {
        guard let target = notification.object as? NSWindow, target === window else { return }
        onVisibilityChange?(id, false)
    }

    func windowDidDeminiaturize(_ notification: Notification) {
        guard let target = notification.object as? NSWindow, target === window else { return }
        onVisibilityChange?(id, true)
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool { shouldClose?(id) ?? true }

    func windowWillClose(_ notification: Notification) {
        guard let target = notification.object as? NSWindow, target === window else { return }
        window = nil
        onClose?(id)
    }
}
