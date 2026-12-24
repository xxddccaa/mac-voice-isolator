import AVFoundation
import Foundation

public enum NoiseReductionMode: String {
    case automatic, always, off

    public init(defaults: UserDefaults) {
        let legacy = defaults.object(forKey: "removeNoise") as? Bool ?? true
        self = defaults.string(forKey: "noiseReductionMode").flatMap(Self.init(rawValue:)) ?? (legacy ? .always : .off)
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: "noiseReductionMode")
        defaults.set(self != .off, forKey: "removeNoise")
    }

    public func route(for microphone: AVCaptureDevice.MicrophoneMode) -> NoiseRoute {
        let softwareOn = self == .always || (self == .automatic && microphone != .voiceIsolation)
        return NoiseRoute(microphone: microphone, softwareOn: softwareOn)
    }
}

public struct NoiseRoute: Equatable {
    public let microphone: AVCaptureDevice.MicrophoneMode
    public let softwareOn: Bool

    public init(microphone: AVCaptureDevice.MicrophoneMode, softwareOn: Bool) {
        self.microphone = microphone
        self.softwareOn = softwareOn
    }

    public var stacked: Bool { microphone == .voiceIsolation && softwareOn }

    public static func systemModeName(for microphone: AVCaptureDevice.MicrophoneMode) -> String {
        switch microphone {
        case .standard: return "标准"
        case .wideSpectrum: return "宽谱"
        case .voiceIsolation: return "语音突显"
        @unknown default: return "未知模式"
        }
    }

    public var label: String {
        "系统：\(Self.systemModeName(for: microphone)) · 软件降噪：\(softwareOn ? "开" : "关")"
    }
}

public final class MicrophoneModeObserver: NSObject {
    private let key = #keyPath(AVCaptureDevice.activeMicrophoneMode)
    private let onChange: () -> Void

    public init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        super.init()
        AVCaptureDevice.addObserver(self, forKeyPath: key, options: [], context: nil)
    }

    deinit { AVCaptureDevice.removeObserver(self, forKeyPath: key) }

    public override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                                      change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == key { onChange() }
    }
}
