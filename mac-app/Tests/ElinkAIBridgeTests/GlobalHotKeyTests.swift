import AppKit
import Carbon.HIToolbox
import XCTest
@testable import ElinkAIBridge

final class GlobalHotKeyTests: XCTestCase {
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let suite = UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults = preferences
        addTeardownBlock { preferences.removePersistentDomain(forName: suite) }
    }

    private func fallback(_ code: UInt32) -> String? {
        HotKeyBinding.keyEquivalent(for: code, layoutProvider: { nil })
    }

    func testTranslatedKeyDrivesDisplayAndMenuConflict() {
        let binding = HotKeyBinding.defaultMainWindow
        let menu = NSMenu()
        let item = menu.addItem(withTitle: "Dot", action: nil, keyEquivalent: ".")
        item.keyEquivalentModifierMask = binding.cocoaModifiers
        let translate: (UInt32) -> String? = { code in
            code == UInt32(kVK_ANSI_E) ? "." : nil
        }
        XCTAssertEqual(binding.displayString(translating: translate), "⌥⌘.")
        XCTAssertNil(binding.conflictDescription(against: menu, translating: fallback))
        XCTAssertTrue(binding.conflictDescription(against: menu, translating: translate)?.contains("Dot") == true)
    }

    func testDefaultRoundTripAndCorruptPreferences() throws {
        XCTAssertTrue(GlobalHotKeySettings.isEnabled(in: defaults))
        XCTAssertEqual(GlobalHotKeySettings.binding(in: defaults), .defaultMainWindow)
        XCTAssertEqual(HotKeyBinding.defaultMainWindow.displayString(translating: fallback), "⌥⌘E")
        GlobalHotKeySettings.setEnabled(false, in: defaults)
        GlobalHotKeySettings.setBinding(HotKeyBinding.presets[1], in: defaults)
        XCTAssertFalse(GlobalHotKeySettings.isEnabled(in: defaults))
        XCTAssertEqual(GlobalHotKeySettings.binding(in: defaults), HotKeyBinding.presets[1])
        defaults.set(Data("invalid".utf8), forKey: GlobalHotKeySettings.bindingKey)
        XCTAssertEqual(GlobalHotKeySettings.binding(in: defaults), .defaultMainWindow)
        let invalid = HotKeyBinding(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(shiftKey))
        defaults.set(try JSONEncoder().encode(invalid), forKey: GlobalHotKeySettings.bindingKey)
        XCTAssertEqual(GlobalHotKeySettings.binding(in: defaults), .defaultMainWindow)
        XCTAssertFalse(GlobalHotKeySettings.isEnabled(in: defaults))
    }

    func testBindingsAndConflicts() {
        let menu = AppMenu.makeMainMenu(target: nil)
        XCTAssertEqual(HotKeyBinding.presets.map { $0.displayString(translating: fallback) },
                        ["⌥⌘E", "⌃⌥E", "⇧⌘E", "⌥⌘Space"])
        for binding in HotKeyBinding.presets {
            XCTAssertTrue(binding.isValid)
            XCTAssertNil(binding.conflictDescription(against: menu, translating: fallback))
        }
        var binding = HotKeyBinding.defaultMainWindow
        XCTAssertEqual(binding.cocoaModifiers, [.option, .command])
        XCTAssertEqual(fallback(binding.keyCode), "e")
        binding.modifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        XCTAssertEqual(binding.displayString(translating: fallback), "⌃⌥⇧⌘E")
        for modifiers in [0, shiftKey, cmdKey | alphaLock] {
            binding.modifiers = UInt32(modifiers)
            XCTAssertFalse(binding.isValid)
        }
        binding.modifiers = UInt32(cmdKey)
        binding.keyCode = .max
        XCTAssertFalse(binding.isValid)
        binding.keyCode = UInt32(kVK_ANSI_N)
        XCTAssertNil(binding.conflictDescription(against: menu, translating: fallback))
        for code in [kVK_ANSI_Comma, kVK_ANSI_1] {
            binding.keyCode = UInt32(code)
            XCTAssertTrue(binding.isValid)
            XCTAssertNil(binding.conflictDescription(against: nil, translating: fallback))
            XCTAssertNotNil(binding.conflictDescription(against: menu, translating: fallback))
        }
        for code in [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M, kVK_Tab, kVK_Space] {
            binding.keyCode = UInt32(code)
            XCTAssertNotNil(binding.conflictDescription(against: nil, translating: fallback))
        }
    }

    func testManagerKeepsEligibleBindingAndRefreshesTriggerUntilConflict() {
        var registrations = 0, removals = 0
        var trigger: (() -> Void)?
        let manager = GlobalHotKeyManager(hooks: .init(register: { _, callback in
            registrations += 1
            trigger = callback
            return .success(NSObject())
        }, unregister: { _ in removals += 1 }))
        manager.apply(enabled: true, binding: .defaultMainWindow) { XCTFail("旧回调") }
        var fired = false
        manager.apply(enabled: true, binding: .defaultMainWindow) { fired = true }
        trigger?()
        XCTAssertTrue(fired)
        XCTAssertEqual(registrations, 1)
        XCTAssertEqual(removals, 0)

        let other = HotKeyBinding.presets[1]
        manager.apply(enabled: true, binding: other) {}
        XCTAssertEqual(registrations, 2)
        XCTAssertEqual(removals, 1)
        manager.apply(enabled: false, binding: other) {}
        XCTAssertFalse(manager.isRegistered)
        XCTAssertEqual(removals, 2)
        manager.apply(enabled: true, binding: other) {}
        XCTAssertEqual(registrations, 3)
    }

    func testManagerReplacesTokenAndReleasesItOnDisableAndDeinit() {
        var events: [String] = []
        var trigger: (() -> Void)?
        var manager: GlobalHotKeyManager? = GlobalHotKeyManager(hooks: .init(
            register: { binding, callback in
                events.append(binding.displayString(translating: self.fallback))
                trigger = callback
                return .success(NSObject())
            }, unregister: { _ in
                trigger = nil
                events.append("remove")
            }
        ))
        manager?.apply(enabled: true, binding: .defaultMainWindow) { events.append("open") }
        XCTAssertEqual(manager?.isRegistered, true)
        trigger?()
        manager?.apply(enabled: true, binding: HotKeyBinding.presets[1]) { events.append("focus") }
        trigger?()
        manager?.apply(enabled: false, binding: .defaultMainWindow) {}
        XCTAssertEqual(manager?.isRegistered, false)
        XCTAssertNil(trigger)
        manager?.apply(enabled: true, binding: .defaultMainWindow) {}
        manager?.unregister()
        manager?.unregister()
        manager?.apply(enabled: true, binding: .defaultMainWindow) {}
        manager = nil
        XCTAssertNil(trigger)
        XCTAssertEqual(events, ["⌥⌘E", "open", "remove", "⌃⌥E", "focus", "remove",
                                "⌥⌘E", "remove", "⌥⌘E", "remove"])
    }

    func testManagerRejectsInvalidBindingAndReportsRegistrationFailure() {
        var attempts = 0
        let manager = GlobalHotKeyManager(hooks: .init(register: { _, _ in
            attempts += 1
            return .failure(.registrationFailed(-9878))
        }, unregister: { _ in XCTFail("没有已注册的快捷键") }))
        manager.apply(enabled: true, binding: .init(keyCode: 0, modifiers: 0)) {}
        XCTAssertEqual(manager.lastError, .invalidBinding)
        XCTAssertEqual(attempts, 0)
        manager.apply(enabled: true, binding: .defaultMainWindow) {}
        XCTAssertEqual(manager.lastError, .registrationFailed(-9878))
        XCTAssertEqual(attempts, 1)
        XCTAssertFalse(manager.isRegistered)
        manager.apply(enabled: false, binding: .defaultMainWindow) {}
        XCTAssertNil(manager.lastError)
    }

    @MainActor
    func testRouterStartupTriggerSettingsAndTermination() throws {
        var trigger: (() -> Void)?
        var registered: [HotKeyBinding] = []
        var removals = 0
        var presentations = 0
        let runtime = makeWindowRuntime(defaults: defaults)
        let router = WindowRouter(runtime: runtime, defaults: defaults, hooks: .init(
            applyActivationPolicy: { _ in }, activateApp: { XCTFail("不应激活应用") },
            installMainMenu: { _, _ in },
            globalHotKeyHooks: .init(register: { binding, callback in
                registered.append(binding)
                if binding == HotKeyBinding.presets[2] {
                    return .failure(.registrationFailed(OSStatus(eventHotKeyExistsErr)))
                }
                trigger = callback
                return .success(NSObject())
            }, unregister: { _ in
                trigger = nil
                removals += 1
            }),
            presentMainWindow: { window in
                XCTAssertFalse(window.isVisible)
                presentations += 1
            }
        ))
        XCTAssertTrue(registered.isEmpty)
        router.installMenuAndInitialPolicy(into: .shared)
        let settings = router.settingsModel
        XCTAssertEqual(registered, [.defaultMainWindow])
        XCTAssertTrue(settings.globalHotKeyEnabled)
        XCTAssertEqual(runtime.model.globalHotKeyDisplay, HotKeyBinding.defaultMainWindow.displayString)
        trigger?()
        let first = try XCTUnwrap(router.mainWindow)
        first.model.selectSection(.mesh)
        trigger?()
        XCTAssertEqual(presentations, 2)
        XCTAssertTrue(router.mainWindow === first)
        XCTAssertEqual(first.model.destination.section, .mesh)
        settings.selectGlobalHotKeyBinding(HotKeyBinding.presets[1])
        XCTAssertEqual(GlobalHotKeySettings.binding(in: defaults), HotKeyBinding.presets[1])
        XCTAssertEqual(runtime.model.globalHotKeyDisplay, HotKeyBinding.presets[1].displayString)
        settings.selectGlobalHotKeyEnabled(false)
        XCTAssertFalse(GlobalHotKeySettings.isEnabled(in: defaults))
        XCTAssertNil(runtime.model.globalHotKeyDisplay)
        XCTAssertNil(trigger)
        settings.selectGlobalHotKeyBinding(.init(keyCode: UInt32(kVK_Space), modifiers: UInt32(cmdKey)))
        settings.selectGlobalHotKeyEnabled(true)
        XCTAssertNotNil(settings.globalHotKeyConflict)
        XCTAssertEqual(registered.count, 2)
        settings.selectGlobalHotKeyBinding(HotKeyBinding.presets[2])
        XCTAssertNil(settings.globalHotKeyConflict)
        XCTAssertEqual(settings.globalHotKeyError, tr("该快捷键已被其他应用占用，请尝试其他组合。",
                                                       "This shortcut is already in use by another app. Try another combination."))
        XCTAssertNil(runtime.model.globalHotKeyDisplay)
        settings.selectGlobalHotKeyBinding(.defaultMainWindow)
        XCTAssertNil(settings.globalHotKeyError)
        XCTAssertTrue(router.hotKeyManager.isRegistered)
        router.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        XCTAssertFalse(router.hotKeyManager.isRegistered)
        XCTAssertNil(trigger)
        XCTAssertEqual(removals, 3)
        first.window?.close()
    }
}
