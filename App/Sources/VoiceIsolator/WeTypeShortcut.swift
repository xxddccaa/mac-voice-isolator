import AppKit
import ApplicationServices
import Carbon

enum WeTypeShortcutKey: String, CaseIterable, Identifiable {
    case leftCommand
    case rightCommand
    case leftOption
    case rightOption
    case leftControl
    case rightControl
    case leftShift
    case rightShift

    private static let defaultsKey = "handsFreeShortcutKey"

    var id: String { rawValue }

    init(defaults: UserDefaults) {
        self = defaults.string(forKey: Self.defaultsKey).flatMap(Self.init(rawValue:)) ?? .leftCommand
    }

    init?(keyCodeList text: String) {
        guard let match = Self.allCases.first(where: { "[\($0.keyCode)]" == text }) else { return nil }
        self = match
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }

    var keyCode: CGKeyCode {
        switch self {
        case .leftCommand: return CGKeyCode(kVK_Command)
        case .rightCommand: return CGKeyCode(kVK_RightCommand)
        case .leftOption: return CGKeyCode(kVK_Option)
        case .rightOption: return CGKeyCode(kVK_RightOption)
        case .leftControl: return CGKeyCode(kVK_Control)
        case .rightControl: return CGKeyCode(kVK_RightControl)
        case .leftShift: return CGKeyCode(kVK_Shift)
        case .rightShift: return CGKeyCode(kVK_RightShift)
        }
    }

    var eventFlags: CGEventFlags {
        switch self {
        case .leftCommand: return [.maskCommand, CGEventFlags(rawValue: UInt64(NX_DEVICELCMDKEYMASK))]
        case .rightCommand: return [.maskCommand, CGEventFlags(rawValue: UInt64(NX_DEVICERCMDKEYMASK))]
        case .leftOption: return [.maskAlternate, CGEventFlags(rawValue: UInt64(NX_DEVICELALTKEYMASK))]
        case .rightOption: return [.maskAlternate, CGEventFlags(rawValue: UInt64(NX_DEVICERALTKEYMASK))]
        case .leftControl: return [.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICELCTLKEYMASK))]
        case .rightControl: return [.maskControl, CGEventFlags(rawValue: UInt64(NX_DEVICERCTLKEYMASK))]
        case .leftShift: return [.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICELSHIFTKEYMASK))]
        case .rightShift: return [.maskShift, CGEventFlags(rawValue: UInt64(NX_DEVICERSHIFTKEYMASK))]
        }
    }

    var displayName: String {
        switch self {
        case .leftCommand: return "左 Command（左 Win）"
        case .rightCommand: return "右 Command（右 Win）"
        case .leftOption: return "左 Option（左 Alt）"
        case .rightOption: return "右 Option（右 Alt）"
        case .leftControl: return "左 Control"
        case .rightControl: return "右 Control"
        case .leftShift: return "左 Shift"
        case .rightShift: return "右 Shift"
        }
    }

    var shortName: String {
        switch self {
        case .leftCommand: return "左 Command"
        case .rightCommand: return "右 Command"
        case .leftOption: return "左 Option"
        case .rightOption: return "右 Option"
        case .leftControl: return "左 Control"
        case .rightControl: return "右 Control"
        case .leftShift: return "左 Shift"
        case .rightShift: return "右 Shift"
        }
    }
}

enum WeTypeSettings {
    enum Problem: Equatable {
        case microphone
        case shortcut(expected: WeTypeShortcutKey, detected: WeTypeShortcutKey?)
        case unavailable

        var message: String {
            switch self {
            case .microphone:
                return "请在微信输入法的语音设置里选择 Voice Isolator Microphone，再打开免按键听写。"
            case let .shortcut(expected, detected):
                if let detected {
                    return "微信输入法当前为「\(detected.displayName)」，与应用选择的「\(expected.displayName)」不一致。请将「触发按键」改为「\(detected.displayName)」，或在微信输入法中改为「\(expected.displayName)」。"
                }
                return "请将微信输入法的「按住说话」设为单次按住「\(expected.displayName)」，再重试。"
            case .unavailable:
                return "无法确认微信输入法的音源和按键设置，暂不自动听写。"
            }
        }
    }

    static func problem(expected: WeTypeShortcutKey = .leftCommand) -> Problem? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/WeType/mmkv/wetype.settings")
        // Read directly without mtime caching: MMKV mutates its pre-allocated
        // file in place via writable mmap(), which does not reliably bump mtime
        // or file size immediately on Darwin.
        guard let data = try? Data(contentsOf: url) else { return .unavailable }
        return problem(in: data, expected: expected)
    }

    static func problem(in data: Data, expected: WeTypeShortcutKey = .leftCommand) -> Problem? {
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
        guard let keyCodes = text("voicePTTShortcut_keyCodes"),
              field("voicePTTHotKey") == Data([1]),
              field("voicePTTShortcut_tapCount") == Data([1]) else {
            return .shortcut(expected: expected, detected: nil)
        }
        let detected = WeTypeShortcutKey(keyCodeList: keyCodes)
        guard detected == expected else {
            return .shortcut(expected: expected, detected: detected)
        }
        return nil
    }
}

@MainActor
final class WeTypeShortcut {
    static let bundleID = "com.tencent.inputmethod.wetype"
    var key: WeTypeShortcutKey = .leftCommand {
        didSet {
            if oldValue != key { release() }
        }
    }
    private var releaseEvent: CGEvent?
    private var target: AXUIElement?
    private let axQueue = DispatchQueue(label: "VoiceIsolator.AXEditorCheck", qos: .userInitiated)
    private var editorCheckInFlight = false
    private var editorGeneration = 0

    static var permitted: Bool { AXIsProcessTrusted() && CGPreflightPostEventAccess() }
    var manualKeyDown: Bool {
        CGEventSource.keyState(.hidSystemState, key: key.keyCode)
    }

    var hasEditor: Bool { target != nil }

    static func requestPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        if AXIsProcessTrustedWithOptions(options as CFDictionary) { _ = CGRequestPostEventAccess() }
    }

    private nonisolated static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        var result: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, key as CFString, &result) == .success else { return nil }
        return result
    }

    /// Fast main-thread preflight: returns the frontmost external app's PID only
    /// when WeType is active and secure text input is off.
    private static func activeWeTypeTargetPID() -> pid_t? {
        guard !IsSecureEventInputEnabled(),
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let bundle = TISGetInputSourceProperty(source, kTISPropertyBundleID),
              Unmanaged<CFString>.fromOpaque(bundle).takeUnretainedValue() as String == bundleID else { return nil }
        return app.processIdentifier
    }

    /// Queries Accessibility attributes for `pid`; safe to call off the main thread.
    private nonisolated static func queryFocusedEditor(pid: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(pid)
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

    private static func focusedEditor() -> AXUIElement? {
        guard let pid = activeWeTypeTargetPID() else { return nil }
        return queryFocusedEditor(pid: pid)
    }

    private func applyEditor(_ editor: AXUIElement?) -> Bool {
        if let target, let editor, CFEqual(target, editor) { return false }
        if target == nil && editor == nil { return false }
        target = editor
        return true
    }

    func refreshEditor() -> Bool {
        editorGeneration += 1
        return applyEditor(Self.focusedEditor())
    }

    /// Refreshes the focused editable element without blocking the main thread on
    /// Accessibility IPC. Calls `onChange` on the main actor only when focus changed.
    func refreshEditorAsync(onChange: @escaping @MainActor () -> Void) {
        guard let pid = Self.activeWeTypeTargetPID() else {
            editorGeneration += 1
            if applyEditor(nil) { onChange() }
            return
        }
        guard !editorCheckInFlight else { return }
        editorCheckInFlight = true
        let generation = editorGeneration
        axQueue.async { [weak self] in
            let editor = Self.queryFocusedEditor(pid: pid)
            Task { @MainActor in
                guard let self else { return }
                self.editorCheckInFlight = false
                guard self.editorGeneration == generation else { return }
                // Re-verify secure input / input source did not change while AX IPC ran.
                let confirmed = Self.activeWeTypeTargetPID() == pid ? editor : nil
                if self.applyEditor(confirmed) { onChange() }
            }
        }
    }

    func forgetEditor() {
        editorGeneration += 1
        target = nil
    }

    func press() -> Bool {
        let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate, .maskShift, .maskSecondaryFn]
        guard releaseEvent == nil, let target, let editor = Self.focusedEditor(), CFEqual(editor, target),
              CGEventSource.flagsState(.hidSystemState).intersection(modifiers).isEmpty,
              let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key.keyCode, keyDown: false)
        else { return false }
        down.type = .flagsChanged
        up.type = .flagsChanged
        down.flags = key.eventFlags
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
