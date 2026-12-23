import Foundation

@main
struct WeTypeTests {
    static func field(_ name: String, _ value: [UInt8]) -> [UInt8] {
        [UInt8(name.utf8.count)] + name.utf8 + [UInt8(value.count)] + value
    }

    static func text(_ name: String, _ value: String) -> [UInt8] {
        field(name, [UInt8(value.utf8.count)] + value.utf8)
    }

    static func file(_ fields: [UInt8]) -> Data {
        var size = UInt32(fields.count).littleEndian
        return withUnsafeBytes(of: &size) { Data($0) } + Data(fields)
    }

    static func main() {
        let virtual = text("voice.input.preferredDeviceUID.v2", virtualDeviceUID)
        let usb = text("voice.input.preferredDeviceUID.v2", "USB")
        let key = text("voicePTTShortcut_keyCodes", "[55]")
        let rightAlt = text("voicePTTShortcut_keyCodes", "[61]")
        let valid = key + field("voicePTTShortcut_tapCount", [1]) + field("voicePTTHotKey", [1]) + virtual
        let validRightAlt = rightAlt + field("voicePTTShortcut_tapCount", [1]) + field("voicePTTHotKey", [1]) + virtual
        precondition(WeTypeSettings.problem(in: file(valid) + Data(usb)) == nil)
        precondition(WeTypeSettings.problem(in: file(valid + usb)) == .microphone)
        precondition(WeTypeSettings.problem(in: file(valid + text("voicePTTShortcut_keyCodes", "[63]"))) == .shortcut(expected: .leftCommand, detected: nil))
        precondition(WeTypeSettings.problem(in: file(validRightAlt)) == .shortcut(expected: .leftCommand, detected: .rightOption))
        precondition(WeTypeSettings.problem(in: file(validRightAlt), expected: .rightOption) == nil)
        precondition(WeTypeSettings.problem(in: file(valid), expected: .rightOption) == .shortcut(expected: .rightOption, detected: .leftCommand))
        precondition(WeTypeSettings.problem(in: file(valid + text("voicePTTShortcut_keyCodes", "[61,49]")), expected: .rightOption) == .shortcut(expected: .rightOption, detected: nil))
        precondition(WeTypeSettings.problem(in: file(valid + field("voicePTTHotKey", [0]))) == .shortcut(expected: .leftCommand, detected: nil))
        precondition(WeTypeSettings.problem(in: file(valid + field("voicePTTShortcut_tapCount", [2]))) == .shortcut(expected: .leftCommand, detected: nil))
        precondition(WeTypeSettings.problem(in: Data(file(valid).dropLast())) == .unavailable)
        precondition(WeTypeSettings.problem(in: Data()) == .unavailable)
        precondition(WeTypeSettings.problem(in: file([])) != nil)

        // Verify distinct modifier keys map to distinct key codes and include their side masks.
        precondition(WeTypeShortcutKey.leftCommand.keyCode == 55)
        precondition(WeTypeShortcutKey.rightCommand.keyCode == 54)
        precondition(WeTypeShortcutKey.leftOption.keyCode == 58)
        precondition(WeTypeShortcutKey.rightOption.keyCode == 61)
        precondition(WeTypeShortcutKey.leftOption.eventFlags.contains(.maskAlternate))
        precondition(WeTypeShortcutKey.rightOption.eventFlags.contains(.maskAlternate))
        precondition(WeTypeShortcutKey.rightOption.eventFlags.rawValue & 0x40 != 0)
        precondition(WeTypeShortcutKey.leftOption.eventFlags != WeTypeShortcutKey.rightOption.eventFlags)
        precondition(WeTypeShortcutKey(keyCodeList: "[61]") == .rightOption)
        precondition(WeTypeShortcutKey(keyCodeList: "[61, 49]") == nil)
        print("WeType settings: latest mic, configurable keys, disabled hotkey, padding and malformed data passed")
    }
}
