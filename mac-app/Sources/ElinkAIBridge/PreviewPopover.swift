import AppKit
import SwiftUI

final class PreviewPopoverController: NSObject, NSPopoverDelegate {
    private let popover = NSPopover()
    private let runtime: AppRuntime
    private var clickMonitor: Any?

    init(runtime: AppRuntime) {
        self.runtime = runtime
        super.init()
        let hosting = NSHostingController(
            rootView: CompactPopoverView(model: runtime.model, operations: runtime.operations, cluster: runtime.cluster,
                                         mesh: runtime.mesh, kiwi: runtime.kiwi)
        )
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.delegate = self
    }

    var isShown: Bool { popover.isShown }

    func toggle(relativeTo button: NSStatusBarButton) {
        if popover.isShown {
            close()
        } else {
            show(relativeTo: button)
        }
    }

    func close() {
        guard popover.isShown else { return }
        Log.user("close menu panel")
        popover.performClose(nil)
    }

    func show(relativeTo button: NSStatusBarButton) {
        if !popover.isShown {
            guard let window = button.window, window.isVisible else { return }
            Log.user("open menu panel")
            let visibleHeight = window.screen?.visibleFrame.height
                ?? NSScreen.main?.visibleFrame.height
                ?? 724
            runtime.model.panelMaxHeight = max(320, visibleHeight - 24)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            guard popover.isShown else { return }
            runtime.registerSurface(.popover)
            // .accessory 模式下 transient 可能无法自动关闭，需额外监听外部点击。
            if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
            clickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown]
            ) { [weak self] _ in
                self?.popover.performClose(nil)
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        if let clickMonitor {
            NSEvent.removeMonitor(clickMonitor)
            self.clickMonitor = nil
        }
        runtime.unregisterSurface(.popover)
    }

    static func updatedText(_ fetchedAt: Date?) -> String { AppRuntime.updatedText(fetchedAt) }
    static func segment(for mode: String) -> Int { AppRuntime.segment(for: mode) }
    static func deviceSummary(_ info: DeviceInfo) -> String { AppRuntime.deviceSummary(info) }
    static func formatAge(_ seconds: Int) -> String { AppRuntime.formatAge(seconds) }
    static func vpsProbeMessage(_ error: VpsFetchError) -> String { AppRuntime.vpsProbeMessage(error) }
}
