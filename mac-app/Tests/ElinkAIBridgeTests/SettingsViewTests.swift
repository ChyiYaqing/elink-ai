import AppKit
import CryptoKit
import SwiftUI
import XCTest
@testable import ElinkAIBridge

final class SettingsViewTests: XCTestCase {
    override func setUp() {
        super.setUp()
        let previous = UserDefaults.standard.object(forKey: AppLanguage.defaultsKey)
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: AppLanguage.defaultsKey) }
        AppLanguage.current = .chinese
    }

    @MainActor
    private func settings(_ section: SettingsSection, model: PanelModel = PanelModel()) -> SettingsView {
        let store = UsageStore(path: ":memory:")
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil
        ))
        return SettingsView(model: model, operations: AsyncOperationStore(), windowModel: SettingsWindowModel(section: section),
                            updater: UpdateChecker(currentVersion: "0.1.31"), cluster: cluster,
                            mesh: MeshMonitor(store: store, lighthouseURL: nil))
    }

    @MainActor
    private func render(_ view: SettingsView, size: NSSize = NSSize(width: 720, height: 520)) -> NSHostingView<SettingsView> {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        return host
    }

    @MainActor
    func testAllSectionsFitWorkspaceDetail() throws {
        XCTAssertEqual(SettingsSection.allCases.count, 5)
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            for section in SettingsSection.allCases {
                let view = settings(section)
                view.model.bridgeAddress = "http://192.168.100.150:8765/v1/status"
                for scope in AsyncOperationScope.allCases {
                    view.operations.set(.succeeded(message: tr("已保存", "Saved")), for: scope)
                }
                for size in [NSSize(width: 826, height: 620), NSSize(width: 586, height: 500)] {
                    let tabs = NSHostingController(rootView: view.tabs(PanelTheme(.light)))
                    let tabSize = tabs.sizeThatFits(in: size)
                    XCTAssertEqual(tabSize.width, SettingsView.tabColumnWidth, accuracy: 1, section.rawValue)
                    XCTAssertLessThanOrEqual(tabSize.width, size.width, section.rawValue)
                    let host = render(view, size: size)
                    let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
                    XCTAssertGreaterThan(scroll.frame.height, 0, section.rawValue)
                    let viewport = host.convert(scroll.bounds, from: scroll)
                    XCTAssertEqual(viewport.minX, SettingsView.tabColumnWidth, accuracy: 2, "设置内容应位于左侧子导航栏右侧")
                    XCTAssertEqual(viewport.maxX, size.width, accuracy: 1, "设置内容应占满右侧剩余宽度")
                    XCTAssertEqual(viewport.height, size.height, accuracy: 1, "设置内容应占满详情栏高度")
                    XCTAssertGreaterThan(host.fittingSize.height, 0, section.rawValue)
                    let document = try XCTUnwrap(scroll.documentView)
                    XCTAssertLessThanOrEqual(document.frame.width, scroll.contentSize.width, section.rawValue)
                    for control in host.descendants where control is NSControl || control is NSScrollView {
                        let frame = host.convert(control.bounds, from: control)
                        XCTAssertGreaterThanOrEqual(frame.minX, 0, section.rawValue)
                        XCTAssertLessThanOrEqual(frame.maxX, size.width, section.rawValue)
                    }
                }
            }
        }
    }

    @MainActor
    func testSettingsSubTabsStackVerticallyInLeftColumn() throws {
        let enhancedAttr = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousEnhanced = NSApplication.shared.accessibilityAttributeValue(enhancedAttr)
        NSApplication.shared.accessibilitySetValue(kCFBooleanTrue, forAttribute: enhancedAttr)
        defer {
            NSApplication.shared.accessibilitySetValue(previousEnhanced ?? kCFBooleanFalse, forAttribute: enhancedAttr)
        }

        let size = NSSize(width: 826, height: 620)
        let host = NSHostingView(rootView: settings(.general))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                              backing: .buffered, defer: false)
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: size)
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        var buttonFrames: [String: NSRect] = [:]
        var visited = Set<ObjectIdentifier>()
        func stringValue(_ obj: NSObject, _ selector: Selector) -> String? {
            guard obj.responds(to: selector) else { return nil }
            return obj.perform(selector)?.takeUnretainedValue() as? String
        }
        func frameValue(_ obj: NSObject) -> NSRect {
            if let rect = (obj.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue, !rect.isEmpty {
                return rect
            }
            if let pos = (obj.accessibilityAttributeValue(.position) as? NSValue)?.pointValue,
               let sz = (obj.accessibilityAttributeValue(.size) as? NSValue)?.sizeValue {
                return NSRect(origin: pos, size: sz)
            }
            return .zero
        }
        func collect(_ element: AnyObject) {
            let id = ObjectIdentifier(element)
            guard visited.insert(id).inserted else { return }
            if let obj = element as? NSObject {
                let role = stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityRole))
                if role == NSAccessibility.Role.button.rawValue {
                    let title = stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityTitle))
                        ?? stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityLabel))
                        ?? ""
                    let frame = frameValue(obj)
                    if !title.isEmpty, !frame.isEmpty {
                        buttonFrames[title] = frame
                    }
                }
                let childrenSel = #selector(NSAccessibilityProtocol.accessibilityChildren)
                if obj.responds(to: childrenSel),
                   let children = obj.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                    for child in children { collect(child as AnyObject) }
                }
            }
            if let view = element as? NSView {
                for subview in view.subviews { collect(subview) }
            }
        }
        collect(host)

        let frames = try SettingsSection.allCases.map { section in
            try XCTUnwrap(buttonFrames[section.title], "Missing settings sub-tab button for \(section.title): \(buttonFrames)")
        }
        XCTAssertEqual(frames.count, 5)
        let firstMinX = frames[0].minX
        for frame in frames {
            XCTAssertEqual(frame.minX, firstMinX, accuracy: 1, "All settings sub-tabs should align on the same left X")
            XCTAssertGreaterThanOrEqual(frame.minX, window.frame.minX - 0.5)
            XCTAssertLessThanOrEqual(frame.maxX, window.frame.minX + SettingsView.tabColumnWidth + 0.5)
        }
        for pair in zip(frames, frames.dropFirst()) {
            // AppKit accessibilityFrame uses bottom-left screen coordinates, so top-to-bottom has strictly decreasing minY.
            XCTAssertGreaterThan(pair.0.minY, pair.1.minY, "Settings sub-tabs should stack vertically top-to-bottom")
            XCTAssertGreaterThanOrEqual(pair.0.minY, pair.1.maxY - 0.5, "Settings sub-tabs should not overlap")
        }
    }

    @MainActor
    func testBehaviorPickersDoNotTruncateAndFitAcrossWidths() throws {
        let enhancedAttr = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        let previousEnhanced = NSApplication.shared.accessibilityAttributeValue(enhancedAttr)
        NSApplication.shared.accessibilitySetValue(kCFBooleanTrue, forAttribute: enhancedAttr)
        defer {
            NSApplication.shared.accessibilitySetValue(previousEnhanced ?? kCFBooleanFalse, forAttribute: enhancedAttr)
        }

        func stringValue(_ obj: NSObject, _ selector: Selector) -> String? {
            guard obj.responds(to: selector) else { return nil }
            return obj.perform(selector)?.takeUnretainedValue() as? String
        }
        func frameValue(_ obj: NSObject) -> NSRect {
            if let rect = (obj.value(forKey: "accessibilityFrame") as? NSValue)?.rectValue, !rect.isEmpty {
                return rect
            }
            if let pos = (obj.accessibilityAttributeValue(.position) as? NSValue)?.pointValue,
               let sz = (obj.accessibilityAttributeValue(.size) as? NSValue)?.sizeValue {
                return NSRect(origin: pos, size: sz)
            }
            return .zero
        }

        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            let expectedSelections = [
                tr("关闭最后一个窗口", "Close last window"): tr("保留在菜单栏后台运行", "Keep running in menu bar"),
                tr("Dock 图标", "Dock icon"): tr("仅在窗口打开时显示", "Show while windows are open"),
            ]
            for size in [NSSize(width: 826, height: 620), NSSize(width: 586, height: 500)] {
                let host = NSHostingView(rootView: settings(.general))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: .borderless,
                                      backing: .buffered, defer: false)
                defer {
                    window.orderOut(nil)
                    window.contentView = nil
                }
                window.contentView = host
                host.frame = NSRect(origin: .zero, size: size)
                window.orderBack(nil)
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))

                var popups: [(label: String, value: String, frame: NSRect)] = []
                var visited = Set<ObjectIdentifier>()
                func collect(_ element: AnyObject) {
                    let id = ObjectIdentifier(element)
                    guard visited.insert(id).inserted else { return }
                    if let obj = element as? NSObject {
                        let role = stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityRole))
                        if role == NSAccessibility.Role.popUpButton.rawValue
                            || role == NSAccessibility.Role.menuButton.rawValue {
                            let label = stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityLabel))
                                ?? stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityTitle))
                                ?? ""
                            let value = stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityValue))
                                ?? stringValue(obj, #selector(NSAccessibilityProtocol.accessibilityTitle))
                                ?? ""
                            let frame = frameValue(obj)
                            if !frame.isEmpty {
                                popups.append((label: label, value: value, frame: frame))
                            }
                        }
                        let childrenSel = #selector(NSAccessibilityProtocol.accessibilityChildren)
                        if obj.responds(to: childrenSel),
                           let children = obj.perform(childrenSel)?.takeUnretainedValue() as? [Any] {
                            for child in children { collect(child as AnyObject) }
                        }
                    }
                    if let view = element as? NSView {
                        for subview in view.subviews { collect(subview) }
                    }
                }
                collect(host)

                for (label, selectedTitle) in expectedSelections {
                    let match = try XCTUnwrap(
                        popups.first { $0.label.contains(label) || $0.value.contains(selectedTitle) },
                        "Missing behavior picker '\(label)' / '\(selectedTitle)' at \(language) \(size): \(popups)"
                    )
                    XCTAssertGreaterThanOrEqual(match.frame.minX, window.frame.minX - 0.5, "\(language) \(size)")
                    XCTAssertLessThanOrEqual(match.frame.maxX, window.frame.maxX + 0.5, "\(language) \(size)")

                    let textWidth = NSAttributedString(
                        string: selectedTitle,
                        attributes: [.font: NSFont.systemFont(ofSize: 13)]
                    ).size().width
                    // macOS popup button needs text width + chevron + horizontal padding (~28pt).
                    XCTAssertGreaterThanOrEqual(
                        match.frame.width,
                        textWidth + 28,
                        "Picker '\(selectedTitle)' appears truncated at \(language) \(size): width=\(match.frame.width), textWidth=\(textWidth)"
                    )
                }
            }
        }
    }

    @MainActor
    func testLighthousePlaceholderFitsWithoutClippingAcrossWidths() throws {
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            for size in [NSSize(width: 826, height: 620), NSSize(width: 640, height: 600), NSSize(width: 586, height: 500)] {
                let host = render(settings(.network), size: size)
                let field = try XCTUnwrap(
                    host.descendants.compactMap { $0 as? NSTextField }
                        .first { $0.placeholderString?.contains("Lighthouse") == true },
                    "\(language) \(size)"
                )
                let frame = host.convert(field.bounds, from: field)
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(language) \(size)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width, "\(language) \(size)")

                let placeholder = try XCTUnwrap(field.placeholderString)
                let font = field.font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
                let placeholderWidth = NSAttributedString(string: placeholder, attributes: [.font: font]).size().width
                let textRect = field.cell?.titleRect(forBounds: field.bounds) ?? field.bounds.insetBy(dx: 6, dy: 0)
                XCTAssertGreaterThanOrEqual(
                    textRect.width,
                    placeholderWidth,
                    "Lighthouse placeholder '\(placeholder)' clipped at \(language) \(size): textRect=\(textRect.width), placeholder=\(placeholderWidth)"
                )
                XCTAssertGreaterThanOrEqual(
                    field.frame.width,
                    placeholderWidth + 12,
                    "Lighthouse field too narrow for placeholder '\(placeholder)' at \(language) \(size): field=\(field.frame.width), placeholder=\(placeholderWidth)"
                )
            }
        }
    }

    @MainActor
    func testVPSEditorPlaceholderFitsWithoutClippingAcrossWidths() throws {
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            let expectedSubstring = tr("留空不换", "blank keeps it")
            for size in [NSSize(width: 826, height: 620), NSSize(width: 640, height: 600), NSSize(width: 586, height: 500)] {
                let store = UsageStore(path: ":memory:")
                let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
                    nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil
                ))
                let model = PanelModel()
                model.vpsServers = [("123456", "Tokyo VPS")]
                let view = SettingsView(
                    model: model, operations: AsyncOperationStore(), windowModel: SettingsWindowModel(section: .network),
                    updater: UpdateChecker(currentVersion: "0.1.31"), cluster: cluster,
                    mesh: MeshMonitor(store: store, lighthouseURL: nil),
                    initialVPSEditingVeid: "123456"
                )
                let host = render(view, size: size)
                let field = try XCTUnwrap(
                    host.descendants.compactMap { $0 as? NSSecureTextField }
                        .first { $0.placeholderString?.contains(expectedSubstring) == true },
                    "Missing VPS edit SecureField at \(language) \(size)"
                )
                let frame = host.convert(field.bounds, from: field)
                XCTAssertGreaterThanOrEqual(frame.minX, 0, "\(language) \(size)")
                XCTAssertLessThanOrEqual(frame.maxX, size.width, "\(language) \(size)")

                let placeholder = try XCTUnwrap(field.placeholderString)
                let font = field.font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
                let placeholderWidth = NSAttributedString(string: placeholder, attributes: [.font: font]).size().width
                let textRect = field.cell?.titleRect(forBounds: field.bounds) ?? field.bounds.insetBy(dx: 6, dy: 0)
                XCTAssertGreaterThanOrEqual(
                    textRect.width,
                    placeholderWidth,
                    "VPS edit placeholder '\(placeholder)' clipped at \(language) \(size): textRect=\(textRect.width), placeholder=\(placeholderWidth)"
                )
                XCTAssertGreaterThanOrEqual(
                    field.frame.width,
                    placeholderWidth + 12,
                    "VPS edit field too narrow for placeholder '\(placeholder)' at \(language) \(size): field=\(field.frame.width), placeholder=\(placeholderWidth)"
                )
            }
        }
    }

    @MainActor
    func testVPSEditorRetainsFocusAcrossWidthChanges() throws {
        let store = UsageStore(path: ":memory:")
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local", nodeName: "Test Mac", clusterID: nil, clusterSecret: nil, timezone: nil
        ))
        let model = PanelModel()
        model.vpsServers = [("123456", "Tokyo VPS")]
        let view = SettingsView(
            model: model, operations: AsyncOperationStore(), windowModel: SettingsWindowModel(section: .network),
            updater: UpdateChecker(currentVersion: "0.1.31"), cluster: cluster,
            mesh: MeshMonitor(store: store, lighthouseURL: nil),
            initialVPSEditingVeid: "123456"
        )
        let host = NSHostingView(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: NSSize(width: 826, height: 620)),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        defer {
            window.orderOut(nil)
            window.contentView = nil
        }
        window.contentView = host
        host.frame = NSRect(origin: .zero, size: NSSize(width: 826, height: 620))
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func findNameField() throws -> NSTextField {
            try XCTUnwrap(host.descendants.compactMap { $0 as? NSTextField }
                .first { !($0 is NSSecureTextField) && $0.placeholderString == "名称" && $0.stringValue == "Tokyo VPS" })
        }
        func findKeyField() throws -> NSSecureTextField {
            try XCTUnwrap(host.descendants.compactMap { $0 as? NSSecureTextField }
                .first { $0.placeholderString?.contains("留空不换") == true })
        }

        let initialNameField = try findNameField()
        let initialKeyField = try findKeyField()
        XCTAssertTrue(window.makeFirstResponder(initialNameField))
        XCTAssertNotNil(initialNameField.currentEditor())

        for width in [CGFloat(586), CGFloat(826)] {
            window.setContentSize(NSSize(width: width, height: 620))
            host.frame = NSRect(origin: .zero, size: NSSize(width: width, height: 620))
            host.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))

            let currentNameField = try findNameField()
            let currentKeyField = try findKeyField()
            XCTAssertTrue(currentNameField === initialNameField, "Name field recreated when resizing to \(width)")
            XCTAssertTrue(currentKeyField === initialKeyField, "Key field recreated when resizing to \(width)")
            XCTAssertNotNil(currentNameField.currentEditor(), "Name field lost active editor when resizing to \(width)")
        }
    }

    @MainActor
    func testAccountsAndDevicePlaceholdersFitAtNarrowWidth() throws {
        let narrow = NSSize(width: 586, height: 500)
        for language in [AppLanguage.chinese, .english] {
            AppLanguage.current = language
            for state in [ClaudeCredentialState.automatic, .configured, .invalid] {
                let model = PanelModel()
                model.claudeCredentialState = state
                let host = render(settings(.accounts, model: model), size: narrow)
                let field = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSecureTextField }.first)
                let placeholder = try XCTUnwrap(field.placeholderString)
                let font = field.font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
                let placeholderWidth = NSAttributedString(string: placeholder, attributes: [.font: font]).size().width
                let textRect = field.cell?.titleRect(forBounds: field.bounds) ?? field.bounds.insetBy(dx: 6, dy: 0)
                XCTAssertGreaterThanOrEqual(textRect.width, placeholderWidth, "\(language) \(state) \(placeholder)")
                XCTAssertGreaterThanOrEqual(field.frame.width, placeholderWidth + 12, "\(language) \(state) \(placeholder)")
            }

            let deviceModel = PanelModel()
            deviceModel.deviceConnectionEnabled = true
            let deviceHost = render(settings(.device, model: deviceModel), size: narrow)
            let deviceField = try XCTUnwrap(
                deviceHost.descendants.compactMap { $0 as? NSTextField }
                    .first { $0.placeholderString?.contains("192.168.1.50:8766") == true }
            )
            let placeholder = try XCTUnwrap(deviceField.placeholderString)
            let font = deviceField.font ?? NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
            let placeholderWidth = NSAttributedString(string: placeholder, attributes: [.font: font]).size().width
            let textRect = deviceField.cell?.titleRect(forBounds: deviceField.bounds) ?? deviceField.bounds.insetBy(dx: 6, dy: 0)
            XCTAssertGreaterThanOrEqual(textRect.width, placeholderWidth, "\(language) device \(placeholder)")
            XCTAssertGreaterThanOrEqual(deviceField.frame.width, placeholderWidth + 12, "\(language) device \(placeholder)")
        }
    }

    @MainActor
    func testGlobalShortcutControlsAndSelection() throws {
        let view = settings(.general)
        let model = view.windowModel
        var enabled: Bool?
        var binding: HotKeyBinding?
        model.onSelectGlobalHotKeyEnabled = { enabled = $0 }
        model.onSelectGlobalHotKeyBinding = { binding = $0 }
        XCTAssertTrue(model.globalHotKeyEnabled)
        XCTAssertEqual(model.globalHotKeyBinding, .defaultMainWindow)
        let host = render(view, size: NSSize(width: 586, height: 500))
        XCTAssertEqual(host.descendants.filter { $0 is NSSwitch }.count, 2)
        model.selectGlobalHotKeyEnabled(false)
        model.selectGlobalHotKeyBinding(HotKeyBinding.presets[1])
        XCTAssertEqual(enabled, false)
        XCTAssertEqual(binding, HotKeyBinding.presets[1])
        XCTAssertEqual(model.globalHotKeyBinding, binding)
        XCTAssertFalse(model.globalHotKeyEnabled)
        model.globalHotKeyConflict = "系统保留的快捷键"
        model.globalHotKeyError = "无法注册快捷键"
        host.layoutSubtreeIfNeeded()
        let scroll = try XCTUnwrap(host.descendants.compactMap { $0 as? NSScrollView }.first)
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertLessThanOrEqual(document.frame.width, scroll.contentSize.width)
    }

    func testSectionAndWindowBehaviorCallbacks() {
        let model = SettingsWindowModel()
        XCTAssertEqual(model.section, .general)
        model.section = .device
        XCTAssertEqual(model.section, .device)
        var close: WindowCloseBehavior?
        var dock: DockVisibilityPolicy?
        model.onSelectWindowCloseBehavior = { close = $0 }
        model.onSelectDockVisibilityPolicy = { dock = $0 }
        model.selectWindowCloseBehavior(.quitApp)
        model.selectDockVisibilityPolicy(.always)
        XCTAssertEqual(close, .quitApp)
        XCTAssertEqual(dock, .always)
        XCTAssertEqual(model.windowCloseBehavior, close)
        XCTAssertEqual(model.dockVisibilityPolicy, dock)
    }

    func testBridgeBaseURLStripsStatusEndpoint() {
        for base in ["http://192.168.1.10:8765", "http://127.0.0.1:8765"] {
            XCTAssertEqual(SettingsView.bridgeBaseURL(from: base + "/v1/status"), base)
            XCTAssertEqual(SettingsView.bridgeBaseURL(from: base), base)
            XCTAssertEqual(SettingsView.bridgeBaseURL(from: " \(base)/v1/status?check=1#info "), base)
        }
        XCTAssertEqual(SettingsView.bridgeBaseURL(from: "localhost:8765/v1/status/"), "localhost:8765")
        XCTAssertEqual(SettingsView.bridgeBaseURL(from: ""), "")
    }

    @MainActor
    func testDeviceAddressFollowsConnectionToggle() {
        for enabled in [true, false] {
            let view = settings(.device)
            view.model.deviceConnectionEnabled = enabled
            let controls = render(view).descendants
            XCTAssertTrue(controls.contains { $0 is NSSwitch })
            let placeholders = controls.compactMap { ($0 as? NSTextField)?.placeholderString }
            XCTAssertEqual(placeholders.contains("例如 192.168.1.50:8766"), enabled)
        }
    }

    @MainActor
    func testAbandoningVPSEditDropsOnlyFailedRetry() {
        let ops = AsyncOperationStore()
        var editing: String?
        let binding = Binding(get: { editing }, set: { editing = $0 })
        var retries = 0
        for next: String? in [nil, "456"] {
            editing = "123"
            ops.fail(.vpsValidation, message: "Invalid key") { retries += 1 }
            SettingsView.changeVPSEdit(to: next, editing: binding, operations: ops)
            XCTAssertEqual(editing, next)
            XCTAssertEqual(ops.phase(for: .vpsValidation), .idle)
            ops.retry(.vpsValidation)
            XCTAssertEqual(retries, 0)
        }

        ops.fail(.vpsValidation, message: "Invalid key") { retries += 1 }
        SettingsView.changeVPSEdit(to: "456", editing: binding, operations: ops)
        ops.retry(.vpsValidation)
        XCTAssertEqual(retries, 1)
        let request = CancellableOperation()
        ops.start(.vpsValidation, message: "Validating", handle: request)
        SettingsView.changeVPSEdit(to: nil, editing: binding, operations: ops)
        XCTAssertTrue(ops.isCurrent(request, for: .vpsValidation))
    }

    @MainActor
    func testVPSKeyRetryPreservesEditedLabel() throws {
        let model = PanelModel()
        var editing: String? = "123"
        var label = "Original"
        var key = "0123456789abcdef"
        var completion: ((Bool) -> Void)?
        model.onSaveVPS = { _, _, _, finish in completion = finish }
        SettingsView.saveVPSKey(model: model, veid: "123",
                                editing: Binding(get: { editing }, set: { editing = $0 }),
                                label: Binding(get: { label }, set: { label = $0 }),
                                input: Binding(get: { key }, set: { key = $0 }))
        let finish = try XCTUnwrap(completion)
        finish(false)
        label = "New draft"
        finish(true)
        XCTAssertEqual(editing, "123")
        XCTAssertEqual(label, "New draft")
        XCTAssertEqual(key, "0123456789abcdef")
    }

    @MainActor
    func testNetworkShowsLighthouseAndKiwiVMEditors() throws {
        let model = PanelModel()
        model.lighthouseURL = " 192.168.100.200:8767 "
        model.vpsServers = [("123", "Test VPS")]
        var saved: String?
        model.onSaveLighthouse = { saved = $0 }
        let view = settings(.network, model: model)
        let host = render(view)
        let fields = host.descendants.compactMap { $0 as? NSTextField }
        let address = try XCTUnwrap(fields.first { $0.placeholderString?.contains("Lighthouse") == true })
        XCTAssertEqual(address.stringValue, model.lighthouseURL)
        XCTAssertTrue(fields.contains { $0.placeholderString == "VM ID" })
        XCTAssertTrue(fields.contains { $0 is NSSecureTextField && $0.placeholderString == "API key" })
        XCTAssertNil(saved)
        view.saveLighthouse()
        XCTAssertEqual(saved, "192.168.100.200:8767")
        model.lighthouseURL = "192.168.100.201:8767"
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(address.stringValue, model.lighthouseURL)
    }

    @MainActor
    func testAdvancedShowsSessionAndUpdateSwitchesAndSystemStatus() {
        let view = settings(.advanced)
        view.model.bridgeAddress = "http://127.0.0.1:8765/v1/status"
        view.model.launchAtLogin = true
        let host = render(view)
        XCTAssertEqual(host.descendants.filter { $0 is NSSwitch }.count, 3)
        XCTAssertEqual(view.systemStatusRows.map(\.label), ["登录启动项", "ICMP 套接字", "本地 HTTP 桥接"])
        XCTAssertEqual(view.systemStatusRows.map(\.value),
                       ["已启用", view.mesh.icmpAvailable ? "可用" : "不可用", view.model.bridgeAddress])
    }

    @MainActor
    func testLanguageAndThemeChangesPreserveSelection() {
        let view = settings(.general)
        let host = render(view)
        XCTAssertEqual(SettingsSection.allCases.map(\.title), ["通用", "账号与同步", "电子纸屏幕", "网络与服务器", "高级与更新"])
        AppLanguage.current = .english
        view.model.language = .english
        view.model.theme = .violet
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(SettingsSection.allCases.map(\.title),
                       ["General", "Accounts & Sync", "E-Paper Screen", "Network & Servers", "Advanced & Updates"])
        XCTAssertEqual(view.windowModel.section, .general)
        XCTAssertEqual(host.descendants.compactMap { ($0 as? NSSegmentedControl)?.segmentCount }.sorted(), [3, 3, 3])
        AppLanguage.current = .auto
        XCTAssertEqual(AppLanguage.resolved, AppLanguage.systemDefault)
    }

    @MainActor
    func testClaudeCredentialSettingsUseSecureInputAndFitWindow() throws {
        let cases: [(ClaudeCredentialState, String)] = [
            (.automatic, "粘贴长期 token"),
            (.configured, "粘贴新 token 以替换"),
            (.invalid, "粘贴新 token 以修复"),
        ]
        for (state, placeholder) in cases {
            let view = settings(.accounts)
            let model = view.model
            model.claudeCredentialState = state
            let host = render(view)

            let field = try XCTUnwrap(host.descendants.compactMap { $0 as? NSSecureTextField }.first)
            let frame = host.convert(field.bounds, from: field)
            XCTAssertGreaterThanOrEqual(frame.minX, host.bounds.minX)
            XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
            XCTAssertEqual(
                field.placeholderString,
                placeholder
            )
            if state == .invalid {
                XCTAssertTrue(model.canRemoveClaudeCredential)
            }
        }
    }

    @MainActor
    func testLegacyClusterOffersCloudSignInInsteadOfPairing() {
        let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local-node",
            nodeName: "Local Mac",
            clusterID: "cluster-test",
            clusterSecret: Data(repeating: 1, count: 32).base64EncodedString(),
            timezone: "Asia/Singapore"
        ))
        let model = PanelModel()
        let host = render(SettingsView(
            model: model, operations: AsyncOperationStore(), windowModel: SettingsWindowModel(section: .accounts),
            updater: UpdateChecker(), cluster: cluster, mesh: MeshMonitor(store: store, lighthouseURL: nil)
        ))

        let placeholders = host.descendants
            .compactMap { ($0 as? NSTextField)?.placeholderString }
        XCTAssertFalse(placeholders.contains("Elink 密码"))
        XCTAssertFalse(placeholders.contains { $0.contains("配对码") || $0.contains("集群主机地址") })
        let auth = NSHostingView(rootView: CloudAuthView(cloud: cluster.cloud, close: {}))
        auth.frame = NSRect(origin: .zero, size: CloudAuthView.size)
        auth.layoutSubtreeIfNeeded()
        XCTAssertTrue(auth.descendants.contains { ($0 as? NSSecureTextField)?.placeholderString == "Elink 密码" })
        XCTAssertTrue(auth.descendants.contains { ($0 as? NSTextField)?.placeholderString == "name@example.com" })
    }

    @MainActor
    func testCloudAuthAppearanceOverridesSystemScheme() throws {
        let key = AppTheme.Appearance.defaultsKey
        let previous = UserDefaults.standard.object(forKey: key)
        addTeardownBlock { UserDefaults.standard.set(previous, forKey: key) }
        let cloud = settings(.accounts).cluster.cloud
        let cases: [(AppTheme.Appearance, ColorScheme, ColorScheme)] = [
            (.dark, .light, .dark), (.light, .dark, .light),
            (.auto, .dark, .dark), (.auto, .light, .light)
        ]
        for (appearance, system, expected) in cases {
            UserDefaults.standard.set(appearance.rawValue, forKey: key)
            let auth = CloudAuthView(cloud: cloud, close: {})
            let host = NSHostingView(rootView: auth.environment(\.colorScheme, system))
            host.frame = NSRect(origin: .zero, size: CloudAuthView.size)
            host.layoutSubtreeIfNeeded()
            XCTAssertTrue(host.descendants.contains { $0 is NSSecureTextField })
            let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: image)
            let background = try XCTUnwrap(image.colorAt(x: 10, y: 10)?.usingColorSpace(.sRGB))
            XCTAssertEqual(background.brightnessComponent < 0.5, expected == .dark, "\(appearance), \(system)")
        }
    }

    @MainActor
    func testCloudSettingsPreview() async throws {
        let path = NSTemporaryDirectory() + "elink-cloud-preview-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        let session = CloudSession(email: "elink.test@gmail.com", token: "preview",
                                   secret: .generate(timezone: "Asia/Singapore"))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CloudAPIStub.self]
        CloudAPIStub.handler = { request in
            if request.url?.path == "/v1/sync" {
                XCTAssertEqual(request.httpMethod, "POST")
                return (200, #"{"cursor":0,"records":[],"has_more":false}"#)
            }
            XCTAssertEqual(request.url?.path, "/v1/devices")
            XCTAssertEqual(request.httpMethod, "GET")
            return (200, """
            {"current":"mac","devices":[
                {"id":"mac","name":"MacBook Air","last_seen_at":1797249600},
                {"id":"mini","name":"Mac mini","last_seen_at":1797249400}
            ]}
            """)
        }
        defer { CloudAPIStub.handler = nil }
        let modes: [(String, CloudIdentity?)] = [
            ("entry", nil), ("login", nil), ("register", nil), ("expired", .expired(CloudIdentity.active(session).owner)),
            ("devices", .active(session))
        ]
        for (mode, identity) in modes {
            if mode == "devices" {
                store.upsertClusterNode(ClusterNodeRecord(nodeID: "mini", name: "Mac mini",
                                                          lastSeenAt: Date(), lastSyncAt: Date()))
            }
            let credentials = ClusterCredentials(nodeID: "mac", nodeName: "MacBook Air", cloud: identity)
            let cluster = ClusterManager(store: store, credentials: credentials,
                                         cloudAPI: CloudAPI(session: URLSession(configuration: config)))
            if mode == "devices" {
                let synced = await cluster.cloud.syncNow()
                XCTAssertTrue(synced)
                let refreshed = await cluster.cloud.refreshDevices()
                XCTAssertTrue(refreshed)
                XCTAssertEqual(cluster.cloud.devices.map(\.id), ["mac", "mini"])
            }
            let model = PanelModel()
            model.theme = .washi
            let view = SettingsView(
                model: model, operations: AsyncOperationStore(), windowModel: SettingsWindowModel(section: .accounts),
                updater: UpdateChecker(currentVersion: "0.1.31"), cluster: cluster,
                mesh: MeshMonitor(store: store, lighthouseURL: nil)
            )
            let host: NSView
            let inSettings = mode == "devices" || mode == "entry"
            if inSettings {
                host = render(view)
            } else {
                XCTAssertNotNil(CloudAuthView.artwork)
                let auth = CloudAuthView(cloud: cluster.cloud, registering: mode == "register", close: {})
                host = NSHostingView(rootView: auth.environment(\.colorScheme, mode == "expired" ? .dark : .light))
                host.frame = NSRect(origin: .zero, size: CloudAuthView.size)
            }
            host.layoutSubtreeIfNeeded()

            let fields = host.descendants.compactMap { $0 as? NSTextField }
            let secure = fields.compactMap { ($0 as? NSSecureTextField)?.placeholderString }
            if !inSettings { XCTAssertEqual(secure.count, mode == "register" ? 3 : 1) }
            XCTAssertEqual(secure.contains("Elink 密码"), mode == "login" || mode == "expired")
            XCTAssertEqual(secure.contains("新密码，至少 12 个字符"), mode == "register")
            XCTAssertEqual(secure.contains("确认新密码"), mode == "register")
            XCTAssertEqual(secure.contains("6 位邮件验证码"), mode == "register")
            for field in fields {
                let frame = host.convert(field.bounds, from: field)
                XCTAssertGreaterThanOrEqual(frame.minX, host.bounds.minX)
                XCTAssertLessThanOrEqual(frame.maxX, host.bounds.maxX)
                if !inSettings {
                    XCTAssertGreaterThanOrEqual(frame.minY, host.bounds.minY)
                    XCTAssertLessThanOrEqual(frame.maxY, host.bounds.maxY)
                    XCTAssertLessThanOrEqual(frame.maxX, host.bounds.midX)
                }
            }

            if let directory = ProcessInfo.processInfo.environment["ELINK_CLOUD_PREVIEW_DIR"] {
                let url = URL(fileURLWithPath: directory, isDirectory: true)
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                let image = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
                host.cacheDisplay(in: host.bounds, to: image)
                let png = try XCTUnwrap(image.representation(using: .png, properties: [:]))
                try png.write(to: url.appendingPathComponent("cloud-\(mode).png"))
            }
        }
    }

    func testClusterNodeDetailsResolveAddressForRemoteAndLocalNodes() {
        let remote = SettingsView.clusterNodeDetails(
            ClusterNodeRecord(nodeID: "node-b", name: "Studio",
                              endpoint: "http://10.1.7.106:8765",
                              lastSeenAt: Date(timeIntervalSince1970: 1_700_000_000),
                              lastSyncAt: nil),
            isLocal: false, localEndpoint: "http://192.168.1.2:8765", peers: []
        ).map(\.value)
        XCTAssertEqual(remote.first, "http://10.1.7.106:8765")
        XCTAssertTrue(remote.contains("node-b"), "详情应包含节点 ID，实际：\(remote)")
        XCTAssertTrue(remote.contains("尚未同步"), "从未同步的节点应说明未同步，实际：\(remote)")

        // 尚未记录 endpoint 时回落到 Bonjour 发现结果
        let discovered = SettingsView.clusterNodeDetails(
            ClusterNodeRecord(nodeID: "node-b", name: "Studio", endpoint: nil,
                              lastSeenAt: nil, lastSyncAt: nil),
            isLocal: false, localEndpoint: nil,
            peers: [DiscoveredClusterPeer(nodeID: "node-b", name: "Studio",
                                          endpoint: "http://10.1.7.9:8765",
                                          clusterID: "cluster-test", pairable: false)]
        ).map(\.value)
        XCTAssertEqual(discovered.first, "http://10.1.7.9:8765")

        // 本机节点记录不含 endpoint，改用局域网地址
        let local = SettingsView.clusterNodeDetails(
            ClusterNodeRecord(nodeID: "local-node", name: "Air", endpoint: nil,
                              lastSeenAt: Date(), lastSyncAt: nil),
            isLocal: true, localEndpoint: "http://192.168.1.2:8765", peers: []
        ).map(\.value)
        XCTAssertEqual(local, ["http://192.168.1.2:8765", "local-node"])
    }

    @MainActor
    func testTappedClusterNodeRevealsConnectionDetail() {
        let path = NSTemporaryDirectory() + "elink-panel-\(UUID().uuidString).db"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let store = UsageStore(path: path)
        store.upsertClusterNode(ClusterNodeRecord(
            nodeID: "node-b", name: "Studio",
            endpoint: "http://10.1.7.106:8765",
            lastSeenAt: Date(), lastSyncAt: Date()
        ))
        let cluster = ClusterManager(store: store, credentials: ClusterCredentials(
            nodeID: "local-node",
            nodeName: "Local Host",
            clusterID: "cluster-test",
            clusterSecret: Data(repeating: 1, count: 32).base64EncodedString(),
            timezone: "Asia/Singapore"
        ))

        func clusterCardHeight(expandedNodeID: String?) -> CGFloat {
            let model = PanelModel()
            let view = SettingsView(
                model: model, operations: AsyncOperationStore(), windowModel: SettingsWindowModel(section: .accounts),
                updater: UpdateChecker(), cluster: cluster,
                mesh: MeshMonitor(store: store, lighthouseURL: nil),
                initialExpandedNodeID: expandedNodeID
            )
            let host = render(view, size: NSSize(width: 720, height: 240))
            return host.fittingSize.height
        }

        XCTAssertGreaterThan(clusterCardHeight(expandedNodeID: "node-b"),
                             clusterCardHeight(expandedNodeID: nil),
                             "点击节点后应展开连接信息，内容应变高")
        XCTAssertEqual(clusterCardHeight(expandedNodeID: "missing-node"),
                       clusterCardHeight(expandedNodeID: nil),
                       "只有被点击的节点会展开")
    }
}
