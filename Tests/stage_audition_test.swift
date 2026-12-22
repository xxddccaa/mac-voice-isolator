import Foundation

@main
struct StageAuditionTests {
    static func main() {
        // Silence and decibel floor.
        let silent = StageAuditionPipeline.levels(of: [Float](repeating: 0, count: 480))
        precondition(silent.rmsDB == -120 && silent.peakDB == -120)
        precondition(StageAuditionPipeline.formatDB(silent.rmsDB) == "-∞ dBFS")

        // Full-scale square wave levels.
        let half = StageAuditionPipeline.levels(of: [Float](repeating: 0.5, count: 480))
        precondition(abs(half.peakDB - (-6.02)) < 0.05)
        precondition(abs(half.rmsDB - (-6.02)) < 0.05)

        // Soft limiter, gain and NaN/Inf sanitization (zero hard clipping, smooth ceiling).
        let gained = StageAuditionPipeline.applyGain([0.25, -0.8, -2.0, .nan, .infinity, -.infinity], gainDB: 6)
        precondition(gained[0] > 0.49 && gained[0] < 0.51) // linear below knee (0.85)
        precondition(gained[1] < -0.95 && gained[1] > -0.99) // smoothly soft-limited
        precondition(gained[2] < -0.98 && gained[2] >= -0.99) // stays inside [-0.99, 0.99]
        precondition(gained[3] == 0 && gained[4] == 0 && gained[5] == 0)
        precondition(StageAuditionPipeline.preLimiterPeakDB([0.5], gainDB: 6) > -0.1)

        // Causal lookahead alignment: a pulse originally at sample 16000
        // preceded by 7680 leading zeros aligns right back to 16000.
        var padded = [Float](repeating: 0, count: 7680 + 24000)
        padded[7680 + 16000] = 0.75
        let aligned = StageAuditionPipeline.alignOutput(padded, expectedCount: 24000, leadingDelay: 7680)
        precondition(aligned.count == 24000)
        precondition(aligned[16000] == 0.75)
        precondition(aligned[0] == 0 && aligned[15999] == 0)

        // Hop summary statistics.
        let hops = [
            SpeakerHop(id: 0, timeSec: 0.0, score: nil, isOpen: false, held: false),
            SpeakerHop(id: 1, timeSec: 0.16, score: 0.20, isOpen: true, held: true),
            SpeakerHop(id: 2, timeSec: 0.32, score: 0.40, isOpen: true, held: false),
            SpeakerHop(id: 3, timeSec: 0.48, score: 0.60, isOpen: true, held: false),
        ]
        let summary = StageAuditionPipeline.summarizeHops(hops)
        precondition(summary.totalHops == 4 && summary.openHops == 3 && summary.heldHops == 1 && summary.scoredHops == 3)
        precondition(summary.minScore == 0.20 && summary.medianScore == 0.40 && summary.maxScore == 0.60)

        // Local persistence store (in a temp directory outside the repo).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-isolator-audition-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = StageAuditionStore(directory: tempDir)
        let samples: [Float] = [0, 0.25, -0.5, 0.75]
        let saved = try! store.save(
            samples: samples, sampleRate: 48000, microphoneModeRaw: 0, deviceName: "Test Mic", name: "测试句")
        precondition(store.list() == [saved])
        precondition((try! store.loadSamples(id: saved.id)) == samples)
        let perms = (try! FileManager.default.attributesOfItem(atPath: store.fileURL(for: saved.id).path)[.posixPermissions] as? NSNumber)?.intValue
        precondition(perms == 0o600)
        try! store.delete(id: saved.id)
        precondition(store.list().isEmpty)
        print("Stage audition: levels, gain clamping, delay alignment, hop summary and local store passed")
    }
}
