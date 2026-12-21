import AppKit
import ApplicationServices
import Carbon

enum WeTypeSettings {
    enum Problem: String {
        case microphone = "请在微信输入法的语音设置里选择 Voice Isolator Microphone，再打开免按键听写。"
        case shortcut = "请将微信输入法的「按住说话」设为左 Command（Win 键），再重试。"
        case unavailable = "无法确认微信输入法的音源和按键设置，暂不自动听写。"
    }

    static func problem() -> Problem? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WeType/mmkv/wetype.settings")
        guard let data = try? Data(contentsOf: url) else { return .unavailable }
        return problem(in: data)
    }

    static func problem(in data: Data) -> Problem? {
        guard data.count >= 4 else { return .unavailable }
        let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian)
        guard length > 0, length <= data.count - 4 else { return .unavailable }
        let limit = 4 + length
        func field(_ key: String) -> Data? {
            let marker = Data([UInt8(key.utf8.count)] + key.utf8)
            guard let end = data.range(of: marker, options: .backwards, in: 4..<limit)?.upperBound,
                  end < limit else { return nil }
            let size = Int(data[end])
            guard size > 0, size < 128, end + 1 + size <= limit else { return nil }
            return data.subdata(in: end + 1..<end + 1 + size)
        }
        func text(_ key: String) -> String? {
            guard let bytes = field(key), bytes.first == UInt8(bytes.count - 1) else { return nil }
            return String(bytes: bytes.dropFirst(), encoding: .utf8)
        }
        guard let source = text("voice.input.preferredDeviceUID.v2") else { return .unavailable }
        guard source == virtualDeviceUID else { return .microphone }
        guard text("voicePTTShortcut_keyCodes") == "[55]", field("voicePTTHotKey") == Data([1]),
              field("voicePTTShortcut_tapCount") == Data([1]) else { return .shortcut }
        return nil
    }
}

@MainActor
final class WeTypeShortcut {
    static let bundleID = "com.tencent.inputmethod.wetype"
    private var releaseEvent: CGEvent?
    private var target: AXUIElement?

    static var permitted: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }
    static var manualKeyDown: Bool {
        CGEventSource.keyState(.hidSystemState, key: CGKeyCode(kVK_Command))
    }

    var hasEditor: Bool { target != nil }

    static func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        if AXIsProcessTrustedWithOptions(options as CFDictionary) { _ = CGRequestPostEventAccess() }
    }

    private static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    private static func focusedEditor() -> AXUIElement? {
        guard !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let bundle = TISGetInputSourceProperty(source, kTISPropertyBundleID),
              Unmanaged<CFString>.fromOpaque(bundle).takeUnretainedValue() as String == bundleID else { return nil }
        let application = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(application, 0.08)
        guard let current = attribute(application, kAXFocusedUIElementAttribute),
              CFGetTypeID(current) == AXUIElementGetTypeID() else { return nil }
        let editor = current as! AXUIElement
        AXUIElementSetMessagingTimeout(editor, 0.08)
        guard let role = attribute(editor, kAXRoleAttribute) as? String,
              attribute(editor, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
              attribute(editor, "AXProtectedContent") as? Bool != true,
              attribute(editor, kAXEnabledAttribute) as? Bool != false else { return nil }
        let textInput = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole].contains(role)
        guard (attribute(editor, "AXEditable") as? Bool) ?? textInput else { return nil }
        return editor
    }

    func refreshEditor() -> Bool {
        let editor = Self.focusedEditor()
        if let target, let editor, CFEqual(target, editor) { return false }
        if target == nil && editor == nil { return false }
        target = editor
        return true
    }

    func forgetEditor() {
        target = nil
    }

    func press() -> Bool {
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        guard releaseEvent == nil, let target, let editor = Self.focusedEditor(), CFEqual(editor, target),
              CGEventSource.flagsState(.hidSystemState).intersection(modifiers).isEmpty,
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Command), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Command), keyDown: false)
        else { return false }
        down.type = .flagsChanged
        up.type = .flagsChanged
        down.flags = [.maskCommand, CGEventFlags(rawValue: 0x08)]
        up.flags = []
        releaseEvent = up
        down.post(tap: .cghidEventTap)
        return true
    }

    func release() {
        releaseEvent?.post(tap: .cghidEventTap)
        releaseEvent = nil
    }
}
