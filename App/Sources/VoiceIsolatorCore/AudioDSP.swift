import Foundation

public struct StageLevels: Equatable {
    public let rmsDB: Float
    public let peakDB: Float

    public init(rmsDB: Float, peakDB: Float) {
        self.rmsDB = rmsDB
        self.peakDB = peakDB
    }
}

/// Shared audio math, buffering and resampling utilities used by both the
/// real-time processor and the offline stage audition pipeline.
public enum AudioDSP {
    public static func sampleHash(_ sample: [Float]) -> Int {
        var hasher = Hasher()
        hasher.combine(sample.count)
        sample.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }

    public static func sanitizeAndClamp(_ samples: [Float]) -> [Float] {
        var out = samples
        sanitizeAndClampInPlace(&out)
        return out
    }

    public static func sanitizeAndClampInPlace(_ samples: inout [Float]) {
        for index in samples.indices {
            let value = samples[index]
            samples[index] = value.isFinite ? min(1, max(-1, value)) : 0
        }
    }

    @inline(__always)
    public static func softLimit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0 }
        let knee: Float = 0.85
        let ceiling: Float = 0.99
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let excess = (magnitude - knee) / (ceiling - knee)
        let limited = knee + (ceiling - knee) * tanhf(excess)
        return sample < 0 ? -limited : limited
    }

    public static func applyGain(_ samples: [Float], gainDB: Float) -> [Float] {
        var out: [Float] = []
        applyGain(samples, gainDB: gainDB, into: &out)
        return out
    }

    /// Writes gained and soft-limited samples into a reusable buffer without
    /// reallocating once capacity is warm.
    public static func applyGain(_ samples: [Float], gainDB: Float, into out: inout [Float]) {
        out.removeAll(keepingCapacity: true)
        out.reserveCapacity(samples.count)
        let gain: Float = gainDB != 0 ? powf(10, gainDB / 20) : 1
        for value in samples {
            guard value.isFinite else {
                out.append(0)
                continue
            }
            out.append(softLimit(value * gain))
        }
    }

    public static func preLimiterPeakDB(_ samples: [Float], gainDB: Float) -> Float {
        let gain: Float = gainDB != 0 ? powf(10, gainDB / 20) : 1
        var peak: Float = 0
        for sample in samples where sample.isFinite {
            let scaled = abs(sample * gain)
            if scaled > peak { peak = scaled }
        }
        return decibels(peak)
    }

    public static func levels(of samples: [Float]) -> StageLevels {
        guard !samples.isEmpty else { return StageLevels(rmsDB: -120, peakDB: -120) }
        var sumSquares: Double = 0
        var peak: Float = 0
        for sample in samples where sample.isFinite {
            let value = abs(sample)
            if value > peak { peak = value }
            sumSquares += Double(sample) * Double(sample)
        }
        let rms = Float(sqrt(sumSquares / Double(samples.count)))
        return StageLevels(rmsDB: decibels(rms), peakDB: decibels(peak))
    }

    public static func decibels(_ linear: Float) -> Float {
        guard linear.isFinite, linear > 1e-6 else { return -120 }
        return max(-120, 20 * log10(linear))
    }

    public static func formatDB(_ value: Float) -> String {
        value <= -99 ? "-∞ dBFS" : String(format: "%.1f dBFS", value)
    }
}

/// Cursor-backed FIFO of Float samples that avoids O(N) `removeFirst` shifts on
/// every audio hop/chunk by compacting only once the consumed prefix grows large.
public struct SampleQueue {
    private var storage: [Float]
    private var head: Int = 0
    private let compactThreshold: Int

    public init(repeating value: Float = 0, count: Int = 0, compactThreshold: Int = 16384) {
        self.storage = count > 0 ? [Float](repeating: value, count: count) : []
        self.compactThreshold = max(1024, compactThreshold)
    }

    public var count: Int { storage.count - head }
    public var isEmpty: Bool { count == 0 }

    public mutating func reserveCapacity(_ capacity: Int) {
        storage.reserveCapacity(capacity)
    }

    public mutating func append(contentsOf samples: [Float]) {
        storage.append(contentsOf: samples)
    }

    public mutating func append(contentsOf samples: ArraySlice<Float>) {
        storage.append(contentsOf: samples)
    }

    public mutating func append(zeros count: Int) {
        guard count > 0 else { return }
        storage.append(contentsOf: repeatElement(Float.zero, count: count))
    }

    public func slice(_ range: Range<Int>) -> ArraySlice<Float> {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "SampleQueue.slice out of bounds")
        return storage[(head + range.lowerBound)..<(head + range.upperBound)]
    }

    public func prefix(_ length: Int) -> ArraySlice<Float> {
        let clamped = max(0, min(length, count))
        return storage[head..<(head + clamped)]
    }

    public func energy(in range: Range<Int>) -> Float {
        precondition(range.lowerBound >= 0 && range.upperBound <= count, "SampleQueue.energy out of bounds")
        var sum: Float = 0
        let lower = head + range.lowerBound
        let upper = head + range.upperBound
        storage.withUnsafeBufferPointer { buf in
            for i in lower..<upper {
                let v = buf[i]
                sum += v * v
            }
        }
        return sum
    }

    public mutating func zeroPrefix(_ length: Int) {
        let clamped = max(0, min(length, count))
        guard clamped > 0 else { return }
        storage.withUnsafeMutableBufferPointer { buf in
            for i in head..<(head + clamped) {
                buf[i] = 0
            }
        }
    }

    public mutating func popFirst(_ length: Int) -> [Float] {
        let clamped = max(0, min(length, count))
        guard clamped > 0 else { return [] }
        let out = Array(storage[head..<(head + clamped)])
        discard(clamped)
        return out
    }

    public mutating func discard(_ length: Int) {
        let clamped = max(0, min(length, count))
        guard clamped > 0 else { return }
        head += clamped
        if head == storage.count {
            storage.removeAll(keepingCapacity: true)
            head = 0
        } else if head >= compactThreshold && head * 2 >= storage.count {
            storage.removeFirst(head)
            head = 0
        }
    }

    public mutating func reset(repeating value: Float = 0, count: Int = 0) {
        storage.removeAll(keepingCapacity: true)
        if count > 0 {
            storage.append(contentsOf: repeatElement(value, count: count))
        }
        head = 0
    }
}

/// Exact 3:1 integer streaming decimator (48 kHz -> 16 kHz) using a 65-tap
/// Blackman-windowed sinc low-pass FIR filter.
///
/// Unlike `AVAudioConverter`, this has zero Objective-C buffer allocations,
/// exact 3:1 sample counts (`out.count == (remainder + in.count) / 3`), and a
/// fixed 30-sample (0.625 ms, or 10 samples at 16 kHz) group delay, preventing
/// sample-count jitter against parallel 48 kHz audio in `FullBandVoiceGate`.
public final class Decimator3x {
    public static let taps = 65
    private static let coeffs: [Float] = {
        let n = taps
        let half = (n - 1) / 2
        let fc = 7000.0 / 48000.0 // cutoff 7.0 kHz at 48 kHz (16 kHz Nyquist = 8 kHz)
        var h = [Double](repeating: 0, count: n)
        var sum = 0.0
        for i in 0..<n {
            let m = Double(i - half)
            let sinc = m == 0 ? 2.0 * fc : sin(2.0 * .pi * fc * m) / (.pi * m)
            let w = 0.42 - 0.5 * cos(2.0 * .pi * Double(i) / Double(n - 1))
                + 0.08 * cos(4.0 * .pi * Double(i) / Double(n - 1))
            let val = sinc * w
            h[i] = val
            sum += val
        }
        return h.map { Float($0 / sum) }
    }()

    private var history: [Float]

    public init() {
        history = [Float](repeating: 0, count: Self.taps - 3)
    }

    public func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        history.append(contentsOf: samples)
        let available = history.count - Self.taps + 1
        guard available > 0 else { return [] }
        let outCount = (available + 2) / 3
        var out = [Float](repeating: 0, count: outCount)
        let taps = Self.taps
        Self.coeffs.withUnsafeBufferPointer { c in
            history.withUnsafeBufferPointer { h in
                for k in 0..<outCount {
                    let base = k * 3
                    var acc: Float = 0
                    for j in 0..<taps {
                        acc += h[base + j] * c[j]
                    }
                    out[k] = acc
                }
            }
        }
        history.removeFirst(outCount * 3)
        return out
    }

    public func reset() {
        history.removeAll(keepingCapacity: true)
        history.append(contentsOf: repeatElement(Float.zero, count: Self.taps - 3))
    }
}
