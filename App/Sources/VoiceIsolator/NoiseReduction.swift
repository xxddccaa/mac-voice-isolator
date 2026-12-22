import AVFoundation
import Foundation

enum NoiseReductionMode: String {
    case automatic, always, off

    init(defaults: UserDefaults) {
        let legacy = defaults.object(forKey: "removeNoise") as? Bool ?? true
        self = defaults.string(forKey: "noiseReductionMode").flatMap(Self.init(rawValue:)) ?? (legacy ? .always : .off)
    }

    func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: "noiseReductionMode")
        defaults.set(self != .off, forKey: "removeNoise")
    }

    func route(for microphone: AVCaptureDevice.MicrophoneMode) -> NoiseRoute {
        let softwareOn = self == .always || (self == .automatic && microphone != .voiceIsolation)
        return NoiseRoute(microphone: microphone, softwareOn: softwareOn)
    }
}

struct NoiseRoute: Equatable {
    let microphone: AVCaptureDevice.MicrophoneMode
    let softwareOn: Bool

    var stacked: Bool { microphone == .voiceIsolation && softwareOn }

    var label: String {
        let system: String
        switch microphone {
        case .standard: system = "标准"
        case .wideSpectrum: system = "宽谱"
        case .voiceIsolation: system = "语音突显"
        @unknown default: system = "未知模式"
        }
        return "系统：\(system) · 软件降噪：\(softwareOn ? "开" : "关")"
    }
}

final class MicrophoneModeObserver: NSObject {
    private let key = #keyPath(AVCaptureDevice.activeMicrophoneMode)
    private let onChange: () -> Void

    init(onChange: @escaping () -> Void) {
        self.onChange = onChange
        super.init()
        AVCaptureDevice.addObserver(self, forKeyPath: key, options: [], context: nil)
    }

    deinit { AVCaptureDevice.removeObserver(self, forKeyPath: key) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == key { onChange() }
    }
}
