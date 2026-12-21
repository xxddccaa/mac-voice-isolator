import Foundation

@main
struct VoiceGateTests {
    static func main() {
        let step = VoiceGate.hop
        let delay = VoiceGate.delay
        let samplesPerMs = 16
        let releaseBudget = 480 * samplesPerMs
        guard delay <= releaseBudget else {
            print("Voice gate: last syllable delayed by \(delay / samplesPerMs) ms, budget is 480 ms")
            exit(1)
        }
        let signal = (1...20).flatMap { Array(repeating: Float($0) / 100, count: step) }
        var gate = VoiceGate()
        var complete: [Float] = []
        var evaluations = 0
        let padded = signal + Array(repeating: Float.zero, count: delay)
        for offset in stride(from: 0, to: padded.count, by: 1137) {
            let chunk = Array(padded[offset..<min(offset + 1137, padded.count)])
            let output = gate.process(chunk, threshold: 0.35) { window in
                precondition(window.count == 1120 * samplesPerMs)
                evaluations += 1
                return 0.6
            }
            precondition(output.count == chunk.count)
            complete += output
        }
        precondition(complete.prefix(delay).allSatisfy { $0 == 0 })
        precondition(complete.dropFirst(delay).elementsEqual(signal))
        guard evaluations <= padded.count / (160 * samplesPerMs) + 1 else {
            print("Too many speaker checks during continuous speech: \(evaluations)")
            exit(1)
        }

        gate = VoiceGate()
        let spoken = Array(signal.dropLast(317))
        let stop = spoken + Array(repeating: Float.zero, count: releaseBudget)
        var decisions = 0
        var delivered: [Float] = []
        var position = 0
        while position < stop.count {
            let end = min(position + (position == 0 ? 768 : 1280), stop.count)
            let chunk = gate.process(Array(stop[position..<end]), threshold: 0.35) { _ in
                decisions += 1
                return 0.35
            }
            if decisions < 2 { precondition(chunk.allSatisfy { $0 == 0 }) }
            delivered += chunk
            position = end
        }
        precondition(delivered.dropFirst(delay).prefix(spoken.count).elementsEqual(spoken))

        gate = VoiceGate()
        let scores: [Float?] = [nil, 0.1, 0.7, 0.1, .nan, 0.5, 0.6, nil, 0.9, 0.1, .infinity, 0.9, 0.349]
        var result: [Float] = []
        for offset in stride(from: 0, to: padded.count, by: step) {
            var calls = 0
            let index = (offset + step - delay) / step
            result += gate.process(Array(padded[offset..<offset + step]), threshold: 0.35) { _ in
                calls += 1
                if calls == 2 { return index == 5 ? 0.5 : nil }
                return scores.indices.contains(index) ? scores[index] : nil
            }
        }
        for index in 0..<20 {
            let start = delay + index * step
            let output = result[start..<start + step]
            if (5...6).contains(index) {
                precondition(output.elementsEqual(signal[index * step..<(index + 1) * step]))
            } else {
                precondition(output.allSatisfy { $0 == 0 })
            }
        }
        gate = VoiceGate()
        let silent = gate.process(padded, threshold: 0.35) { _ in nil }
        precondition(silent.allSatisfy { $0 == 0 })
        checkPauses()
        checkParallelVerification()
        print("Voice gate: \(delay / samplesPerMs) ms, first and last syllables, isolated matches and rejection passed")
    }

    static func checkPauses() {
        let first = Array(repeating: Float(0.2), count: 10 * VoiceGate.hop + 480)
        let second = Array(repeating: Float(-0.1), count: 7 * VoiceGate.hop)
        let flush = Array(repeating: Float.zero, count: VoiceGate.delay)
        for (gapMs, acceptSecond) in [(100, true), (380, false), (380, true), (1200, false)] {
            let pause = Array(repeating: Float(0.0001), count: gapMs * 16)
            let input = first + pause + second + flush
            var gate = VoiceGate()
            var output = [Float]()
            var checks = 0
            var checksBeforeRelease: Int?
            for start in stride(from: 0, to: input.count, by: 1137) {
                let chunk = Array(input[start..<min(input.count, start + 1137)])
                let result = gate.process(chunk, threshold: 0.35) { window in
                    if window.contains(0.2) { return 0.7 }
                    guard window.contains(-0.1) else { return nil }
                    checks += 1
                    if acceptSecond || checks == 1 { return 0.7 }
                    return 0.1
                }
                if result.contains(-0.1), checksBeforeRelease == nil { checksBeforeRelease = checks }
                output += result
            }
            let delivered = output.dropFirst(VoiceGate.delay)
            precondition(delivered.prefix(first.count).elementsEqual(first), "lost speech just before pause")
            let resumed = delivered.suffix(second.count)
            if acceptSecond {
                precondition(resumed.elementsEqual(second), "lost speech after pause")
                precondition(checksBeforeRelease == (gapMs < 320 ? 0 : 2), "wrong recheck after \(gapMs) ms pause")
            } else {
                guard resumed.allSatisfy({ $0 == 0 }) else {
                    print("Voice gate: stale match released a different speaker after \(gapMs) ms pause")
                    exit(1)
                }
            }
        }
    }

    static func checkParallelVerification() {
        let wake = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let stage = VoiceVerificationStage(wake: wake)
        let voice = Array(repeating: Float(0.2), count: VoiceGate.delay)
        var evaluations = 0
        stage.submit(voice, threshold: 0.35) { _ in
            evaluations += 1
            if evaluations == 1 {
                started.signal()
                precondition(resume.wait(timeout: .now() + 2) == .success)
            }
            return 0.5
        }
        precondition(started.wait(timeout: .now() + 2) == .success)
        precondition(stage.take(wait: false) == nil)
        resume.signal()
        precondition(wake.wait(timeout: .now() + 2) == .success)
        let first = stage.take(wait: false)!
        precondition(first.samples.allSatisfy { $0 == 0 } && first.isOpen && first.score == 0.5)
        let next = Array(voice.prefix(VoiceGate.hop))
        stage.submit(next, threshold: 0.35) { _ in 0.5 }
        precondition(stage.take(wait: true)?.samples == next)
        stage.submit(next, threshold: 0.35) { _ in 0.5 }
        stage.reset()
        precondition(stage.take(wait: false) == nil)
        stage.submit(voice + next, threshold: 0.35) { _ in nil }
        let rejected = stage.take(wait: true)!
        precondition(!rejected.isOpen && rejected.score == nil && rejected.samples.allSatisfy { $0 == 0 })
        print("Parallel verification: independent extraction, wakeup, ordered delivery, reset and rejection passed")
    }
}
