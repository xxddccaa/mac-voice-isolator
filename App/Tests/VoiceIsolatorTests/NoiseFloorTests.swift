import VoiceIsolatorCore
import XCTest
@testable import VoiceIsolator

/// The noise model may pull anything down by at most
/// `Processor.noiseAttenuationLimitDB`: past that it ducks speech that
/// overlaps loud noise, which sounds like the voice dropping out.
final class NoiseFloorTests: XCTestCase {
    static let rate = 48000
    private var model: URL!

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/models")
        guard let m = ModelFiles.at(directory: dir) else {
            XCTFail("Models missing in \(dir.path); run scripts/fetch-deps.sh")
            throw XCTSkip("no models")
        }
        model = m.noise
    }

    /// The dry mix only caps the model if it lines up sample-exactly; a model
    /// update that changes the delay must fail here, not smear the audio.
    func testModelDelayMatchesForEveryLatencySetting() throws {
        let speech = Array(try RealtimeTests.fixture().prefix(Self.rate * 8))
        for chunkMs in [20, 40, 80] {
            let d = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: model))
            let out = Self.run(speech, chunk: chunkMs * Self.rate / 1000) { d.process($0, sampleRate: Self.rate) }
            XCTAssertEqual(Self.bestLag(out: out, input: speech), StreamingDenoiser.noiseModelDelaySamples,
                           "delay changed at \(chunkMs) ms chunks")
        }
    }

    func testLiteDryMixAlignmentAndContinuousOutput() throws {
        let base = model.deletingLastPathComponent()
        guard let lite = ModelFiles.at(directory: base, profile: .lite) else {
            throw XCTSkip("Run scripts/fetch-deps.sh --with-lite")
        }
        let speech = Array(try RealtimeTests.fixture().prefix(Self.rate * 8))
        let converter = try XCTUnwrap(StreamResampler(from: 48000, to: 16000))
        let downsampled = converter.process(speech)
        for chunkMs in [20, 40, 80] {
            let noise = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: lite.noise, profile: .lite))
            XCTAssertEqual(noise.modelSampleRate, 16000)
            let wet = Self.run(downsampled, chunk: chunkMs * 16) { noise.process($0, sampleRate: 16000) }
            XCTAssertEqual(Self.bestLag(out: wet, input: downsampled), 0)
            let stage = try XCTUnwrap(NoiseStage(models: lite))
            for _ in 0..<2 {
                let output = Self.run(speech, chunk: chunkMs * 48) { stage.process($0) }
                XCTAssertLessThan(abs(output.count - speech.count), Self.rate / 20)
                XCTAssertTrue(output.allSatisfy(\.isFinite))
                XCTAssertGreaterThan(Self.db(output), -60)
                stage.reset()
            }
        }
    }

    /// Ungated, the floor caps the cut at exactly the limit.
    func testUngatedFloorCapsAtTheLimit() throws {
        let noise = Self.whiteNoise(seconds: 4)
        let d = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: model))
        var mix = DelayedDryMix(gain: Processor.noiseDryGain, delay: StreamingDenoiser.noiseModelDelaySamples)
        let out = Self.run(noise, chunk: 1920) { mix.push($0); return mix.mix(d.process($0, sampleRate: Self.rate)) }
        let drop = Self.db(Array(out[Self.rate...])) - Self.db(Array(noise[Self.rate...]))
        print("ungated, noise alone: \(drop) dB")
        XCTAssertEqual(drop, -Processor.noiseAttenuationLimitDB, accuracy: 1.5)
    }

    /// Gated, noise with nobody talking is removed as fully as without a floor.
    func testNoiseAloneIsRemoved() throws {
        let noise = Self.whiteNoise(seconds: 4)
        let d = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: model))
        var mix = DelayedDryMix(gain: Processor.noiseDryGain, delay: StreamingDenoiser.noiseModelDelaySamples,
                                speechGated: true)
        let out = Self.run(noise, chunk: 1920) { mix.push($0); return mix.mix(d.process($0, sampleRate: Self.rate)) }
        let drop = Self.db(Array(out[Self.rate...])) - Self.db(Array(noise[Self.rate...]))
        print("gated, noise alone: \(drop) dB")
        XCTAssertLessThan(drop, -35, "noise alone leaks through the floor")
    }

    /// The speech gate, with a stand-in for the model: it passes the "voice"
    /// (output = input), ducks it to nothing for 200 ms (a knock), passes it
    /// again, then stops passing anything while the input goes on (noise only).
    /// Measured on real recordings, the model ducks talking-over-knocks like
    /// this in short bursts; synthetic speech plus knocks does not reproduce it.
    func testGateHoldsFloorThroughDucksAndClosesForNoise() {
        let delay = 480
        let rate = Self.rate
        let dry = (0..<rate * 3).map { 0.3 * sinf(2 * .pi * 300 * Float($0) / Float(rate)) }
        func wet(_ k: Int) -> Float {      // model output for output sample k
            let t = Double(k) / Double(rate)
            if (1.0..<1.2).contains(t) || t >= 1.8 { return 0 }   // knock, then noise only
            return k >= delay ? dry[k - delay] : 0
        }
        var mix = DelayedDryMix(gain: Processor.noiseDryGain, delay: delay, speechGated: true)
        var out: [Float] = []
        for c in stride(from: 0, to: dry.count, by: 960) {
            let chunk = Array(dry[c..<min(c + 960, dry.count)])
            mix.push(chunk)
            out += mix.mix((c..<c + chunk.count).map(wet))
        }
        func level(_ from: Double, _ to: Double) -> Float {
            Self.db(Array(out[Int(from * Double(rate))..<Int(to * Double(rate))]))
        }
        let voice = Self.db(dry)
        print("voice \(voice) dB, knock \(level(1.02, 1.18)) dB, noise only \(level(2.6, 3.0)) dB")
        XCTAssertEqual(level(1.02, 1.18), voice - Processor.noiseAttenuationLimitDB, accuracy: 1.5,
                       "floor did not hold the voice through the knock")
        XCTAssertLessThan(level(2.6, 3.0), voice - 60, "gate did not close for noise alone")
    }

    /// Clean speech keeps its level, and the dry signal adds to it coherently:
    /// aligned, gain g raises speech by 20*log10(1+g) dB (+0.83 dB at 0.1);
    /// misaligned it would add only ~10*log10(1+g^2) (+0.04 dB).
    func testSpeechKeepsItsLevel() throws {
        let speech = Array(try RealtimeTests.fixture().prefix(Self.rate * 8))
        let d = try XCTUnwrap(StreamingDenoiser.noiseSuppressor(model: model))
        var mix = DelayedDryMix(gain: Processor.noiseDryGain, delay: StreamingDenoiser.noiseModelDelaySamples,
                                speechGated: true)
        let out = Self.run(speech, chunk: 1920) { mix.push($0); return mix.mix(d.process($0, sampleRate: Self.rate)) }
        let change = Self.db(Array(out[Self.rate...])) - Self.db(Array(speech[(Self.rate - 1920)..<(out.count - 1920)]))
        print("speech level change: \(change) dB")
        let coherent = 20 * log10f(1 + Processor.noiseDryGain)
        XCTAssertEqual(change, coherent, accuracy: 0.3, "dry mix not aligned with the model output")
    }

    static func whiteNoise(seconds: Int) -> [Float] {
        var g = SystemRandomNumberGenerator()
        return (0..<rate * seconds).map { _ in Float.random(in: -0.05...0.05, using: &g) }
    }

    static func run(_ input: [Float], chunk: Int, _ f: ([Float]) -> [Float]) -> [Float] {
        var out: [Float] = []
        for c in stride(from: 0, to: input.count, by: chunk) {
            out += f(Array(input[c..<min(c + chunk, input.count)]))
        }
        return out
    }

    static func bestLag(out: [Float], input: [Float]) -> Int {
        var best = (0, -Float.infinity)
        for lag in 0..<4800 {
            var s: Float = 0
            for k in stride(from: rate, to: min(out.count, input.count, rate * 4), by: 3) { s += out[k] * input[k - lag] }
            if s > best.1 { best = (lag, s) }
        }
        return best.0
    }

    static func db(_ x: [Float]) -> Float {
        10 * log10f(x.reduce(0) { $0 + $1 * $1 } / Float(max(1, x.count)) + 1e-20)
    }
}

/// Noise alone, end to end through the real processing chain: removed.
final class NoiseFloorChainTests: XCTestCase {
    func testNoiseAloneIsRemovedThroughProcessor() throws {
        try check(inputRate: RealtimeTests.rate)
    }

    /// AirPods in call mode deliver 24 kHz, resampled to 48 kHz before the model.
    func testNoiseAloneIsRemovedThroughProcessorAt24kHz() throws {
        try check(inputRate: 24000)
    }

    private func check(inputRate: Int) throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/models")
        let models = try XCTUnwrap(ModelFiles.at(directory: dir))
        var g = SystemRandomNumberGenerator()
        let noise = (0..<inputRate * 2).map { _ in Float.random(in: -0.05...0.05, using: &g) }
        let h = RealtimeTests.Harness(models: models, voiceSample: Array(try RealtimeTests.fixture().prefix(RealtimeTests.rate * 12)), inputRate: inputRate)
        h.options.extractVoice = false
        h.processor.update(options: h.options)
        h.capture = true
        _ = h.run(input: noise, seconds: 6)
        h.stop()
        let tail = Array(h.captured.suffix(RealtimeTests.rate * 3))
        let drop = NoiseFloorTests.db(tail) - NoiseFloorTests.db(noise)
        print("chain at \(inputRate) Hz, noise alone: \(drop) dB over \(tail.count) samples")
        XCTAssertLessThan(drop, -35, "noise alone leaks through the floor")
    }
}
