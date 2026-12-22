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
        var gate = VoiceGate(mode: .strict)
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

        gate = VoiceGate(mode: .strict)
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

        gate = VoiceGate(mode: .strict)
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
        gate = VoiceGate(mode: .strict)
        let silent = gate.process(padded, threshold: 0.35) { _ in nil }
        precondition(silent.allSatisfy { $0 == 0 })
        checkPauses()
        checkSmoothMode()
        checkFullBandGate()
        checkParallelVerification()
        print("Voice gate: \(delay / samplesPerMs) ms, strict + smooth latch, 48 kHz full-band, Hann fade, pauses, isolated matches and rejection passed")
    }

    static func checkFullBandGate() {
        let hop16 = VoiceGate.hop
        let hop48 = FullBandVoiceGate.hop48
        let totalHops = 12
        // High-frequency 12 kHz tone at 48 kHz (above 16 kHz Nyquist = 8 kHz):
        // proves the verification-only path keeps full 48 kHz bandwidth untouched.
        let audio48 = (0..<(totalHops * hop48)).map { i in
            sinf(2 * .pi * 12000 * Float(i) / 48000) * 0.5
        }
        let analysis16 = [Float](repeating: 0.2, count: totalHops * hop16)
        // Simulate AVAudioConverter filter priming (~12 samples delayed).
        let primed16 = [Float](repeating: 0, count: 12) + analysis16
        let pad48 = audio48 + [Float](repeating: 0, count: FullBandVoiceGate.delay48)
        let pad16 = primed16 + [Float](repeating: 0, count: VoiceGate.delay)

        var gate = FullBandVoiceGate(mode: .smooth)
        var out48: [Float] = []
        let chunk48 = 1920 // 40 ms
        let chunk16 = 640  // 40 ms
        var off48 = 0
        var off16 = 0
        while off48 < pad48.count {
            let end48 = min(pad48.count, off48 + chunk48)
            let end16 = min(pad16.count, off16 + chunk16)
            let result = gate.process(
                audio48k: Array(pad48[off48..<end48]),
                analysis16k: Array(pad16[off16..<end16]),
                threshold: 0.35
            ) { _ in 0.55 } // >= threshold + 0.08 -> single-window clear open
            out48.append(contentsOf: result.audio48k)
            off48 = end48
            off16 = end16
        }
        let aligned = Array(out48.dropFirst(FullBandVoiceGate.delay48))
        precondition(aligned[0] == 0) // Hann fade-in start
        // After the 12 ms (576 sample) Hann ramp, the 12 kHz 48 kHz waveform is bit-exact.
        let checkRange = 1000..<(4 * hop48)
        for i in checkRange {
            precondition(aligned[i] == audio48[i], "48 kHz sample mismatch at \(i)")
        }
    }

    static func checkSmoothMode() {
        let step = VoiceGate.hop
        let delay = VoiceGate.delay
        let signal = (0..<16).flatMap { _ in [Float](repeating: 0.2, count: step) }
        let padded = signal + [Float](repeating: 0, count: delay)

        // Open on two passing windows, stay open across a single borderline dip (0.28),
        // nil hop, and 1-2 clearly-low hops (0.10), then close on the 3rd consecutive
        // clearly-low hop with a smooth fade-in / fade-out ramp (no step jumps).
        // Strong match (>= threshold + 0.08 = 0.43) opens immediately on 1 window.
        let scores: [Float?] = [
            0.5,      // clear open (hop 0)
            0.28,     // borderline dip -> stay open (held)
            nil,      // unvoiced/breath -> stay open (held)
            0.10,     // low streak 1 -> stay open (held)
            0.25,     // borderline resets low streak -> stay open
            0.10,     // low streak 1 -> stay open
            0.10,     // low streak 2 -> stay open
            0.10,     // low streak 3 -> close with fade out
            0.10,     // stays closed
        ]
        var gate = VoiceGate(mode: .smooth)
        var out: [Float] = []
        var call = 0
        for offset in stride(from: 0, to: padded.count, by: step) {
            out += gate.process(Array(padded[offset..<offset + step]), threshold: 0.35) { _ in
                defer { call += 1 }
                return call < scores.count ? scores[call] : 0.10
            }
        }
        let aligned = Array(out.dropFirst(delay))
        // Fade-in starts at 0 and ramps up smoothly over 192 samples.
        precondition(aligned[0] == 0)
        precondition(aligned[96] > 0.08 && aligned[96] < 0.12)
        precondition(aligned[192] == 0.2)
        // Hops 1..6 (borderline, nil, low streak 1, reset, low 1, low 2) all stay open unmodified.
        for hopIdx in 1...6 {
            let start = hopIdx * step
            precondition(aligned[start + 500] == 0.2, "smooth gate prematurely muted hop \(hopIdx)")
        }
        // Hop 7 closes with a smooth fade-out from 0.2 down to 0.
        let closeStart = 7 * step
        precondition(aligned[closeStart] == 0.2)
        precondition(aligned[closeStart + 96] > 0.08 && aligned[closeStart + 96] < 0.12)
        precondition(aligned[closeStart + 192] == 0)
        precondition(aligned[closeStart + 500] == 0)

        // A 500 ms natural comma pause stays open; a 900 ms pause closes and requires recheck.
        let first = [Float](repeating: 0.2, count: 8 * step)
        let second = [Float](repeating: -0.1, count: 6 * step)
        for (gapMs, expectOpenWithoutRecheck) in [(500, true), (900, false)] {
            let pause = [Float](repeating: 0.0001, count: gapMs * 16)
            let stream = first + pause + second + [Float](repeating: 0, count: delay)
            var g = VoiceGate(mode: .smooth)
            var checks = 0
            var result: [Float] = []
            for offset in stride(from: 0, to: stream.count, by: step) {
                let end = min(stream.count, offset + step)
                result += g.process(Array(stream[offset..<end]), threshold: 0.35) { window in
                    if window.contains(0.2) { return 0.7 }
                    checks += 1
                    return 0.1
                }
            }
            let delivered = Array(result.dropFirst(delay))
            let tail = delivered.suffix(second.count)
            if expectOpenWithoutRecheck {
                precondition(tail.contains(-0.1), "smooth gate broke on 500 ms comma pause")
            } else {
                precondition(tail.allSatisfy { $0 == 0 }, "smooth gate failed to recheck after 900 ms pause")
            }
        }
    }

    static func checkPauses() {
        let first = Array(repeating: Float(0.2), count: 10 * VoiceGate.hop + 480)
        let second = Array(repeating: Float(-0.1), count: 7 * VoiceGate.hop)
        let flush = Array(repeating: Float.zero, count: VoiceGate.delay)
        for (gapMs, acceptSecond) in [(100, true), (380, false), (380, true), (1200, false)] {
            let pause = Array(repeating: Float(0.0001), count: gapMs * 16)
            let input = first + pause + second + flush
            var gate = VoiceGate(mode: .strict)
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
        stage.submit(voice, threshold: 0.35, mode: .strict) { _ in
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
        stage.submit(next, threshold: 0.35, mode: .strict) { _ in 0.5 }
        precondition(stage.take(wait: true)?.samples == next)
        stage.submit(next, threshold: 0.35, mode: .strict) { _ in 0.5 }
        stage.reset(mode: .strict)
        precondition(stage.take(wait: false) == nil)
        stage.submit(voice + next, threshold: 0.35, mode: .strict) { _ in nil }
        let rejected = stage.take(wait: true)!
        precondition(!rejected.isOpen && rejected.score == nil && rejected.samples.allSatisfy { $0 == 0 })
        print("Parallel verification: independent extraction, wakeup, ordered delivery, reset and rejection passed")
    }
}
