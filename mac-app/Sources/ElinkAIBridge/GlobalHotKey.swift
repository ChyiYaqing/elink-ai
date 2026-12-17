import AppKit
import Carbon.HIToolbox

struct HotKeyBinding: Equatable, Hashable, Codable {
    var keyCode: UInt32
    var modifiers: UInt32

    static let defaultMainWindow = HotKeyBinding(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(optionKey | cmdKey))
    static let presets: [HotKeyBinding] = [
        .defaultMainWindow,
        HotKeyBinding(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | optionKey)),
        HotKeyBinding(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(shiftKey | cmdKey)),
        HotKeyBinding(keyCode: UInt32(kVK_Space), modifiers: UInt32(optionKey | cmdKey)),
    ]

    private static let keys: [Int: String] = [
        kVK_ANSI_A: "a", kVK_ANSI_B: "b", kVK_ANSI_C: "c", kVK_ANSI_D: "d",
        kVK_ANSI_E: "e", kVK_ANSI_F: "f", kVK_ANSI_G: "g", kVK_ANSI_H: "h",
        kVK_ANSI_I: "i", kVK_ANSI_J: "j", kVK_ANSI_K: "k", kVK_ANSI_L: "l",
        kVK_ANSI_M: "m", kVK_ANSI_N: "n", kVK_ANSI_O: "o", kVK_ANSI_P: "p",
        kVK_ANSI_Q: "q", kVK_ANSI_R: "r", kVK_ANSI_S: "s", kVK_ANSI_T: "t",
        kVK_ANSI_U: "u", kVK_ANSI_V: "v", kVK_ANSI_W: "w", kVK_ANSI_X: "x",
        kVK_ANSI_Y: "y", kVK_ANSI_Z: "z", kVK_Space: " ",
        kVK_ANSI_0: "0", kVK_ANSI_1: "1", kVK_ANSI_2: "2", kVK_ANSI_3: "3",
        kVK_ANSI_4: "4", kVK_ANSI_5: "5", kVK_ANSI_6: "6", kVK_ANSI_7: "7",
        kVK_ANSI_8: "8", kVK_ANSI_9: "9", kVK_ANSI_Comma: ",", kVK_ANSI_Period: ".",
        kVK_ANSI_Minus: "-", kVK_ANSI_Equal: "=", kVK_ANSI_Grave: "`",
        kVK_ANSI_LeftBracket: "[", kVK_ANSI_RightBracket: "]", kVK_ANSI_Backslash: "\\",
        kVK_ANSI_Semicolon: ";", kVK_ANSI_Quote: "'", kVK_ANSI_Slash: "/",
    ]

    var keyEquivalent: String? { Self.keyEquivalent(for: keyCode) }

    static func keyEquivalent(for keyCode: UInt32) -> String? {
        guard keyCode != kVK_Space else { return " " }
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue() else {
            return keys[Int(keyCode)]
        }
        // 布局数据由输入源持有，翻译完成前不能释放它。
        return withExtendedLifetime(source) {
            keyEquivalent(for: keyCode) {
                guard let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
                let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
                return UnsafeRawPointer(CFDataGetBytePtr(data))?.assumingMemoryBound(to: UCKeyboardLayout.self)
            }
        }
    }

    static func keyEquivalent(for keyCode: UInt32, layoutProvider: () -> UnsafePointer<UCKeyboardLayout>?) -> String? {
        guard keyCode != kVK_Space else { return " " }
        guard let code = UInt16(exactly: keyCode), let layout = layoutProvider() else { return keys[Int(keyCode)] }
        var state: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        let status = UCKeyTranslate(layout, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                                    OptionBits(kUCKeyTranslateNoDeadKeysMask), &state, characters.count,
                                    &length, &characters)
        guard status == noErr, length > 0 else { return keys[Int(keyCode)] }
        return String(utf16CodeUnits: characters, count: length).lowercased()
    }

    var isValid: Bool {
        modifiers & UInt32(cmdKey | optionKey | controlKey) != 0
            && modifiers & ~UInt32(cmdKey | optionKey | controlKey | shiftKey) == 0
            && Self.keys[Int(keyCode)] != nil
    }

    var cocoaModifiers: NSEvent.ModifierFlags {
        var result: NSEvent.ModifierFlags = []
        if modifiers & UInt32(controlKey) != 0 { result.insert(.control) }
        if modifiers & UInt32(optionKey) != 0 { result.insert(.option) }
        if modifiers & UInt32(shiftKey) != 0 { result.insert(.shift) }
        if modifiers & UInt32(cmdKey) != 0 { result.insert(.command) }
        return result
    }

    var displayString: String { displayString(translating: Self.keyEquivalent(for:)) }

    func displayString(translating translate: (UInt32) -> String?) -> String {
        let keyEquivalent = translate(keyCode)
        let flags = cocoaModifiers
        var text = ""
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        return text + (keyEquivalent == " " ? "Space" : keyEquivalent?.uppercased() ?? "?")
    }

    func conflictDescription(against menu: NSMenu?,
                             translating translate: (UInt32) -> String? = Self.keyEquivalent(for:)) -> String? {
        let keyEquivalent = translate(keyCode)
        if cocoaModifiers == .command,
           keyCode == UInt32(kVK_Tab) || ["q", "w", "h", "m", " "].contains(keyEquivalent ?? "") {
            return tr("系统保留的快捷键", "Reserved by macOS")
        }
        guard let keyEquivalent else { return nil }
        return menuConflict(in: menu, keyEquivalent: keyEquivalent)
    }

    private func menuConflict(in menu: NSMenu?, keyEquivalent: String) -> String? {
        for item in menu?.items ?? [] {
            if item.keyEquivalent.lowercased() == keyEquivalent && item.keyEquivalentModifierMask == cocoaModifiers {
                return tr("与「\(item.title)」冲突", "Conflicts with “\(item.title)”")
            }
            if let submenu = item.submenu, let conflict = menuConflict(in: submenu, keyEquivalent: keyEquivalent) {
                return conflict
            }
        }
        return nil
    }
}

enum GlobalHotKeySettings {
    static let enabledKey = "elink_global_hotkey_enabled"
    static let bindingKey = "elink_global_hotkey_binding"

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }

    static func binding(in defaults: UserDefaults = .standard) -> HotKeyBinding {
        guard let data = defaults.data(forKey: bindingKey),
              let binding = try? JSONDecoder().decode(HotKeyBinding.self, from: data),
              binding.isValid else { return .defaultMainWindow }
        return binding
    }

    static func setBinding(_ binding: HotKeyBinding, in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(binding), forKey: bindingKey)
    }
}

final class GlobalHotKeyManager {
    enum HotKeyError: Error, Equatable {
        case invalidBinding
        case registrationFailed(OSStatus)
    }

    struct Hooks {
        var register: (HotKeyBinding, @escaping () -> Void) -> Result<AnyObject, HotKeyError>
        var unregister: (AnyObject) -> Void

        static let live = Hooks(register: { binding, onTrigger in
            let token = CarbonHotKey(onTrigger: onTrigger)
            let status = token.register(binding)
            return status == noErr ? .success(token) : .failure(.registrationFailed(status))
        }, unregister: { ($0 as? CarbonHotKey)?.unregister() })
    }

    private let hooks: Hooks
    private var token: AnyObject?
    private var triggerHandler: (() -> Void)?
    private(set) var activeBinding: HotKeyBinding?
    var isRegistered: Bool { token != nil }
    private(set) var lastError: HotKeyError?

    init(hooks: Hooks = .live) {
        self.hooks = hooks
    }

    func apply(enabled: Bool, binding: HotKeyBinding, onTrigger: @escaping () -> Void) {
        lastError = nil
        if enabled && binding.isValid && isRegistered && activeBinding == binding {
            triggerHandler = onTrigger
            return
        }
        unregister()
        guard enabled else { return }
        guard binding.isValid else {
            lastError = .invalidBinding
            return
        }
        switch hooks.register(binding, { [weak self] in self?.triggerHandler?() }) {
        case let .success(token):
            self.token = token
            activeBinding = binding
            triggerHandler = onTrigger
        case let .failure(error): lastError = error
        }
    }

    func unregister() {
        activeBinding = nil
        triggerHandler = nil
        guard let token else { return }
        self.token = nil
        hooks.unregister(token)
    }

    deinit { unregister() }
}

private final class CarbonHotKey {
    private let identifier = EventHotKeyID(signature: 0x454C4B48, id: 1) // ELKH
    private let onTrigger: () -> Void
    private var handler: EventHandlerRef?
    private var hotKey: EventHotKeyRef?

    init(onTrigger: @escaping () -> Void) {
        self.onTrigger = onTrigger
    }

    func register(_ binding: HotKeyBinding) -> OSStatus {
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let target = GetApplicationEventTarget()
        let status = InstallEventHandler(target, { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let token = Unmanaged<CarbonHotKey>.fromOpaque(context).takeUnretainedValue()
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.signature == token.identifier.signature, id.id == token.identifier.id else {
                return OSStatus(eventNotHandledErr)
            }
            token.onTrigger()
            return noErr
        }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        guard status == noErr else { return status }
        let registration = RegisterEventHotKey(binding.keyCode, binding.modifiers, identifier, target,
                                               OptionBits(kEventHotKeyExclusive), &hotKey)
        if registration != noErr { unregister() }
        return registration
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
    }

    deinit { unregister() }
}
