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
        print("Dictation timing: first output, end gaps, silence and session reset passed")
    }
}
