import Foundation

struct DictationTiming {
    struct Result {
        let durationMs: Int
        let firstOutputMs: Int?
        let inputTailMs: Int?
        let outputTailMs: Int?
        let glitches: Int
        let noiseLabel: String
        let chainLabel: String

        var summary: String {
            let first = firstOutputMs.map { "首个输出 \($0) ms" } ?? "未检测到输出"
            let gap = inputTailMs.map { "输入尾静音 \($0) ms" } ?? "未检测到输入"
            let end = outputTailMs.map { "输出尾静音 \($0) ms" } ?? ""
            return [first, gap, end, "异常 \(glitches) 次"].filter { !$0.isEmpty }.joined(separator: " · ")
        }
    }

    let start: TimeInterval
    private let noise: NoiseRoute?
    private let chain: String
    private var noiseChanged = false
    private var firstOutput: TimeInterval?
    private var lastInput: TimeInterval?
    private var lastOutput: TimeInterval?

    init(start: TimeInterval, noise: NoiseRoute? = nil, chain: String = "") {
        self.start = start
        self.noise = noise
        self.chain = chain
    }

    mutating func observeNoise(_ route: NoiseRoute) {
        if route != noise { noiseChanged = true }
    }

    mutating func observe(at time: TimeInterval, input: Float, output: Float) {
        if input >= 0.02 { lastInput = time }
        if output >= 0.005 {
            if firstOutput == nil { firstOutput = time }
            lastOutput = time
        }
    }

    func finish(at end: TimeInterval, glitches: Int) -> Result {
        func ms(_ duration: TimeInterval) -> Int { max(0, Int((duration * 1000).rounded())) }
        let changed = "收音中降噪组合有变化，请重测"
        return Result(durationMs: ms(end - start), firstOutputMs: firstOutput.map { ms($0 - start) },
                      inputTailMs: lastInput.map { ms(end - $0) }, outputTailMs: lastOutput.map { ms(end - $0) },
                      glitches: glitches, noiseLabel: noiseChanged ? changed : noise?.label ?? "",
                      chainLabel: noiseChanged ? changed : chain)
    }
}
