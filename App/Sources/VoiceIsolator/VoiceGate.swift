import Dispatch

struct VoiceStandby {
    enum Step: Equatable { case process, suspend, sleep, wake([Float]) }
    private var quietSamples = 0
    private var previous: [Float] = []

    mutating func step(_ samples: [Float]) -> Step {
        for start in stride(from: 0, to: samples.count, by: 480) {
            let frame = samples[start..<min(samples.count, start + 480)]
            let energy = frame.reduce(Float.zero) { $0 + $1 * $1 }
            if energy >= 0.00000025 * Float(frame.count) {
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

struct VerifiedSpeech {
    private var recentFrames: UInt8 = 0
    private var energy: Float = 0
    private var count = 0

    mutating func detected(_ samples: [Float]) -> Bool {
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

struct VoiceGate {
    static let hop = 2560
    static let delay = 3 * hop
    private static let window = 7 * hop
    private static let confirmationOffset = hop / 2
    private static let history = window + confirmationOffset - delay
    private static let frame = 160
    private static let pause = 32 * frame

    private var input = [Float](repeating: 0, count: history)
    private var output = [Float](repeating: 0, count: delay)
    private var quietSamples = 0
    private(set) var score: Float?
    private(set) var isOpen = false

    private mutating func observePause() {
        for start in stride(from: Self.history, to: Self.history + Self.hop, by: Self.frame) {
            let end = start + Self.frame
            let energy = input[start..<end].reduce(Float.zero) { $0 + $1 * $1 }
            quietSamples = energy < 0.000004 * Float(Self.frame) ? quietSamples + Self.frame : 0
            if quietSamples == Self.pause {
                input.replaceSubrange(..<end, with: repeatElement(Float.zero, count: end))
                score = nil
                isOpen = false
            }
        }
    }

    mutating func process(_ samples: [Float], threshold: Float,
                          evaluate: ([Float]) -> Float?) -> [Float] {
        func checkedScore(_ segment: ArraySlice<Float>) -> Float? {
            guard let value = evaluate(Array(segment)), value.isFinite else { return nil }
            return value
        }

        input.append(contentsOf: samples)
        while input.count >= Self.window + Self.confirmationOffset {
            observePause()
            score = quietSamples >= Self.pause ? nil : checkedScore(input.prefix(Self.window))
            let matched = score.map { $0 >= threshold } ?? false
            if matched && !isOpen {
                let offset = Self.confirmationOffset
                score = checkedScore(input[offset..<offset + Self.window])
                isOpen = score.map { $0 >= threshold } ?? false
            } else {
                isOpen = matched
            }
            if isOpen {
                output.append(contentsOf: input[Self.history..<Self.history + Self.hop])
            } else {
                output.append(contentsOf: repeatElement(0, count: Self.hop))
            }
            input.removeFirst(Self.hop)
        }
        let ready = Array(output.prefix(samples.count))
        output.removeFirst(samples.count)
        return ready
    }
}

final class VoiceVerificationStage {
    struct Result {
        let samples: [Float]
        let score: Float?
        let isOpen: Bool
    }

    private let queue = DispatchQueue(label: "VoiceIsolator.Verification", qos: .userInteractive)
    private let finished = DispatchSemaphore(value: 0)
    private let wake: DispatchSemaphore
    private var gate = VoiceGate()
    private var pending = false
    private var result: Result?

    init(wake: DispatchSemaphore) {
        self.wake = wake
    }

    func submit(_ samples: [Float], threshold: Float, evaluate: @escaping ([Float]) -> Float?) {
        precondition(!pending)
        pending = true
        queue.async { [self] in
            let verified = gate.process(samples, threshold: threshold, evaluate: evaluate)
            result = Result(samples: verified, score: gate.score, isOpen: gate.isOpen)
            finished.signal()
            wake.signal()
        }
    }

    func take(wait: Bool) -> Result? {
        guard pending, finished.wait(timeout: wait ? .distantFuture : .now()) == .success else { return nil }
        pending = false
        defer { result = nil }
        return result
    }

    func reset() {
        _ = take(wait: true)
        gate = VoiceGate()
    }
}
