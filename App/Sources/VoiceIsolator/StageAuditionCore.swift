import Foundation

struct StageAuditionSettings: Equatable {
    var noiseReduction: NoiseReductionMode
    var mode: VoiceMode
    var modelSelection: ModelSelection
    var threshold: Double
    var gateMode: VoiceGateMode
    var chunkMs: Int
    var outputGainDB: Double
}

enum StageKind: String, CaseIterable, Identifiable {
    case raw, noise, extraction, final

    var id: String { rawValue }

    var stepNumber: Int {
        switch self {
        case .raw: return 0
        case .noise: return 1
        case .extraction: return 2
        case .final: return 3
        }
    }

    var title: String {
        switch self {
        case .raw: return "原始麦克风"
        case .noise: return "第 1 层 · 软件降噪后"
        case .extraction: return "第 2 层 · 人声提取后"
        case .final: return "最终输出 · 送往微信前"
        }
    }
}

struct SpeakerHop: Identifiable, Equatable {
    let id: Int
    let timeSec: Double
    let score: Float?
    let isOpen: Bool
    let held: Bool

    init(id: Int, timeSec: Double, score: Float?, isOpen: Bool, held: Bool = false) {
        self.id = id
        self.timeSec = timeSec
        self.score = score
        self.isOpen = isOpen
        self.held = held
    }
}

struct StageLevels: Equatable {
    let rmsDB: Float
    let peakDB: Float
}

struct SpeakerHopSummary: Equatable {
    let totalHops: Int
    let openHops: Int
    let heldHops: Int
    let scoredHops: Int
    let minScore: Float?
    let medianScore: Float?
    let maxScore: Float?
}

enum StageAuditionPipeline {
    static func levels(of samples: [Float]) -> StageLevels {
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

    static func decibels(_ linear: Float) -> Float {
        guard linear.isFinite, linear > 1e-6 else { return -120 }
        return max(-120, 20 * log10(linear))
    }

    static func sanitizeAndClamp(_ samples: [Float]) -> [Float] {
        samples.map { value in
            value.isFinite ? min(1, max(-1, value)) : 0
        }
    }

    static func softLimit(_ sample: Float) -> Float {
        guard sample.isFinite else { return 0 }
        let knee: Float = 0.85
        let ceiling: Float = 0.99
        let magnitude = abs(sample)
        guard magnitude > knee else { return sample }
        let excess = (magnitude - knee) / (ceiling - knee)
        let limited = knee + (ceiling - knee) * tanhf(excess)
        return sample < 0 ? -limited : limited
    }

    static func applyGain(_ samples: [Float], gainDB: Float) -> [Float] {
        let gain: Float = gainDB != 0 ? powf(10, gainDB / 20) : 1
        return samples.map { value in
            guard value.isFinite else { return 0 }
            return softLimit(value * gain)
        }
    }

    static func preLimiterPeakDB(_ samples: [Float], gainDB: Float) -> Float {
        let gain: Float = gainDB != 0 ? powf(10, gainDB / 20) : 1
        var peak: Float = 0
        for sample in samples where sample.isFinite {
            let scaled = abs(sample * gain)
            if scaled > peak { peak = scaled }
        }
        return decibels(peak)
    }

    /// Removes causal streaming lookahead zeros and clamps/pads to `expectedCount`
    /// so every stage stays time-aligned for mid-sentence A/B switching.
    static func alignOutput(_ samples: [Float], expectedCount: Int, leadingDelay: Int) -> [Float] {
        guard expectedCount > 0 else { return [] }
        let start = min(max(0, leadingDelay), samples.count)
        let available = max(0, samples.count - start)
        let copyCount = min(expectedCount, available)
        var aligned = [Float](repeating: 0, count: expectedCount)
        if copyCount > 0 {
            for index in 0..<copyCount {
                aligned[index] = samples[start + index]
            }
        }
        return aligned
    }

    static func summarizeHops(_ hops: [SpeakerHop]) -> SpeakerHopSummary {
        let openHops = hops.filter(\.isOpen).count
        let heldHops = hops.filter { $0.isOpen && $0.held }.count
        let scores = hops.compactMap(\.score).filter(\.isFinite).sorted()
        let median: Float?
        if scores.isEmpty {
            median = nil
        } else if scores.count % 2 == 1 {
            median = scores[scores.count / 2]
        } else {
            median = (scores[scores.count / 2 - 1] + scores[scores.count / 2]) / 2
        }
        return SpeakerHopSummary(
            totalHops: hops.count,
            openHops: openHops,
            heldHops: heldHops,
            scoredHops: scores.count,
            minScore: scores.first,
            medianScore: median,
            maxScore: scores.last)
    }

    static func formatDB(_ value: Float) -> String {
        value <= -99 ? "-∞ dBFS" : String(format: "%.1f dBFS", value)
    }
}

struct AuditionClipMeta: Codable, Identifiable, Equatable {
    let id: UUID
    let name: String
    let createdAt: Date
    let sampleRate: Int
    let frameCount: Int
    let microphoneModeRaw: Int
    let deviceName: String

    var durationSec: Double {
        Double(frameCount) / Double(max(1, sampleRate))
    }
}

/// Stores audition recordings locally outside the Git repository with private
/// file permissions (`0700` directory, `0600` files) for repeatable offline tuning.
final class StageAuditionStore {
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceIsolator", isDirectory: true)
            .appendingPathComponent("audition", isDirectory: true)
    }

    let directory: URL
    private let fm = FileManager.default
    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    init(directory: URL = StageAuditionStore.defaultDirectory) {
        self.directory = directory
    }

    func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).f32")
    }

    func ensureDirectory() throws {
        let parent = directory.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    func list() -> [AuditionClipMeta] {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([AuditionClipMeta].self, from: data) else {
            return []
        }
        return decoded
            .filter { fm.fileExists(atPath: fileURL(for: $0.id).path) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    func save(samples: [Float], sampleRate: Int = 48000, microphoneModeRaw: Int,
              deviceName: String, name: String? = nil, createdAt: Date = Date()) throws -> AuditionClipMeta {
        try ensureDirectory()
        let id = UUID()
        let displayName = name ?? Self.defaultName(for: createdAt)
        let meta = AuditionClipMeta(
            id: id,
            name: displayName,
            createdAt: createdAt,
            sampleRate: sampleRate,
            frameCount: samples.count,
            microphoneModeRaw: microphoneModeRaw,
            deviceName: deviceName)
        let audioURL = fileURL(for: id)
        let audioData = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try audioData.write(to: audioURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: audioURL.path)

        var items = list()
        items.insert(meta, at: 0)
        try writeIndex(items)
        return meta
    }

    func loadSamples(id: UUID) throws -> [Float] {
        let data = try Data(contentsOf: fileURL(for: id))
        let count = data.count / MemoryLayout<Float>.size
        var samples = [Float](repeating: 0, count: count)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }

    func delete(id: UUID) throws {
        let url = fileURL(for: id)
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        let remaining = list().filter { $0.id != id }
        try ensureDirectory()
        try writeIndex(remaining)
    }

    private func writeIndex(_ items: [AuditionClipMeta]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(items)
        try data.write(to: indexURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
    }

    private static func defaultName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm:ss"
        return "试听 \(formatter.string(from: date))"
    }
}
