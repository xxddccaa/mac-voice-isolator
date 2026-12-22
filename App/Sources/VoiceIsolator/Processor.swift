import CAudioIO
import Darwin
import Foundation

/// What the processing threads should do. Copied under a lock by each thread.
struct ProcessingOptions: Equatable {
    var enabled = true          // false = plain pass-through
    var removeNoise = true
    var extractVoice = false
    var chunkMs = 40
    var outputGainDB: Float = 0
    var verifySpeaker = false
    var verificationThreshold: Float = 0.35
    var verificationGateMode: VoiceGateMode = .smooth

    var voiceMode: VoiceMode { VoiceMode(extract: extractVoice, verify: verifySpeaker) }
}

/// Model files shipped inside the app bundle.
struct ModelFiles {
    let selection: ModelSelection
    let noise: URL
    let voxEnroll: URL
    let voxChunk: URL
    let speaker: URL

    static func inBundle(profile: ModelProfile = .standard) -> ModelFiles? {
        guard let base = Bundle.main.resourceURL?.appendingPathComponent("Models") else { return nil }
        return at(directory: base, profile: profile)
    }

    static func at(directory base: URL, profile: ModelProfile = .standard) -> ModelFiles? {
        let files: ModelFiles
        switch profile {
        case .standard:
            files = ModelFiles(selection: ModelSelection(profile),
                noise: base.appendingPathComponent("dpdfnet2_48khz_hr.onnx"),
                voxEnroll: base.appendingPathComponent("voxlock/enroll.onnx"),
                voxChunk: base.appendingPathComponent("voxlock/chunk_int8.onnx"),
                speaker: base.appendingPathComponent("speaker-campplus.onnx"))
        case .lite:
            let folder = base.appendingPathComponent("lite")
            files = ModelFiles(selection: ModelSelection(profile),
                noise: folder.appendingPathComponent("gtcrn_simple.onnx"),
                voxEnroll: folder.appendingPathComponent("enroll_fp16.onnx"),
                voxChunk: folder.appendingPathComponent("chunk_q8_mask.onnx"),
                speaker: folder.appendingPathComponent("campplus_zh_en_fp16.onnx"))
            guard files.hasSpeakerModel else { return nil }
        }
        guard [files.noise, files.voxEnroll, files.voxChunk].allSatisfy({
            FileManager.default.isReadableFile(atPath: $0.path)
        }) else { return nil }
        return files
    }

    static func select(_ selection: ModelSelection, standard: ModelFiles?, lite: ModelFiles?) -> ModelFiles? {
        func files(_ profile: ModelProfile) -> ModelFiles? { profile == .lite ? lite : standard }
        guard let noise = files(selection.noise), let voice = files(selection.extraction),
              let verification = files(selection.verification) else { return nil }
        return ModelFiles(selection: selection, noise: noise.noise, voxEnroll: voice.voxEnroll,
                          voxChunk: voice.voxChunk, speaker: verification.speaker)
    }

    var hasSpeakerModel: Bool { FileManager.default.isReadableFile(atPath: speaker.path) }
}

/// Each ring has exactly one writer and one reader. The voice thread is the
/// only writer of the out ring, also while "Only my voice" is off.
final class Processor {
    static let rate = 48000

    /// VoxLock has a large fixed cost per call, so it gets bigger chunks than
    /// DPDFNet. Measured on an M2 Max, 1 thread: 40 ms chunks need 1.4 s of
    /// work per second of audio (the cause of calls cutting out), 80 ms chunks
    /// with 3 threads about 0.6 s.
    static let minVoiceChunkMs = 80
    static let minVerificationChunkMs = 40

    /// "Only my voice" is paused when the voice model needs more time than real
    /// time over this many chunks in a row (~1 s of audio): the Mac can't run
    /// it, and keeping it on would make the call cut in and out. A whole window
    /// rather than single calls, because single calls spike to ~2x on a Mac
    /// that keeps up fine on average; and at least half the window's calls must
    /// be slow on their own, so one stall (the thread descheduled for a second)
    /// is not taken for a slow Mac. Its stale backlog is dropped instead.
    static let voiceSpeedWindowChunks = 12

    /// After a speed fallback, "Only my voice" tries again by itself after
    /// this long, doubling (up to `fallbackRetryMaxSeconds`) each time it falls
    /// back again, so a busy spell does not switch it off for the whole call.
    /// Each retry on a Mac that really can't run it costs about a second of
    /// late audio before it falls back again: 30, 60, 120 s waits, then at
    /// most one such glitch per 5 minutes of call. The wait resets once the
    /// model has run fine for `fallbackRetryResetSeconds`.
    static let fallbackRetrySeconds = 30.0
    static let fallbackRetryMaxSeconds = 300.0
    static let fallbackRetryResetSeconds = 120.0

    /// Most the noise model may cut while the user talks, in dB below the raw
    /// mic. Uncapped, it ducks speech by 45-60 dB while it overlaps impulsive
    /// noise (table hits), which sounds like the voice dropping out. The cap
    /// mixes back the raw signal at 10^(-limit/20), gated to speech (see
    /// `DelayedDryMix`): noise in pauses and on its own is still removed fully.
    static let noiseAttenuationLimitDB: Float = 20
    static var noiseDryGain: Float { powf(10, -noiseAttenuationLimitDB / 20) }

    /// Queued audio above this is stale (an upstream hiccup or a slow stretch)
    /// and is dropped so the call hears live audio instead of a growing delay.
    static let voiceBacklogLimitSeconds = 0.5

    struct Stats {
        var load: Double = 0         // processing time / audio time, busiest thread
        var modelError: String?
        /// True when "Only my voice" was paused because it can't keep up.
        var voiceFallback = false
        /// Slowest single model call so far, in seconds (diagnostics).
        var worstNoiseCall = 0.0
        var worstVoiceCall = 0.0
        /// Chunks the voice model has processed, and whether it is in use now.
        var voiceChunks = 0
        /// Times the voice stage threw away a stale backlog.
        var backlogDrops = 0
        var voiceActive = false
        var speakerScore: Float?
        var speakerAccepted = false
        var hasQueuedSpeech = false
    }

    private let io: UnsafeMutablePointer<vi_io>
    private let inputRate: Double
    private let handsFree: Bool
    private let models: ModelFiles?
    private let voiceRing: OpaquePointer
    private let voiceWakeup = DispatchSemaphore(value: 0)

    private let lock = NSLock()
    private var options = ProcessingOptions()
    private var optionsVersion = 0
    private var voiceSample: [Float]?    // 48 kHz
    private var voiceSampleVersion = 0
    /// Bumped each time "Only my voice" is switched on: a fresh attempt after
    /// a fallback or a failed load, even if the voice thread missed the off.
    private var voiceRetryVersion = 0
    private var extraVoiceDelay: TimeInterval = 0
    private var voiceSampleKey: VoiceEngineCache.Key?
    private var fallbackRetrySeconds = Processor.fallbackRetrySeconds
    /// Voice model built off the voice thread: (sample version, model or nil).
    private var preparedVoice: (version: Int, engine: VoiceEngine?)?
    private var running = false
    private var threads: [Thread] = []
    private let done = DispatchSemaphore(value: 0)

    private var noiseLoad = 0.0
    private var voiceLoad = 0.0
    private var noiseError: String?
    private var voiceError: String?
    private var voiceFallback = false
    private var worstNoiseCall = 0.0
    private var worstVoiceCall = 0.0
    private var voiceChunks = 0
    private var backlogDrops = 0
    private var voiceActiveNow = false
    private var speakerScore: Float?
    private var speakerAccepted = false
    private var framesAfterSpeech: Int?

    // Enrollment capture.
    private var captureTarget = 0
    private var captureBuffer: [Float] = []
    private var captureCompletion: (([Float]) -> Void)?
    private var captureProgress: ((Double) -> Void)?

    init(io: UnsafeMutablePointer<vi_io>, inputRate: Double, models: ModelFiles?, handsFree: Bool = false) {
        self.io = io
        self.inputRate = inputRate
        self.handsFree = handsFree
        self.models = models
        // ~2.7 s; the backlog limit trips long before it fills.
        voiceRing = vi_ring_create(Self.rate * 2)!
    }

    deinit {
        stop()
        vi_ring_destroy(voiceRing)
    }

    func update(options newValue: ProcessingOptions) {
        lock.lock()
        if newValue != options {
            if newValue.voiceMode != options.voiceMode {
                voiceSampleVersion += 1
                voiceRetryVersion += 1
                voiceSampleKey?.mode = newValue.voiceMode
            }
            options = newValue
            optionsVersion += 1
        }
        lock.unlock()
    }

    func update(voiceSample: [Float]?) {
        let key = voiceSample.map { VoiceEngineCache.key(for: $0, selection: models?.selection ?? ModelSelection(.standard)) }
        lock.lock()
        self.voiceSample = voiceSample
        voiceSampleKey = key
        voiceSampleKey?.mode = options.voiceMode
        voiceSampleVersion += 1
        voiceRetryVersion += 1  // a new sample is a fresh try: clear a speed fallback
        lock.unlock()
    }

    /// Tests only: extra time added to every voice model call, to simulate a
    /// Mac that is too slow for it.
    func setExtraVoiceDelayForTesting(_ seconds: TimeInterval) {
        lock.lock()
        extraVoiceDelay = seconds
        lock.unlock()
    }

    /// Tests only: the first wait before an automatic retry after a fallback.
    func setFallbackRetryForTesting(_ seconds: TimeInterval) {
        lock.lock()
        fallbackRetrySeconds = seconds
        lock.unlock()
    }

    func currentStats() -> Stats {
        lock.lock()
        defer { lock.unlock() }
        return Stats(load: max(noiseLoad, voiceLoad),
                     modelError: noiseError ?? voiceError,
                     voiceFallback: voiceFallback,
                     worstNoiseCall: worstNoiseCall,
                     worstVoiceCall: worstVoiceCall,
                     voiceChunks: voiceChunks,
                     backlogDrops: backlogDrops,
                     voiceActive: voiceActiveNow, speakerScore: speakerScore, speakerAccepted: speakerAccepted,
                     hasQueuedSpeech: framesAfterSpeech.map { vi_ring_available(io.pointee.out_ring) > $0 } ?? false)
    }

    /// Records `seconds` of the (noise-reduced) mic signal for voice enrollment.
    func capture(seconds: Double, progress: @escaping (Double) -> Void, completion: @escaping ([Float]) -> Void) {
        lock.lock()
        captureTarget = Int(seconds * Double(Self.rate))
        captureBuffer = []
        captureBuffer.reserveCapacity(captureTarget)
        captureProgress = progress
        captureCompletion = completion
        lock.unlock()
    }

    func cancelCapture() {
        lock.lock()
        captureTarget = 0
        captureBuffer = []
        captureCompletion = nil
        captureProgress = nil
        lock.unlock()
    }

    func finishCaptureEarly() {
        lock.lock()
        let finished: ([Float], ([Float]) -> Void)?
        if captureTarget > 0, let completion = captureCompletion {
            finished = (captureBuffer, completion)
        } else {
            finished = nil
        }
        captureTarget = 0
        captureBuffer = []
        captureCompletion = nil
        captureProgress = nil
        lock.unlock()
        if let finished {
            DispatchQueue.main.async { finished.1(finished.0) }
        }
    }

    func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lock.unlock()
        vi_ring_clear(voiceRing)

        // Strong captures: the threads must always signal `done`, so stop()
        // can never wait for a thread that never ran.
        let noise = Thread { self.runNoiseStage() }
        noise.name = "VoiceIsolator.Noise"
        let voice = Thread { self.runVoiceStage() }
        voice.name = "VoiceIsolator.Voice"
        threads = [noise, voice]
        for t in threads {
            t.qualityOfService = .userInteractive
            t.stackSize = 4 << 20
            t.start()
        }
    }

    func stop() {
        lock.lock()
        let wasRunning = running
        running = false
        lock.unlock()
        if wasRunning {
            voiceWakeup.signal()
            for _ in threads { done.wait() }
        }
        threads = []
    }

    // MARK: - Noise thread: mic ring -> voice ring

    private func runNoiseStage() {
        defer { done.signal() }

        let inResampler: StreamResampler? =
            inputRate == Double(Self.rate) ? nil : StreamResampler(from: inputRate, to: Double(Self.rate))
        var noise: NoiseStage?
        var inputStandby = VoiceStandby()
        var opts = ProcessingOptions()
        var seenOptions = -1

        let readCapacity = 16384
        var readBuffer = [Float](repeating: 0, count: readCapacity)
        var pending: [Float] = []
        pending.reserveCapacity(Self.rate)
        var loadEMA = 0.0
        var worst = 0.0

        while true {
            lock.lock()
            let keepGoing = running
            let o = options
            let ov = optionsVersion
            lock.unlock()
            if !keepGoing { break }

            if ov != seenOptions {
                var error: String?
                if o.enabled, o.removeNoise, noise == nil {
                    noise = models.flatMap(NoiseStage.init(models:))
                    if noise == nil {
                        error = "Noise model could not be loaded."
                    }
                }
                if o.removeNoise != opts.removeNoise {
                    noise?.reset()
                    inputStandby = VoiceStandby()
                }
                opts = o
                seenOptions = ov
                lock.lock()
                noiseError = error
                lock.unlock()
            }

            _ = vi_io_wait(io, 20)

            let n = vi_ring_read(io.pointee.in_ring, &readBuffer, readCapacity)
            if n == 0 { continue }

            let raw = Array(readBuffer[0..<n])
            if let inResampler {
                pending.append(contentsOf: inResampler.process(raw))
            } else {
                pending.append(contentsOf: raw)
            }

            let chunk = opts.chunkMs * Self.rate / 1000
            var consumed = 0
            while pending.count - consumed >= chunk {
                var out = Array(pending[consumed..<consumed + chunk])
                consumed += chunk

                let started = DispatchTime.now().uptimeNanoseconds
                if opts.enabled, opts.removeNoise {
                    if let noise {
                        if handsFree, case .wake(let preRoll) = inputStandby.step(out) {
                            noise.reset()
                            _ = noise.process(preRoll)
                        }
                        out = noise.process(out)
                    } else if opts.verifySpeaker {
                        out = [Float](repeating: 0, count: chunk)
                    }
                }
                for index in out.indices {
                    let value = out[index]
                    out[index] = value.isFinite ? min(1, max(-1, value)) : 0
                }
                // Enrollment records exactly what the voice model will hear.
                feedCapture(out)
                if !out.isEmpty {
                    _ = out.withUnsafeBufferPointer { vi_ring_write(voiceRing, $0.baseAddress, $0.count) }
                    voiceWakeup.signal()
                }
                let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                loadEMA = loadEMA * 0.9 + elapsed / (Double(chunk) / Double(Self.rate)) * 0.1
                worst = max(worst, elapsed)
            }
            pending.removeFirst(consumed)

            lock.lock()
            worstNoiseCall = worst
            noiseLoad = loadEMA
            lock.unlock()
        }
    }

    // MARK: - Voice thread: voice ring -> out ring

    final class VoiceEngine {
        enum Source {
            case extractor(StreamingDenoiser)
            case microphone(StreamResampler)
        }

        let source: Source
        let upsampler: StreamResampler
        let verifier: SpeakerVerifier?

        init(source: Source, upsampler: StreamResampler, verifier: SpeakerVerifier?) {
            self.source = source
            self.upsampler = upsampler
            self.verifier = verifier
        }

        func process(_ samples: [Float]) -> [Float] {
            switch source {
            case .extractor(let model): return model.process(samples, sampleRate: Processor.rate)
            case .microphone(let converter): return converter.process(samples)
            }
        }

        func reset() {
            switch source {
            case .extractor(let model): model.reset()
            case .microphone(let converter): converter.reset()
            }
            upsampler.reset()
        }
    }

    /// Gets VoxLock for one voice sample from the shared cache, loading it
    /// there if needed (slow: model load, enrollment and warm-up, on a
    /// background queue) while the voice thread keeps passing audio through.
    private func prepareVoice(sample: [Float], key: VoiceEngineCache.Key, version: Int) {
        VoiceEngineCache.shared.load(key: key, sample: sample, models: models) { [weak self] engine in
            guard let self else { return }
            self.lock.lock()
            // Never let an older sample's result replace a newer one.
            if (self.preparedVoice?.version ?? Int.min) <= version {
                self.preparedVoice = (version, engine)
            }
            self.lock.unlock()
        }
    }

    /// Loads one VoxLock engine for a voice sample (slow; call off the audio
    /// threads). Nil when the model can't be loaded or the sample is refused.
    static func loadVoiceEngine(sample: [Float], models: ModelFiles?, mode: VoiceMode = .verified) -> VoiceEngine? {
        guard let models, mode.needsSample, let up = StreamResampler(from: 16000, to: Double(rate)) else { return nil }
        let source: VoiceEngine.Source
        if mode.extracts {
            guard let model = StreamingDenoiser.voiceIsolator(enrollModel: models.voxEnroll, chunkModel: models.voxChunk,
                                                             threads: voiceModelThreads()),
                  model.modelSampleRate == 16000, model.setVoiceSample(sample, sampleRate: rate) else { return nil }
            let silence = [Float](repeating: 0, count: minVoiceChunkMs * rate / 1000)
            for _ in 0..<4 { _ = model.process(silence, sampleRate: rate) }
            source = .extractor(model)
        } else {
            guard let down = StreamResampler(from: Double(rate), to: 16000) else { return nil }
            source = .microphone(down)
        }
        let verifier = mode.verifies ? SpeakerVerifier(model: models.speaker, sample: sample) : nil
        guard !mode.verifies || verifier != nil else { return nil }
        let engine = VoiceEngine(source: source, upsampler: up, verifier: verifier)
        engine.reset()
        return engine
    }

    private func runVoiceStage() {
        let verification = VoiceVerificationStage(wake: voiceWakeup)
        var activity = VerifiedSpeech()
        var standby = VoiceStandby()
        defer {
            verification.reset()
            done.signal()
        }

        var engine: VoiceEngine?
        var engineVersion = -1      // voice sample version `engine` was built for
        var requestedVersion = -1   // version being prepared or already failed
        var failedVersion = -1      // version whose model could not be loaded
        var fallback = false
        var retryAt = DispatchTime.distantFuture   // automatic retry after a fallback
        var retryDoublings = 0                       // fallbacks since the wait reset
        var activeSince: DispatchTime?
        var seenRetry = -1
        var pacedChunk = -1
        var wasActive = false
        var activeThreshold: Float?
        var activeGateMode: VoiceGateMode?
        var recentWork: [Double] = []   // seconds per chunk, newest last

        let readCapacity = 16384
        var readBuffer = [Float](repeating: 0, count: readCapacity)
        var pending: [Float] = []
        pending.reserveCapacity(Self.rate)
        var loadEMA = 0.0
        var worst = 0.0

        func deliverVerified(_ engine: VoiceEngine, wait: Bool) {
            guard let result = verification.take(wait: wait) else { return }
            let samples = result.samples48k ?? engine.upsampler.process(result.samples)
            guard !samples.isEmpty else { return }
            lock.lock()
            defer { lock.unlock() }
            guard running, engineVersion == voiceSampleVersion, options.enabled, options.verifySpeaker,
                  options.verificationThreshold == activeThreshold,
                  options.verificationGateMode == activeGateMode else { return }
            speakerScore = result.score
            speakerAccepted = result.isOpen
            let written = write(samples, gainDB: options.outputGainDB)
            if handsFree && written > 0 {
                if !result.samples.isEmpty && activity.detected(result.samples) {
                    framesAfterSpeech = 0
                } else {
                    framesAfterSpeech? += written
                }
            }
        }

        while true {
            lock.lock()
            let keepGoing = running
            let opts = options
            let vs = voiceSample
            let vkey = voiceSampleKey
            let vv = voiceSampleVersion
            let retry = voiceRetryVersion
            let extraDelay = extraVoiceDelay
            let firstRetryWait = fallbackRetrySeconds
            let prepared = preparedVoice
            if prepared != nil { preparedVoice = nil }
            lock.unlock()
            if !keepGoing { break }

            let wanted = opts.enabled && opts.voiceMode.needsSample && vs != nil

            let now = DispatchTime.now()
            if retry != seenRetry {
                seenRetry = retry
                fallback = false
                retryDoublings = 0
                if failedVersion == requestedVersion { requestedVersion = -1 }  // retry a failed load
            }
            if let prepared, prepared.version == vv, prepared.version != engineVersion {
                if let e = prepared.engine {
                    engine = e
                    engineVersion = prepared.version
                    wasActive = false
                } else {
                    failedVersion = prepared.version
                }
                lock.lock()
                voiceError = prepared.engine == nil ? (opts.verifySpeaker ? "人声模型不可用，已静音。请检查模型或重新录入声音。" : "人声提取不可用，当前不筛选说话人。") : nil
                lock.unlock()
            }
            if wanted, vv != engineVersion, let vkey,
               let cached = VoiceEngineCache.shared.cached(key: vkey) {
                // Already loaded (an earlier call, or preloaded at launch):
                // start in voice mode right away, before any audio is written.
                engine = cached
                engineVersion = vv
                wasActive = false
                lock.lock()
                voiceError = nil
                lock.unlock()
            } else if wanted, vv != engineVersion, vv != requestedVersion, let vs, let vkey {
                requestedVersion = vv
                prepareVoice(sample: vs, key: vkey, version: vv)
            }
            if vs == nil {
                // Voice sample deleted: the old voice must not be kept.
                engine = nil
                engineVersion = -1
            }

            if fallback && now >= retryAt {
                fallback = false   // try again; the speed check decides afresh
            }
            let voiceActive = wanted && engine != nil && engineVersion == vv && !fallback
            if voiceActive {
                if activeSince == nil { activeSince = now }
                if let since = activeSince,
                   Double(now.uptimeNanoseconds - since.uptimeNanoseconds) / 1e9 > Self.fallbackRetryResetSeconds {
                    retryDoublings = 0
                }
            } else {
                activeSince = nil
            }
            let threshold = opts.verifySpeaker ? opts.verificationThreshold : nil
            let gateMode = opts.verifySpeaker ? opts.verificationGateMode : nil
            let resetVoice = voiceActive != wasActive || activeThreshold != threshold || activeGateMode != gateMode
            if resetVoice {
                verification.reset(mode: opts.verificationGateMode)
                activity = VerifiedSpeech()
                standby = VoiceStandby()
                activeThreshold = threshold
                activeGateMode = gateMode
                if voiceActive { engine?.reset() }
                recentWork.removeAll()
            }
            wasActive = voiceActive

            let minimum = opts.extractVoice ? Self.minVoiceChunkMs : Self.minVerificationChunkMs
            let chunk = (voiceActive ? max(opts.chunkMs, minimum) : opts.chunkMs) * Self.rate / 1000
            if chunk != pacedChunk {
                applyPacing(chunkSamples: chunk)
                pacedChunk = chunk
            }
            lock.lock()
            voiceFallback = fallback
            voiceActiveNow = voiceActive
            if resetVoice || !voiceActive || !opts.verifySpeaker {
                speakerScore = nil
                speakerAccepted = false
                framesAfterSpeech = nil
            }
            lock.unlock()

            _ = voiceWakeup.wait(timeout: .now() + .milliseconds(20))

            // Stale backlog: keep only the newest chunk. Counted over the ring
            // too: one read takes at most `readCapacity`, so `pending` alone
            // never reaches the limit and the backlog would sit in the ring.
            let queued = vi_ring_available(voiceRing)
            if Double(queued + pending.count) / Double(Self.rate) > Self.voiceBacklogLimitSeconds {
                pending.removeAll(keepingCapacity: true)
                if opts.verifySpeaker {
                    verification.reset(mode: opts.verificationGateMode)
                    activity = VerifiedSpeech()
                    standby = VoiceStandby()
                    engine?.reset()
                }
                _ = vi_ring_discard(voiceRing, queued - min(queued, chunk))
                lock.lock()
                backlogDrops += 1
                speakerScore = nil
                speakerAccepted = false
                framesAfterSpeech = nil
                lock.unlock()
            }

            if voiceActive, opts.verifySpeaker, let engine {
                deliverVerified(engine, wait: false)
            }
            let n = vi_ring_read(voiceRing, &readBuffer, readCapacity)
            if n > 0 { pending.append(contentsOf: readBuffer[0..<n]) }
            if pending.isEmpty { continue }

            if voiceActive, let engine {
                var consumed = 0
                var processed = 0
                while pending.count - consumed >= chunk {
                    let block = Array(pending[consumed..<consumed + chunk])
                    consumed += chunk
                    let started = DispatchTime.now().uptimeNanoseconds
                    if handsFree && opts.verifySpeaker {
                        switch standby.step(block) {
                        case .suspend:
                            deliverVerified(engine, wait: true)
                            verification.reset(mode: opts.verificationGateMode)
                            activity = VerifiedSpeech()
                            engine.reset()
                            recentWork.removeAll()
                            fallthrough
                        case .sleep:
                            lock.lock()
                            speakerScore = nil
                            speakerAccepted = false
                            let written = write([Float](repeating: 0, count: chunk), gainDB: 0)
                            framesAfterSpeech? += written
                            lock.unlock()
                            loadEMA *= 0.9
                            continue
                        case .wake(let preRoll):
                            _ = engine.process(preRoll)
                        case .process:
                            break
                        }
                    }
                    let speech = engine.process(block)
                    if extraDelay > 0 { Thread.sleep(forTimeInterval: extraDelay) }
                    if opts.verifySpeaker {
                        deliverVerified(engine, wait: true)
                        let fullBand = opts.extractVoice ? nil : block
                        verification.submit(speech, audio48k: fullBand, threshold: opts.verificationThreshold,
                                            mode: opts.verificationGateMode) { [verifier = engine.verifier] in
                            verifier?.score($0)
                        }
                    } else {
                        write(engine.upsampler.process(speech), gainDB: opts.outputGainDB)
                    }
                    let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1e9
                    loadEMA = loadEMA * 0.9 + elapsed / (Double(chunk) / Double(Self.rate)) * 0.1
                    worst = max(worst, elapsed)
                    processed += 1
                    recentWork.append(elapsed)
                    if recentWork.count > Self.voiceSpeedWindowChunks { recentWork.removeFirst() }
                }
                pending.removeFirst(consumed)
                lock.lock()
                voiceChunks += processed
                lock.unlock()

                let audio = Double(Self.voiceSpeedWindowChunks * chunk) / Double(Self.rate)
                let chunkSeconds = Double(chunk) / Double(Self.rate)
                if recentWork.count == Self.voiceSpeedWindowChunks, recentWork.reduce(0, +) > audio,
                   recentWork.filter({ $0 > chunkSeconds }).count * 2 >= recentWork.count {
                    fallback = true
                    let wait = min(firstRetryWait * pow(2, Double(retryDoublings)), Self.fallbackRetryMaxSeconds)
                    retryAt = .now() + wait
                    retryDoublings = min(retryDoublings + 1, 16)
                    lock.lock()
                    voiceFallback = true
                    lock.unlock()
                }
            } else {
                let output = opts.verifySpeaker ? [Float](repeating: 0, count: pending.count) : pending
                write(output, gainDB: opts.enabled ? opts.outputGainDB : 0)
                pending.removeAll(keepingCapacity: true)
                loadEMA *= 0.9
            }

            lock.lock()
            worstVoiceCall = worst
            voiceLoad = loadEMA
            lock.unlock()
        }
    }

    @discardableResult
    private func write(_ samples: [Float], gainDB: Float) -> Int {
        guard !samples.isEmpty else { return 0 }
        // Soft-limit instead of hard clipping so high gain never flat-tops peaks.
        let out = StageAuditionPipeline.applyGain(samples, gainDB: gainDB)
        return out.withUnsafeBufferPointer { vi_ring_write(io.pointee.out_ring, $0.baseAddress, $0.count) }
    }

    /// Output cushion sized to the blocks that arrive in the out ring, plus
    /// one spare chunk for model calls that take longer than the audio they
    /// process. Measured on an M2 Max: DPDFNet on 40 ms chunks up to ~90 ms,
    /// VoxLock on 80 ms chunks up to ~150 ms. Without the spare chunk both
    /// modes ran dry now and then.
    private func applyPacing(chunkSamples chunk: Int) {
        let c = UInt32(chunk)
        let tenMs = UInt32(Self.rate / 100)
        let prime = c * 2 + tenMs
        let target = c * 3 + tenMs
        let maxSamples = handsFree ? tenMs * 380 : c * 3 + tenMs * 12
        // The output callback reads these while we write them. Order the
        // stores so it never sees target above max (vi_io_pull_output also
        // guards against that).
        if maxSamples >= io.pointee.max_samples {
            io.pointee.max_samples = maxSamples
            io.pointee.target_samples = target
            io.pointee.prime_samples = prime
        } else {
            io.pointee.prime_samples = prime
            io.pointee.target_samples = target
            io.pointee.max_samples = maxSamples
        }
    }

    /// Threads for the VoxLock model: up to 3, leaving two performance cores
    /// for the noise thread and the rest of the system. 4 threads were no
    /// faster on average and had twice the slow calls (worst 236 ms vs 157 ms).
    static func voiceModelThreads() -> Int {
        var cores: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("hw.perflevel0.physicalcpu", &cores, &size, nil, 0) != 0 || cores <= 0 {
            cores = Int32(ProcessInfo.processInfo.activeProcessorCount / 2)
        }
        return min(3, max(1, Int(cores) - 2))
    }

    private func feedCapture(_ samples: [Float]) {
        lock.lock()
        guard captureTarget > 0, !samples.isEmpty else {
            lock.unlock()
            return
        }
        let need = captureTarget - captureBuffer.count
        captureBuffer.append(contentsOf: samples.prefix(need))
        let progress = Double(captureBuffer.count) / Double(captureTarget)
        let progressHandler = captureProgress
        var finished: ([Float], ([Float]) -> Void)?
        if captureBuffer.count >= captureTarget, let completion = captureCompletion {
            finished = (captureBuffer, completion)
            captureTarget = 0
            captureBuffer = []
            captureCompletion = nil
            captureProgress = nil
        }
        lock.unlock()

        DispatchQueue.main.async {
            progressHandler?(min(1, progress))
            if let finished {
                finished.1(finished.0)
            }
        }
    }
}

/// Loaded VoxLock engines, shared by every `Processor` (there is a new one for
/// each call). Loading takes seconds and competes with the live audio, so it
/// happens once per voice sample, in-flight loads for the same sample are
/// shared, and the app preloads at launch so calls start in voice mode.
/// Keeps only the newest sample's engine. An engine is used by one voice
/// thread at a time: a Processor's threads have stopped before the next starts.
final class VoiceEngineCache {
    static let shared = VoiceEngineCache()

    struct Key: Hashable {
        let sampleHash: Int
        let selection: ModelSelection
        var mode: VoiceMode
    }

    private let lock = NSLock()
    private var current: (key: Key, engine: Processor.VoiceEngine)?
    private var waiting: [Key: [(Processor.VoiceEngine?) -> Void]] = [:]
    /// The sample asked for last: only its engine may be cached, so an older
    /// load finishing late can't replace it, and a deleted one is never kept.
    private var newestKey: Key?

    static func key(for sample: [Float], selection: ModelSelection = ModelSelection(.standard), mode: VoiceMode = .verified) -> Key {
        var hasher = Hasher()
        hasher.combine(sample.count)
        sample.withUnsafeBytes { hasher.combine(bytes: $0) }
        return Key(sampleHash: hasher.finalize(), selection: selection, mode: mode)
    }

    func cached(key: Key) -> Processor.VoiceEngine? {
        lock.lock()
        defer { lock.unlock() }
        return current?.key == key ? current?.engine : nil
    }

    /// Calls `completion` (on a background queue) with the engine for `key`,
    /// loading it unless it is cached or already loading. Nil if it failed.
    func load(key: Key, sample: [Float], models: ModelFiles?,
              completion: @escaping (Processor.VoiceEngine?) -> Void) {
        lock.lock()
        newestKey = key
        if let current, current.key == key {
            let engine = current.engine
            lock.unlock()
            DispatchQueue.global(qos: .userInteractive).async { completion(engine) }
            return
        }
        if waiting[key] != nil {
            waiting[key]?.append(completion)
            lock.unlock()
            return
        }
        waiting[key] = [completion]
        lock.unlock()

        DispatchQueue.global(qos: .userInteractive).async { [self] in
            let engine = Processor.loadVoiceEngine(sample: sample, models: models, mode: key.mode)
            lock.lock()
            if let engine, key == newestKey { current = (key, engine) }
            let callbacks = waiting.removeValue(forKey: key) ?? []
            lock.unlock()
            callbacks.forEach { $0(engine) }
        }
    }

    /// Drops the cached engine (the voice sample was deleted) and keeps any
    /// load still running from caching its result.
    func clear() {
        lock.lock()
        current = nil
        newestKey = nil
        lock.unlock()
    }

    /// Starts loading so the next call can begin in voice mode.
    func preload(sample: [Float], models: ModelFiles?, mode: VoiceMode = .verified) {
        let key = Self.key(for: sample, selection: models?.selection ?? ModelSelection(.standard), mode: mode)
        load(key: key, sample: sample, models: models) { _ in }
    }
}
