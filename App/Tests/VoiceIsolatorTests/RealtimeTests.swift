import AVFoundation
import CAudioIO
import VoiceIsolatorCore
import XCTest
@testable import VoiceIsolator

/// Runs the real processing chain against a simulated sound card: 10 ms of mic
/// audio goes in and 10 ms of processed audio comes out on every tick, in real
/// time, through the same pull logic the CoreAudio output callback uses. Any
/// underrun is audible on a call as the voice cutting in and out.
final class RealtimeTests: XCTestCase {
    static let rate = 48000
    static let tick = rate / 100

    private var models: ModelFiles!
    private var speech: [Float] = []
    private var voiceSample: [Float] = []

    override func setUpWithError() throws {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Vendor/models")
        guard let m = ModelFiles.at(directory: dir) else {
            XCTFail("Models missing in \(dir.path); run scripts/fetch-deps.sh")
            throw XCTSkip("no models")
        }
        models = m
        // One synthesized recording: the first half trains the voice, the
        // second half is what gets spoken into the "mic".
        let all = try Self.fixture()
        voiceSample = Array(all[..<(all.count / 2)])
        speech = Array(all[(all.count / 2)...])
    }

    /// The default setup with both models on: audio flows from the first
    /// moment of a call, the voice model really runs, and nothing cuts out.
    func testBothModelsPlayWithoutDropouts() throws {
        let h = Harness(models: models, voiceSample: voiceSample)
        let r = h.run(input: speech, seconds: 20)
        let stats = h.processor.currentStats()
        h.stop()
        print("both models: \(r), \(Self.describe(stats))")

        let firstAudio = try XCTUnwrap(r.firstAudio, "no audio came out at all")
        XCTAssertLessThan(firstAudio, 0.3, "silence at the start of the call")
        let active = try XCTUnwrap(r.voiceActiveAt, "voice model never started")
        XCTAssertLessThan(active, 6, "voice model took too long to start")
        // Switching from noise-only to the voice model needs a bigger cushion,
        // which may cost one short gap at that moment; never more.
        XCTAssertLessThanOrEqual(r.underruns(from: 0), 2, "audio cut out: \(r.underrunTimes)")
        // Known limit: under heavy CPU load (a call app, builds, a VM) the
        // voice model still spikes past its cushion about once per 2-3
        // minutes. The bug this guards against produced ~100 gaps per run.
        XCTAssertLessThanOrEqual(r.underruns(from: active + 1), 1, "audio cut out while running: \(r.underrunTimes)")
        XCTAssertLessThan(r.silentFraction(from: active + 1), 0.01)
        XCTAssertNil(stats.modelError)
        XCTAssertTrue(stats.voiceActive, "voice model not in use at the end")
        let expectedChunks = (20 - active) / (Double(Processor.minVoiceChunkMs) / 1000)
        XCTAssertGreaterThan(Double(stats.voiceChunks), expectedChunks * 0.9, "voice model skipped audio")
        if Processor.voiceModelThreads() >= 3 {
            // Macs with 5+ performance cores are what the voice settings are
            // sized for; there it must really run, not just fall back.
            XCTAssertFalse(stats.voiceFallback, "voice model could not keep up on this Mac")
        }
    }

    /// A stall upstream (here: the mic delivering nothing for 0.6 s, then all
    /// at once) is not the voice model being slow: no fallback, quick recovery.
    func testUpstreamHiccupDoesNotPauseVoice() throws {
        let h = Harness(models: models, voiceSample: voiceSample)
        let r = h.run(input: speech, seconds: 14, stallInputAt: 7, stallFor: 0.6)
        let stats = h.processor.currentStats()
        h.stop()
        print("hiccup: \(r), \(Self.describe(stats))")

        XCTAssertFalse(stats.voiceFallback, "an upstream hiccup paused the voice model")
        XCTAssertTrue(stats.voiceActive)
        XCTAssertEqual(r.underruns(from: 9), 0, "no recovery after the hiccup: \(r.underrunTimes)")
    }

    /// The voice thread stalling once (descheduled, one very slow call) leaves
    /// over 0.5 s queued for it: that stale audio must be dropped, not worked
    /// through, and one stall is not a reason to pause the voice model.
    func testStalledVoiceThreadDropsStaleBacklog() throws {
        let h = Harness(models: models, voiceSample: voiceSample)
        _ = h.run(input: speech, seconds: 6)
        XCTAssertTrue(h.processor.currentStats().voiceActive, "voice model not running before the stall")
        h.processor.setExtraVoiceDelayForTesting(1.2)
        _ = h.run(input: speech, seconds: 0.2)
        h.processor.setExtraVoiceDelayForTesting(0)
        let r = h.run(input: speech, seconds: 5)
        let stats = h.processor.currentStats()
        h.stop()
        print("voice stall: \(r), backlog drops \(stats.backlogDrops), \(Self.describe(stats))")

        XCTAssertGreaterThan(stats.backlogDrops, 0, "stale backlog was worked through, not dropped")
        XCTAssertFalse(stats.voiceFallback, "one stall paused the voice model")
        XCTAssertEqual(r.underruns(from: 2), 0, "no recovery after the stall: \(r.underrunTimes)")
    }

    /// A Mac too slow for "Only my voice" must fall back to smooth audio, not
    /// chop, and switching it off and on (even instantly) must try again.
    func testTooSlowVoiceModelFallsBackInsteadOfCuttingOut() throws {
        let h = Harness(models: models, voiceSample: voiceSample)
        h.processor.setExtraVoiceDelayForTesting(0.12) // per 80 ms chunk: hopelessly slow
        let r = h.run(input: speech, seconds: 16)
        let stats = h.processor.currentStats()
        print("slow voice model: \(r), \(Self.describe(stats))")

        XCTAssertTrue(stats.voiceFallback, "slow voice model was never paused")
        XCTAssertFalse(stats.voiceActive)
        XCTAssertEqual(r.underruns(from: 9), 0, "output still cut out after the fallback: \(r.underrunTimes)")
        XCTAssertLessThan(r.silentFraction(from: 9), 0.01)

        // Off and on again within one moment: the voice thread may never see
        // the "off", the retry must still happen.
        h.processor.setExtraVoiceDelayForTesting(0)
        let chunksBefore = stats.voiceChunks
        h.options.extractVoice = false
        h.processor.update(options: h.options)
        h.options.extractVoice = true
        h.processor.update(options: h.options)
        _ = h.run(input: speech, seconds: 2)
        let after = h.processor.currentStats()
        h.stop()
        XCTAssertFalse(after.voiceFallback, "fallback was not cleared by toggling")
        XCTAssertGreaterThan(after.voiceChunks, chunksBefore + 10, "voice model did not run again")
    }

    /// With the voice model already loaded (preloaded at launch, or an earlier
    /// call), every call starts in voice mode: no mid-call switch, no gap.
    func testWarmEngineStartsEveryCallWithoutGap() throws {
        try warmUp()

        for call in 1...2 {
            let h = Harness(models: models, voiceSample: voiceSample)
            let r = h.run(input: speech, seconds: 8)
            let stats = h.processor.currentStats()
            h.stop()
            print("warm call \(call): \(r), \(Self.describe(stats))")
            let active = try XCTUnwrap(r.voiceActiveAt, "voice model never started")
            XCTAssertLessThan(active, 0.2, "call \(call) did not start in voice mode")
            XCTAssertEqual(r.underruns(from: 0), 0, "call \(call) cut out: \(r.underrunTimes)")
        }
    }

    /// Two loads of one sample at once (a quick stop/start) share one engine.
    func testConcurrentLoadsShareOneEngine() throws {
        let sample = Array(voiceSample.reversed())   // a key no other test uses
        let key = VoiceEngineCache.key(for: sample)
        let done = DispatchGroup()
        var got: [Processor.VoiceEngine?] = []
        let lock = NSLock()
        for _ in 0..<2 {
            done.enter()
            VoiceEngineCache.shared.load(key: key, sample: sample, models: models) { e in
                lock.lock(); got.append(e); lock.unlock(); done.leave()
            }
        }
        XCTAssertEqual(done.wait(timeout: .now() + 60), .success, "loads did not finish")
        let a = try XCTUnwrap(got.first ?? nil), b = try XCTUnwrap(got.last ?? nil)
        XCTAssertTrue(a === b, "the same sample was loaded twice")
    }

    func testVerifiedModeMutesWithoutEnrollment() {
        let harness = Harness(models: models, voiceSample: voiceSample, verifySpeaker: true)
        harness.processor.update(voiceSample: nil)
        harness.capture = true
        defer { harness.stop() }
        _ = harness.run(input: speech, seconds: 2)
        XCTAssertGreaterThan(harness.captured.count, Self.rate)
        XCTAssertTrue(harness.captured.allSatisfy { $0 == 0 })
    }

    func testHandsFreeRecoversAfterQuietStandby() throws {
        try checkHandsFreeRecovery()
    }

    func testLiteUsesItsOwnEngineAndRecoversAfterQuietStandby() throws {
        let base = models.noise.deletingLastPathComponent()
        guard let lite = ModelFiles.at(directory: base, profile: .lite) else {
            throw XCTSkip("Run scripts/fetch-deps.sh --with-lite")
        }
        let standardKey = VoiceEngineCache.key(for: voiceSample, mode: .isolation)
        XCTAssertNotEqual(standardKey, VoiceEngineCache.key(for: voiceSample, selection: lite.selection, mode: .isolation))
        XCTAssertNotEqual(standardKey, VoiceEngineCache.key(for: voiceSample, mode: .verification))
        try warmUp()
        models = lite
        try checkHandsFreeRecovery()
        XCTAssertNil(VoiceEngineCache.shared.cached(key: standardKey))
    }

    private func checkHandsFreeRecovery() throws {
        try warmUp(mode: .verified)
        let harness = Harness(models: models, voiceSample: voiceSample, verifySpeaker: true, handsFree: true)
        defer { harness.stop() }
        let phrase = Array(speech.prefix(4 * Self.rate))
        let silence = [Float](repeating: 0, count: 3 * Self.rate)
        harness.capture = true
        _ = harness.run(input: phrase + silence + phrase + silence, seconds: 14)
        let stats = harness.processor.currentStats()
        XCTAssertNil(stats.modelError)
        XCTAssertFalse(stats.voiceFallback)
        XCTAssertEqual(stats.backlogDrops, 0)
        let middle = 7 * Self.rate
        func activeFrames(_ signal: ArraySlice<Float>) -> Int {
            var count = 0
            for offset in stride(from: signal.startIndex, through: signal.endIndex - Self.tick, by: Self.tick) {
                let energy = signal[offset..<offset + Self.tick].reduce(Float.zero) { $0 + $1 * $1 }
                if energy >= Float(Self.tick) * 0.000025 { count += 1 }
            }
            return count
        }
        let first = activeFrames(harness.captured.prefix(middle))
        let second = activeFrames(harness.captured.dropFirst(middle))
        XCTAssertGreaterThan(first, 100)
        XCTAssertGreaterThanOrEqual(second, first - 30)
    }

    func testVerifiedModeMutesWhenVoiceModelFallsBehind() throws {
        try warmUp(mode: .verified)
        let harness = Harness(models: models, voiceSample: voiceSample, verifySpeaker: true)
        defer { harness.stop() }
        harness.processor.setExtraVoiceDelayForTesting(0.12)
        _ = harness.run(input: speech, seconds: 6)
        XCTAssertTrue(harness.processor.currentStats().voiceFallback)
        harness.capture = true
        _ = harness.run(input: speech, seconds: 2)
        XCTAssertGreaterThan(harness.captured.count, Self.rate)
        XCTAssertTrue(harness.captured.allSatisfy { $0 == 0 })
    }

    /// A busy spell that ends: the fallback retries by itself, no toggling.
    func testFallbackRetriesAutomatically() throws {
        try warmUp()   // other tests replace the cached engine; don't time a cold load
        let h = Harness(models: models, voiceSample: voiceSample)
        h.processor.setFallbackRetryForTesting(2)
        h.processor.setExtraVoiceDelayForTesting(0.12)
        _ = h.run(input: speech, seconds: 8)
        XCTAssertTrue(h.processor.currentStats().voiceFallback, "slow voice model was never paused")
        h.processor.setExtraVoiceDelayForTesting(0)
        let before = h.processor.currentStats().voiceChunks
        let r = h.run(input: speech, seconds: 5)
        let stats = h.processor.currentStats()
        h.stop()
        print("auto retry: \(r), \(Self.describe(stats))")
        XCTAssertFalse(stats.voiceFallback, "did not retry by itself")
        XCTAssertTrue(stats.voiceActive)
        XCTAssertGreaterThan(stats.voiceChunks, before + 10, "voice model did not run again")
    }

    /// Loads the voice model for `voiceSample` into the shared cache and waits.
    private func warmUp(mode: VoiceMode = .isolation) throws {
        let key = VoiceEngineCache.key(for: voiceSample, selection: models.selection, mode: mode)
        VoiceEngineCache.shared.preload(sample: voiceSample, models: models, mode: mode)
        let deadline = Date().addingTimeInterval(30)
        while VoiceEngineCache.shared.cached(key: key) == nil, Date() < deadline { usleep(50_000) }
        XCTAssertNotNil(VoiceEngineCache.shared.cached(key: key), "preload did not finish")
    }

    static func describe(_ s: Processor.Stats) -> String {
        String(format: "load %.2f, fallback %@, active %@, voice chunks %d, worst call noise %.0f ms voice %.0f ms, voice threads %d",
               s.load, "\(s.voiceFallback)", "\(s.voiceActive)", s.voiceChunks,
               s.worstNoiseCall * 1000, s.worstVoiceCall * 1000, Processor.voiceModelThreads())
    }

    // MARK: - Helpers

    struct Result: CustomStringConvertible {
        /// Seconds since the run started.
        var underrunTimes: [Double] = []
        var firstAudio: Double?
        var voiceActiveAt: Double?
        var maxLateMs = 0.0
        /// Samples delivered per 10 ms tick.
        var delivered: [Int] = []

        func underruns(from t: Double) -> Int { underrunTimes.filter { $0 >= t }.count }

        func silentFraction(from t: Double) -> Double {
            let slice = delivered.dropFirst(Int(t * 100))
            guard !slice.isEmpty else { return 0 }
            let missing = slice.reduce(0) { $0 + (RealtimeTests.tick - $1) }
            return Double(missing) / Double(slice.count * RealtimeTests.tick)
        }

        var description: String {
            "underruns at \(underrunTimes.map { String(format: "%.2f", $0) }), first audio "
                + "\(firstAudio.map { String(format: "%.2fs", $0) } ?? "never"), voice from "
                + "\(voiceActiveAt.map { String(format: "%.2fs", $0) } ?? "never"), harness max late "
                + String(format: "%.0f ms", maxLateMs)
        }
    }

    final class Harness {
        let io = vi_io_create(65536, 65536, 8192)!
        let processor: Processor
        var options = ProcessingOptions(enabled: true, removeNoise: true, extractVoice: true, chunkMs: 40)
        /// Output samples, when `capture` is on.
        var capture = false
        var captured: [Float] = []
        private var position = 0
        private let inputTick: Int

        init(models: ModelFiles, voiceSample: [Float], inputRate: Int = RealtimeTests.rate,
             verifySpeaker: Bool = false, handsFree: Bool = false) {
            inputTick = inputRate / 100
            processor = Processor(io: io, inputRate: Double(inputRate), models: models, handsFree: handsFree)
            options.verifySpeaker = verifySpeaker
            processor.update(options: options)
            processor.update(voiceSample: voiceSample)
            processor.start()
        }

        func stop() {
            processor.stop()
            vi_io_destroy(io)
        }

        /// Plays `input` (looped) through the chain in real time. Optionally the
        /// mic stalls for `stallFor` seconds and then delivers it all at once.
        func run(input: [Float], seconds: Double, stallInputAt: Double? = nil, stallFor: Double = 0) -> Result {
            let tick = RealtimeTests.tick
            let ticks = Int(seconds * 100)
            let stallStart = stallInputAt.map { Int($0 * 100) } ?? Int.max
            let stallEnd = stallStart == Int.max ? Int.max : stallStart + Int(stallFor * 100)
            var queued: [Float] = []
            var out = [Float](repeating: 0, count: tick)
            var result = Result()
            let wakeup = Unmanaged<DispatchSemaphore>.fromOpaque(io.pointee.wakeup).takeUnretainedValue()

            let start = DispatchTime.now().uptimeNanoseconds
            for t in 0..<ticks {
                let lateMs = Double(Int64(DispatchTime.now().uptimeNanoseconds) - Int64(start + UInt64(t) * 10_000_000)) / 1e6
                result.maxLateMs = max(result.maxLateMs, lateMs)
                for i in 0..<inputTick {
                    queued.append(input[(position + i) % input.count])
                }
                position += inputTick
                if t < stallStart || t >= stallEnd {
                    _ = queued.withUnsafeBufferPointer { vi_ring_write(io.pointee.in_ring, $0.baseAddress, $0.count) }
                    queued.removeAll(keepingCapacity: true)
                    wakeup.signal()
                }

                let before = io.pointee.underruns
                let got = out.withUnsafeMutableBufferPointer { vi_io_pull_output(io, $0.baseAddress, tick) }
                let now = Double(t) / 100
                if io.pointee.underruns != before { result.underrunTimes.append(now) }
                if got > 0, result.firstAudio == nil { result.firstAudio = now }
                if capture { captured += out[0..<got] }
                result.delivered.append(got)
                if result.voiceActiveAt == nil, t % 5 == 0, processor.currentStats().voiceActive {
                    result.voiceActiveAt = now
                }

                let deadline = start + UInt64(t + 1) * 10_000_000
                let after = DispatchTime.now().uptimeNanoseconds
                if deadline > after { usleep(UInt32((deadline - after) / 1000)) }
            }
            return result
        }
    }

    private static var cachedFixture: [Float]?

    static func fixture() throws -> [Float] {
        if let cachedFixture { return cachedFixture }
        let samples = try say("""
            Hi everyone, thanks for joining. Before we start, I want to go over the plan for this week. \
            We have a few new features to ship and some bugs to fix. \
            The weather has been great lately, so maybe we can take the next meeting outside. \
            If anything is unclear, just stop me and ask. Here are the numbers from last quarter.
            """)
        cachedFixture = samples
        return samples
    }

    /// Synthesizes speech with the built-in `say` command, as 48 kHz mono float.
    static func say(_ text: String) throws -> [Float] {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("vi-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/say")
        p.arguments = ["-o", url.path, "--file-format=WAVE", "--data-format=LEF32@\(rate)", text]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        try p.run()
        if exited.wait(timeout: .now() + 60) == .timedOut {
            p.terminate()
            XCTFail("`say` did not finish within 60 s")
            throw XCTSkip("no speech fixture")
        }
        guard p.terminationStatus == 0 else { throw XCTSkip("`say` failed (\(p.terminationStatus))") }

        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buf)
        XCTAssertEqual(file.processingFormat.sampleRate, Double(rate))
        return Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
    }
}
