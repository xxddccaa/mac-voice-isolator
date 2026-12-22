import Foundation

@main
struct DictationTimingTest {
    static func main() {
        var trial = DictationTiming(start: 10)
        trial.observe(at: 10.1, input: 0, output: 0)
        trial.observe(at: 10.2, input: 0.1, output: 0)
        trial.observe(at: 11.4, input: 0.1, output: 0.2)
        trial.observe(at: 12.2, input: 0, output: 0.2)
        trial.observe(at: 12.3, input: 0, output: 0.0001)
        let result = trial.finish(at: 12.5, glitches: 2)
        precondition(result.durationMs == 2500 && result.firstOutputMs == 1400)
        precondition(result.inputTailMs == 1100 && result.outputTailMs == 300)
        precondition(result.glitches == 2)
        var short = DictationTiming(start: 30)
        short.observe(at: 30.5, input: 0.1, output: 0)
        let silent = short.finish(at: 30.5, glitches: 0)
        precondition(silent.firstOutputMs == nil && silent.outputTailMs == nil)
        precondition(silent.inputTailMs == 0 && silent.glitches == 0)
        let system = NoiseReductionMode.automatic.route(for: .voiceIsolation)
        var comparison = DictationTiming(start: 40, noise: system, chain: "系统突显 → CAM++ FP16 · 门槛 0.25")
        comparison.observeNoise(NoiseReductionMode.off.route(for: .voiceIsolation))
        precondition(comparison.finish(at: 41, glitches: 0).noiseLabel == system.label)
        precondition(comparison.finish(at: 41, glitches: 0).chainLabel == "系统突显 → CAM++ FP16 · 门槛 0.25")
        comparison.observeNoise(NoiseReductionMode.automatic.route(for: .standard))
        comparison.observeNoise(system)
        precondition(comparison.finish(at: 42, glitches: 0).noiseLabel.contains("重测"))
        precondition(comparison.finish(at: 42, glitches: 0).chainLabel.contains("重测"))
        print("Dictation timing: first output, end gaps, silence and session reset passed")
    }
}
