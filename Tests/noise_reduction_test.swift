import AVFoundation
import Foundation

@main
struct NoiseReductionTest {
    static func main() {
        let suite = "noise-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        precondition(NoiseReductionMode(defaults: defaults) == .always)
        for legacy in [false, true] {
            defaults.set(legacy, forKey: "removeNoise")
            precondition(NoiseReductionMode(defaults: defaults) == (legacy ? .always : .off))
        }
        defaults.set(false, forKey: "removeNoise")
        defaults.set("unknown", forKey: "noiseReductionMode")
        precondition(NoiseReductionMode(defaults: defaults) == .off)
        for mode in [NoiseReductionMode.automatic, .always, .off] {
            mode.save(to: defaults)
            precondition(NoiseReductionMode(defaults: defaults) == mode)
            precondition(defaults.bool(forKey: "removeNoise") == (mode != .off))
            for mic in [AVCaptureDevice.MicrophoneMode.standard, .voiceIsolation, .wideSpectrum, .standard] {
                let route = mode.route(for: mic)
                precondition(route.softwareOn == (mode == .always || (mode == .automatic && mic != .voiceIsolation)))
                precondition(route.stacked == (mode == .always && mic == .voiceIsolation))
            }
        }
        print("Noise reduction: legacy preferences, automatic routing, overrides and double filtering passed")
    }
}
