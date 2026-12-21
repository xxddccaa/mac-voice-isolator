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
        let valid = key + field("voicePTTShortcut_tapCount", [1]) + field("voicePTTHotKey", [1]) + virtual
        precondition(WeTypeSettings.problem(in: file(valid) + Data(usb)) == nil)
        precondition(WeTypeSettings.problem(in: file(valid + usb)) == .microphone)
        precondition(WeTypeSettings.problem(in: file(valid + text("voicePTTShortcut_keyCodes", "[63]"))) == .shortcut)
        precondition(WeTypeSettings.problem(in: file(valid + field("voicePTTHotKey", [0]))) == .shortcut)
        precondition(WeTypeSettings.problem(in: file(valid + field("voicePTTShortcut_tapCount", [2]))) == .shortcut)
        precondition(WeTypeSettings.problem(in: Data(file(valid).dropLast())) == .unavailable)
        precondition(WeTypeSettings.problem(in: Data()) == .unavailable)
        precondition(WeTypeSettings.problem(in: file([])) != nil)
        print("WeType settings: latest mic, key, disabled hotkey, padding and malformed data passed")
    }
}
