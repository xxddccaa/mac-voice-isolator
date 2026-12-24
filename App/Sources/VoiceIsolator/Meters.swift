import Combine
import Foundation

@MainActor
final class AudioMeters: ObservableObject {
    @Published private(set) var input: Float = 0
    @Published private(set) var output: Float = 0

    func update(input rawInput: Float, output rawOutput: Float) {
        let nextInput = Self.decay(current: input, sample: rawInput)
        let nextOutput = Self.decay(current: output, sample: rawOutput)
        if nextInput != input { input = nextInput }
        if nextOutput != output { output = nextOutput }
    }

    func reset() {
        if input != 0 { input = 0 }
        if output != 0 { output = 0 }
    }

    private static func decay(current: Float, sample: Float) -> Float {
        let value = max(sample, current * 0.8)
        return value < 0.0001 ? 0 : value
    }
}

@MainActor
final class SpeakerMeter: ObservableObject {
    @Published private(set) var score: Float?
    @Published private(set) var accepted = false

    func update(score nextScore: Float?, accepted nextAccepted: Bool) {
        if score != nextScore { score = nextScore }
        if accepted != nextAccepted { accepted = nextAccepted }
    }

    func reset() {
        if score != nil { score = nil }
        if accepted { accepted = false }
    }
}

@MainActor
final class CpuMeter: ObservableObject {
    @Published private(set) var load: Double = 0

    func update(load nextLoad: Double) {
        if abs(load - nextLoad) >= 0.005 || (nextLoad == 0 && load != 0) {
            load = nextLoad
        }
    }

    func reset() {
        if load != 0 { load = 0 }
    }
}
