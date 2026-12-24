import Foundation

public struct StageAuditionSettings: Equatable {
    public var noiseReduction: NoiseReductionMode
    public var mode: VoiceMode
    public var modelSelection: ModelSelection
    public var threshold: Double
    public var gateMode: VoiceGateMode
    public var chunkMs: Int
    public var outputGainDB: Double

    public init(noiseReduction: NoiseReductionMode, mode: VoiceMode, modelSelection: ModelSelection,
                threshold: Double, gateMode: VoiceGateMode, chunkMs: Int, outputGainDB: Double) {
        self.noiseReduction = noiseReduction
        self.mode = mode
        self.modelSelection = modelSelection
        self.threshold = threshold
        self.gateMode = gateMode
        self.chunkMs = chunkMs
        self.outputGainDB = outputGainDB
    }
}

public enum StageKind: String, CaseIterable, Identifiable {
    case raw, noise, extraction, final

    public var id: String { rawValue }

    public var stepNumber: Int {
        switch self {
        case .raw: return 0
        case .noise: return 1
        case .extraction: return 2
        case .final: return 3
        }
    }

    public var title: String {
        switch self {
        case .raw: return "原始麦克风"
        case .noise: return "第 1 层 · 软件降噪后"
        case .extraction: return "第 2 层 · 人声提取后"
        case .final: return "最终输出 · 送往微信前"
        }
    }
}

public struct SpeakerHop: Identifiable, Equatable {
    public let id: Int
    public let timeSec: Double
    public let score: Float?
    public let isOpen: Bool
    public let held: Bool

    public init(id: Int, timeSec: Double, score: Float?, isOpen: Bool, held: Bool = false) {
        self.id = id
        self.timeSec = timeSec
        self.score = score
        self.isOpen = isOpen
        self.held = held
    }
}

public struct SpeakerHopSummary: Equatable {
    public let totalHops: Int
    public let openHops: Int
    public let heldHops: Int
    public let scoredHops: Int
    public let minScore: Float?
    public let medianScore: Float?
    public let maxScore: Float?

    public init(totalHops: Int, openHops: Int, heldHops: Int, scoredHops: Int,
                minScore: Float?, medianScore: Float?, maxScore: Float?) {
        self.totalHops = totalHops
        self.openHops = openHops
        self.heldHops = heldHops
        self.scoredHops = scoredHops
        self.minScore = minScore
        self.medianScore = medianScore
        self.maxScore = maxScore
    }
}

public enum StageAuditionPipeline {
    public static func levels(of samples: [Float]) -> StageLevels {
        AudioDSP.levels(of: samples)
    }

    public static func decibels(_ linear: Float) -> Float {
        AudioDSP.decibels(linear)
    }

    public static func sanitizeAndClamp(_ samples: [Float]) -> [Float] {
        AudioDSP.sanitizeAndClamp(samples)
    }

    public static func softLimit(_ sample: Float) -> Float {
        AudioDSP.softLimit(sample)
    }

    public static func applyGain(_ samples: [Float], gainDB: Float) -> [Float] {
        AudioDSP.applyGain(samples, gainDB: gainDB)
    }

    public static func preLimiterPeakDB(_ samples: [Float], gainDB: Float) -> Float {
        AudioDSP.preLimiterPeakDB(samples, gainDB: gainDB)
    }

    /// Removes causal streaming lookahead zeros and clamps/pads to `expectedCount`
    /// so every stage stays time-aligned for mid-sentence A/B switching.
    public static func alignOutput(_ samples: [Float], expectedCount: Int, leadingDelay: Int) -> [Float] {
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

    public static func summarizeHops(_ hops: [SpeakerHop]) -> SpeakerHopSummary {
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

    public static func formatDB(_ value: Float) -> String {
        AudioDSP.formatDB(value)
    }
}

public struct AuditionClipMeta: Codable, Identifiable, Equatable {
    public let id: UUID
    public let name: String
    public let createdAt: Date
    public let sampleRate: Int
    public let frameCount: Int
    public let microphoneModeRaw: Int
    public let deviceName: String

    public var durationSec: Double {
        Double(frameCount) / Double(max(1, sampleRate))
    }

    public init(id: UUID, name: String, createdAt: Date, sampleRate: Int,
                frameCount: Int, microphoneModeRaw: Int, deviceName: String) {
        self.id = id
        self.name = name
        self.createdAt = createdAt
        self.sampleRate = sampleRate
        self.frameCount = frameCount
        self.microphoneModeRaw = microphoneModeRaw
        self.deviceName = deviceName
    }
}

/// Stores audition recordings locally outside the Git repository with private
/// file permissions (`0700` directory, `0600` files) for repeatable offline tuning.
public final class StageAuditionStore {
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceIsolator", isDirectory: true)
            .appendingPathComponent("audition", isDirectory: true)
    }

    public let directory: URL
    private let fm = FileManager.default
    private var indexURL: URL { directory.appendingPathComponent("index.json") }

    public init(directory: URL = StageAuditionStore.defaultDirectory) {
        self.directory = directory
    }

    public func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent("\(id.uuidString).f32")
    }

    public func ensureDirectory() throws {
        let parent = directory.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    public func list() -> [AuditionClipMeta] {
        guard let data = try? Data(contentsOf: indexURL),
              let decoded = try? JSONDecoder().decode([AuditionClipMeta].self, from: data) else {
            return []
        }
        return decoded
            .filter { fm.fileExists(atPath: fileURL(for: $0.id).path) }
            .sorted { $0.createdAt > $1.createdAt }
    }

    @discardableResult
    public func save(samples: [Float], sampleRate: Int = 48000, microphoneModeRaw: Int,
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

    public func loadSamples(id: UUID) throws -> [Float] {
        let data = try Data(contentsOf: fileURL(for: id))
        let count = data.count / MemoryLayout<Float>.size
        var samples = [Float](repeating: 0, count: count)
        _ = samples.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return samples
    }

    public func delete(id: UUID) throws {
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
