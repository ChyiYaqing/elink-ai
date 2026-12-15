import AppKit
import SwiftUI

final class PreviewPopoverController: NSObject, NSPopoverDelegate, NSWindowDelegate {
    private var accountWindow: NSWindow?
    private let popover = NSPopover()
    private let runtime: AppRuntime
    private var clickMonitor: Any?

    init(runtime: AppRuntime) {
        self.runtime = runtime
        super.init()
        let model = runtime.model
        model.onOpenCloudAccount = { [weak self] in
            self?.showAccountWindow()
        }
        let hosting = NSHostingController(
            rootView: UsagePanelView(model: model, updater: runtime.updater, cluster: runtime.cluster,
                                     mesh: runtime.mesh, kiwi: runtime.kiwi)
        )
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient
        popover.delegate = self
    }

    private func showAccountWindow() {
        popover.performClose(nil)
        if let accountWindow {
            accountWindow.makeKeyAndOrderFront(nil)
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
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        accountWindow = nil
    }

    func toggle(relativeTo button: NSStatusBarButton) {
        if popover.isShown {
            Log.user("close menu panel")
            popover.performClose(nil)
            return
        }
        Log.user("open menu panel")
        let visibleHeight = button.window?.screen?.visibleFrame.height
            ?? NSScreen.main?.visibleFrame.height
            ?? 724
        runtime.model.panelMaxHeight = max(320, visibleHeight - 24)
        runtime.registerSurface(.popover)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        // .accessory 应用弹出时未被激活，transient 不会因外部点击自动关闭，需手动监听
        NSApp.activate(ignoringOtherApps: true)
        popover.contentViewController?.view.window?.makeKey()
        clickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            self?.popover.performClose(nil)
        }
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
