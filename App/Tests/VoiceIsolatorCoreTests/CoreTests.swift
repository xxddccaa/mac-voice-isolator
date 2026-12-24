import AVFoundation
import Foundation
import VoiceIsolatorCore
import XCTest

final class CoreTests: XCTestCase {
    func testSampleQueueOperationsAndCompaction() {
        var q = SampleQueue(repeating: 0, count: 4, compactThreshold: 1024)
        XCTAssertEqual(q.count, 4)
        q.append(contentsOf: [1, 2, 3, 4])
        XCTAssertEqual(q.count, 8)
        XCTAssertEqual(Array(q.slice(4..<8)), [1, 2, 3, 4])
        XCTAssertEqual(q.energy(in: 4..<8), 30, accuracy: 1e-5)
        q.zeroPrefix(6)
        XCTAssertEqual(Array(q.prefix(8)), [0, 0, 0, 0, 0, 0, 3, 4])
        XCTAssertEqual(q.popFirst(6), [0, 0, 0, 0, 0, 0])
        XCTAssertEqual(q.count, 2)
        // Stress compaction over many hops.
        for i in 0..<2000 {
            let block = [Float](repeating: Float(i % 17), count: 32)
            q.append(contentsOf: block)
            let popped = q.popFirst(32)
            XCTAssertEqual(popped.count, 32)
        }
        XCTAssertEqual(q.count, 2)
    }

    func testDecimator3xExactCountAndFrequencyResponse() {
        let decimator = Decimator3x()
        // Exact 3:1 output count across 20/40/80 ms chunks and arbitrary chunk sizes.
        var totalIn = 0
        var totalOut = 0
        for size in [960, 1920, 3840, 137, 512, 1001, 2] {
            let block = [Float](repeating: 0.25, count: size)
            let out = decimator.process(block)
            totalIn += size
            totalOut += out.count
            XCTAssertEqual(totalOut, totalIn / 3, "exact 3:1 ratio violated at size \(size)")
        }

        // Passband (1 kHz) preserved; stopband (12 kHz > 8 kHz Nyquist) strongly attenuated.
        func toneRMS(freq: Float) -> Float {
            decimator.reset()
            let n = 48000
            let signal = (0..<n).map { i in sinf(2 * .pi * freq * Float(i) / 48000) }
            var out: [Float] = []
            for start in stride(from: 0, to: n, by: 1920) {
                out.append(contentsOf: decimator.process(Array(signal[start..<(start + 1920)])))
            }
            XCTAssertEqual(out.count, n / 3)
            let steady = Array(out.dropFirst(1000))
            return sqrt(steady.reduce(Float.zero) { $0 + $1 * $1 } / Float(steady.count))
        }
        let passRMS = toneRMS(freq: 1000)
        let stopRMS = toneRMS(freq: 12000)
        XCTAssertEqual(passRMS, sqrt(0.5), accuracy: 0.03, "1 kHz passband attenuated")
        XCTAssertLessThan(stopRMS, 0.001, "12 kHz stopband not sufficiently attenuated (got \(stopRMS))")
    }

    func testAudioDSPReusableGainBuffer() {
        var buffer: [Float] = []
        let input: [Float] = [0.25, -0.8, -2.0, .nan, .infinity, -.infinity]
        AudioDSP.applyGain(input, gainDB: 6, into: &buffer)
        XCTAssertEqual(buffer.count, input.count)
        XCTAssertGreaterThan(buffer[0], 0.49)
        XCTAssertLessThan(buffer[0], 0.51)
        XCTAssertLessThan(buffer[1], -0.95)
        XCTAssertGreaterThan(buffer[1], -0.99)
        XCTAssertGreaterThanOrEqual(buffer[2], -0.99)
        XCTAssertEqual(buffer[3], 0)
        XCTAssertEqual(buffer[4], 0)
        XCTAssertEqual(buffer[5], 0)
    }

    func testVoiceSampleStoreSafeLoadAndPermissions() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-sample-store-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("voice-sample-48k.f32")

        let samples = (0..<VoiceSampleStore.minimumSamples).map { Float($0 % 97) / 100 }
        try VoiceSampleStore.save(samples, to: file)

        let dirPerms = (try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? NSNumber)?.intValue
        let filePerms = (try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(dirPerms, 0o700)
        XCTAssertEqual(filePerms, 0o600)
        XCTAssertEqual(VoiceSampleStore.load(from: file), samples)

        // Malformed (non-multiple-of-4 bytes) must return nil instead of trapping.
        let truncated = Data(repeating: 0x11, count: VoiceSampleStore.minimumSamples * 4 + 3)
        try truncated.write(to: file)
        XCTAssertNil(VoiceSampleStore.load(from: file))

        try VoiceSampleStore.delete(at: file)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testFullBandVoiceGateWithDecimator3xHasZeroGapsAt20ms() {
        let decimator = Decimator3x()
        var gate = FullBandVoiceGate(mode: .smooth)
        let totalSamples = 48000 * 3
        let audio48 = (0..<totalSamples).map { i in
            let t = Float(i) / 48000
            return sinf(2 * .pi * 1000 * t) * 0.3 + sinf(2 * .pi * 12000 * t) * 0.3
        }
        let pad48 = audio48 + [Float](repeating: 0, count: FullBandVoiceGate.delay48)
        let chunk48 = 960 // 20 ms
        var out48: [Float] = []
        for off in stride(from: 0, to: pad48.count, by: chunk48) {
            let block48 = Array(pad48[off..<min(pad48.count, off + chunk48)])
            let block16 = decimator.process(block48)
            XCTAssertEqual(block16.count, block48.count / 3)
            let res = gate.process(audio48k: block48, analysis16k: block16, threshold: 0.35) { _ in 0.6 }
            out48.append(contentsOf: res.audio48k)
        }
        let aligned = Array(out48.dropFirst(FullBandVoiceGate.delay48))
        for i in 1000..<(totalSamples - 1000) {
            XCTAssertEqual(aligned[i], audio48[i], "sample mismatch at \(i)")
        }
    }
}
