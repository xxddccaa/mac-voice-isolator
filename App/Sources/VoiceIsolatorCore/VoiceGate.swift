import Dispatch
import Foundation

public enum VoiceGateMode: String, CaseIterable {
    case smooth, strict

    public init(defaults: UserDefaults) {
        self = defaults.string(forKey: "voiceGateMode").flatMap(Self.init(rawValue:)) ?? .smooth
    }

    public func save(to defaults: UserDefaults) {
        defaults.set(rawValue, forKey: "voiceGateMode")
    }

    public var title: String {
        switch self {
        case .smooth: return "整句平滑"
        case .strict: return "逐段严格"
        }
    }
}

public struct VoiceStandby {
    public enum Step: Equatable { case process, suspend, sleep, wake([Float]) }
    private var quietSamples = 0
    private var previous: [Float] = []

    public init() {}

    public mutating func step(_ samples: [Float]) -> Step {
        for start in stride(from: 0, to: samples.count, by: 480) {
            let end = min(samples.count, start + 480)
            var energy: Float = 0
            for i in start..<end {
                let s = samples[i]
                energy += s * s
            }
            if energy >= 0.00000025 * Float(end - start) {
                quietSamples = 0
                guard !previous.isEmpty else { return .process }
                defer { previous = [] }
                return .wake(previous)
            }
        }
        quietSamples += samples.count
        guard quietSamples >= 48_000 * 16 / 10 else { return .process }
        let entering = previous.isEmpty
        previous = samples
        return entering ? .suspend : .sleep
    }
}

public struct VerifiedSpeech {
    private var recentFrames: UInt8 = 0
    private var energy: Float = 0
    private var count = 0

    public init() {}

    public mutating func detected(_ samples: [Float]) -> Bool {
        var matched = false
        for sample in samples {
            energy += sample * sample
            count += 1
            guard count == 160 else { continue }
            recentFrames <<= 1
            if energy.isFinite && energy >= 160 * 0.000016 {
                recentFrames |= 1
                if recentFrames.nonzeroBitCount >= 4 { matched = true }
            }
            count = 0
            energy = 0
        }
        return matched
    }
}

public struct VoiceGate {
    public static let hop = 2560
    public static let delay = 3 * hop
    private static let window = 7 * hop
    private static let confirmationOffset = hop / 2
    private static let history = window + confirmationOffset - delay
    private static let frame = 160
    private static let strictPause = 32 * frame       // 320 ms
    private static let smoothPause = 80 * frame       // 800 ms
    private static let fadeSamples = 192              // 12 ms at 16 kHz
    private static let lowScoreHopsToClose = 3        // 480 ms clearly different speaker
    private static let closeMargin: Float = 0.15
    private static let clearOpenMargin: Float = 0.08  // single-window open when strongly matched

    public let mode: VoiceGateMode
    private var input = SampleQueue(repeating: 0, count: history, compactThreshold: 16384)
    private var output = SampleQueue(repeating: 0, count: delay, compactThreshold: 16384)
    private var quietSamples = 0
    private var lowStreak = 0
    private var wasOutputOpen = false
    public private(set) var score: Float?
    public private(set) var isOpen = false
    public private(set) var heldByLatch = false

    public init(mode: VoiceGateMode = .smooth) {
        self.mode = mode
    }

    private mutating func observePause() {
        let pauseLimit = mode == .smooth ? Self.smoothPause : Self.strictPause
        for start in stride(from: Self.history, to: Self.history + Self.hop, by: Self.frame) {
            let end = start + Self.frame
            let energy = input.energy(in: start..<end)
            quietSamples = energy < 0.000004 * Float(Self.frame) ? quietSamples + Self.frame : 0
            if quietSamples == pauseLimit {
                input.zeroPrefix(end)
                score = nil
                isOpen = false
                lowStreak = 0
                heldByLatch = false
            }
        }
    }

    public mutating func process(_ samples: [Float], threshold: Float,
                                 evaluate: ([Float]) -> Float?) -> [Float] {
        func checkedScore(_ segment: ArraySlice<Float>) -> Float? {
            guard let value = evaluate(Array(segment)), value.isFinite else { return nil }
            return value
        }

        let pauseLimit = mode == .smooth ? Self.smoothPause : Self.strictPause
        let closeThreshold = max(0.05, threshold - Self.closeMargin)
        input.append(contentsOf: samples)
        while input.count >= Self.window + Self.confirmationOffset {
            observePause()
            score = quietSamples >= pauseLimit ? nil : checkedScore(input.prefix(Self.window))
            let matched = score.map { $0 >= threshold } ?? false
            if !isOpen {
                heldByLatch = false
                lowStreak = 0
                if matched {
                    if mode == .smooth, let value = score, value >= threshold + Self.clearOpenMargin {
                        isOpen = true
                    } else {
                        let offset = Self.confirmationOffset
                        score = checkedScore(input.slice(offset..<(offset + Self.window)))
                        isOpen = score.map { $0 >= threshold } ?? false
                    }
                }
            } else if mode == .strict {
                isOpen = matched
                heldByLatch = false
            } else {
                // Smooth utterance latch: keep verified speech flowing across breaths,
                // short comma pauses and brief dips. Only close on sustained silence
                // (handled by observePause) or clearly mismatched speech.
                if let value = score {
                    if value < closeThreshold {
                        lowStreak += 1
                        if lowStreak >= Self.lowScoreHopsToClose {
                            isOpen = false
                            lowStreak = 0
                            heldByLatch = false
                        } else {
                            heldByLatch = true
                        }
                    } else {
                        lowStreak = 0
                        heldByLatch = !matched
                    }
                } else {
                    heldByLatch = true
                }
            }

            var block = Array(input.slice(Self.history..<(Self.history + Self.hop)))
            output.append(contentsOf: Self.applyTransition(
                &block, open: isOpen, wasOpen: &wasOutputOpen, mode: mode, fadeSamples: Self.fadeSamples))
            input.discard(Self.hop)
        }
        return output.popFirst(samples.count)
    }

    /// Raised-cosine (Hann) fade avoids clicks and slope discontinuities when
    /// smooth gating opens or closes.
    public static func applyTransition(_ block: inout [Float], open: Bool, wasOpen: inout Bool,
                                       mode: VoiceGateMode, fadeSamples: Int) -> [Float] {
        defer { wasOpen = open }
        if mode == .strict {
            return open ? block : [Float](repeating: 0, count: block.count)
        }
        let fade = min(fadeSamples, block.count)
        if open {
            if !wasOpen {
                for i in 0..<fade {
                    let t = Float(i) / Float(fade)
                    block[i] *= 0.5 * (1 - cosf(.pi * t))
                }
            }
            return block
        } else if wasOpen {
            var out = [Float](repeating: 0, count: block.count)
            for i in 0..<fade {
                let t = Float(i) / Float(fade)
                out[i] = block[i] * 0.5 * (1 + cosf(.pi * t))
            }
            return out
        } else {
            return [Float](repeating: 0, count: block.count)
        }
    }
}

/// Gates untouched 48 kHz audio using CAM++ decisions computed on a parallel
/// 16 kHz analysis copy, avoiding the 48 kHz → 16 kHz → 48 kHz bandwidth loss
/// when voice extraction (VoxLock) is turned off.
public struct FullBandVoiceGate {
    public static let hop48 = VoiceGate.hop * 3
    public static let delay48 = VoiceGate.delay * 3
    private static let fade48 = 576 // 12 ms at 48 kHz

    private var gate: VoiceGate
    private var pending16 = SampleQueue(compactThreshold: 16384)
    private var pending48 = SampleQueue(compactThreshold: 48000)
    private var staging48 = SampleQueue(compactThreshold: 48000)
    private var output48 = SampleQueue(repeating: 0, count: delay48, compactThreshold: 48000)
    private var wasOpen = false
    public private(set) var score: Float?
    public private(set) var isOpen = false
    public private(set) var heldByLatch = false

    public var mode: VoiceGateMode { gate.mode }

    public init(mode: VoiceGateMode = .smooth) {
        gate = VoiceGate(mode: mode)
    }

    public mutating func process(audio48k: [Float], analysis16k: [Float], threshold: Float,
                                 evaluate: ([Float]) -> Float?) -> (audio48k: [Float], analysis16k: [Float]) {
        pending48.append(contentsOf: audio48k)
        pending16.append(contentsOf: analysis16k)
        var gated16: [Float] = []
        while pending16.count >= VoiceGate.hop && pending48.count >= Self.hop48 {
            let hop16 = pending16.popFirst(VoiceGate.hop)
            let hop48 = pending48.popFirst(Self.hop48)

            gated16.append(contentsOf: gate.process(hop16, threshold: threshold, evaluate: evaluate))
            score = gate.score
            isOpen = gate.isOpen
            heldByLatch = gate.heldByLatch
            staging48.append(contentsOf: hop48)
            // VoiceGate evaluates real hop 0 when the 3rd hop arrives.
            if staging48.count >= 3 * Self.hop48 {
                var block = staging48.popFirst(Self.hop48)
                output48.append(contentsOf: VoiceGate.applyTransition(
                    &block, open: isOpen, wasOpen: &wasOpen, mode: mode, fadeSamples: Self.fade48))
            }
        }
        let emitCount = min(audio48k.count, output48.count)
        var ready = output48.popFirst(emitCount)
        if ready.count < audio48k.count {
            ready.append(contentsOf: repeatElement(0, count: audio48k.count - ready.count))
        }
        return (ready, gated16)
    }
}

public final class VoiceVerificationStage {
    public struct Result {
        public let samples: [Float]
        public let samples48k: [Float]?
        public let score: Float?
        public let isOpen: Bool
    }

    private let queue = DispatchQueue(label: "VoiceIsolator.Verification", qos: .userInteractive)
    private let finished = DispatchSemaphore(value: 0)
    private let wake: DispatchSemaphore
    private var gate = VoiceGate()
    private var fullBandGate = FullBandVoiceGate()
    private var pending = false
    private var result: Result?

    public init(wake: DispatchSemaphore) {
        self.wake = wake
    }

    public func submit(_ samples: [Float], audio48k: [Float]? = nil, threshold: Float, mode: VoiceGateMode = .smooth,
                       evaluate: @escaping ([Float]) -> Float?) {
        precondition(!pending)
        pending = true
        queue.async { [self] in
            if let audio48k {
                if fullBandGate.mode != mode { fullBandGate = FullBandVoiceGate(mode: mode) }
                let verified = fullBandGate.process(
                    audio48k: audio48k, analysis16k: samples, threshold: threshold, evaluate: evaluate)
                result = Result(
                    samples: verified.analysis16k, samples48k: verified.audio48k,
                    score: fullBandGate.score, isOpen: fullBandGate.isOpen)
            } else {
                if gate.mode != mode { gate = VoiceGate(mode: mode) }
                let verified = gate.process(samples, threshold: threshold, evaluate: evaluate)
                result = Result(samples: verified, samples48k: nil, score: gate.score, isOpen: gate.isOpen)
            }
            finished.signal()
            wake.signal()
        }
    }

    public func take(wait: Bool) -> Result? {
        guard pending, finished.wait(timeout: wait ? .distantFuture : .now()) == .success else { return nil }
        pending = false
        defer { result = nil }
        return result
    }

    public func reset(mode: VoiceGateMode = .smooth) {
        _ = take(wait: true)
        gate = VoiceGate(mode: mode)
        fullBandGate = FullBandVoiceGate(mode: mode)
    }
}
