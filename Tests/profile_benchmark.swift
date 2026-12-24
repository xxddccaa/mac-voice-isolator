import AVFoundation
import CAudioIO
import Foundation
import VoiceIsolatorCore

@main
struct ProfileBenchmark {
    static let rate = Processor.rate
    static let tick = rate / 100

    static func read(_ name: String, seconds: Int) throws -> [Float] {
        let folder = URL(fileURLWithPath: CommandLine.arguments[2])
        let file = try AVAudioFile(forReading: folder.appendingPathComponent(name + ".wav"))
        guard file.processingFormat.sampleRate == Double(rate), file.length >= seconds * rate,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))
        else { fatalError("Expected at least \(seconds) seconds at \(rate) Hz for \(name)") }
        try file.read(into: buffer)
        precondition(buffer.frameLength >= seconds * rate)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: seconds * rate))
    }

    static func checkSelections(standard: ModelFiles, lite: ModelFiles, reference: [Float]) {
        var keys = Set<VoiceEngineCache.Key>()
        for noise in [standard, lite] {
            for extraction in [standard, lite] {
                for verification in [standard, lite] {
                    var selection = noise.selection
                    selection.extraction = extraction.selection.extraction
                    selection.verification = verification.selection.verification
                    let files = ModelFiles.select(selection, standard: standard, lite: lite)!
                    precondition(files.noise == noise.noise && files.voxEnroll == extraction.voxEnroll)
                    precondition(files.voxChunk == extraction.voxChunk && files.speaker == verification.speaker)
                    for mode in VoiceMode.allCases {
                        let key = VoiceEngineCache.key(for: reference, selection: files.selection, mode: mode)
                        precondition(keys.insert(key).inserted)
                    }
                }
            }
        }
        precondition(keys.count == 32)
    }

    static func checkVerificationSilence(models: ModelFiles, sample: [Float]?) {
        VoiceEngineCache.shared.clear()
        let io = vi_io_create(65536, 65536, 8192)!
        defer { vi_io_destroy(io) }
        let processor = Processor(io: io, inputRate: Double(rate), models: models, handsFree: true)
        processor.update(options: ProcessingOptions(removeNoise: false, verifySpeaker: true))
        processor.update(voiceSample: sample)
        processor.start()
        let wake = Unmanaged<DispatchSemaphore>.fromOpaque(io.pointee.wakeup).takeUnretainedValue()
        let input = [Float](repeating: 0.25, count: rate / 5)
        var output = [Float](repeating: 1, count: input.count)
        for _ in 0..<3 {
            let written = input.withUnsafeBufferPointer { vi_ring_write(io.pointee.in_ring, $0.baseAddress, $0.count) }
            precondition(written == input.count)
            wake.signal()
            let deadline = DispatchTime.now() + 2
            while vi_ring_available(io.pointee.out_ring) < input.count && DispatchTime.now() < deadline { usleep(1000) }
            let count = output.withUnsafeMutableBufferPointer { vi_ring_read(io.pointee.out_ring, $0.baseAddress, $0.count) }
            precondition(count == input.count && output.allSatisfy { $0 == 0 })
        }
        if sample != nil {
            let timeout = DispatchTime.now() + 2
            while processor.currentStats().modelError == nil && DispatchTime.now() < timeout { usleep(1000) }
        }
        processor.stop()
        let stats = processor.currentStats()
        precondition(!stats.hasQueuedSpeech && !stats.voiceActive && !stats.speakerAccepted)
        if sample != nil { precondition(stats.modelError != nil) }
        VoiceEngineCache.shared.clear()
    }

    static func run(models: ModelFiles, reference: [Float], input: [Float], scene: String,
                    chunkMs: Int, threshold: Float, noise: (before: Bool, after: Bool)? = nil,
                    mode: VoiceMode = .verified) {
        let cache = VoiceEngineCache.shared
        let key = VoiceEngineCache.key(for: reference, selection: models.selection, mode: mode)
        let loaded = DispatchSemaphore(value: 0)
        let started = DispatchTime.now().uptimeNanoseconds
        if mode.needsSample {
            cache.load(key: key, sample: reference, models: models) { engine in
                guard let engine else { fatalError("Could not load \(models.selection) voice models") }
                precondition((engine.verifier != nil) == mode.verifies)
                switch engine.source {
                case .extractor: precondition(mode.extracts)
                case .microphone: precondition(!mode.extracts)
                }
                loaded.signal()
            }
            guard loaded.wait(timeout: .now() + 30) == .success else { fatalError("Model load timeout") }
        }
        let loadMs = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        let io = vi_io_create(65536, 65536, 8192)!
        defer { vi_io_destroy(io) }
        let engine = Processor(io: io, inputRate: Double(rate), models: models, handsFree: mode.verifies)
        var options = ProcessingOptions(removeNoise: noise?.before ?? true, extractVoice: mode.extracts, chunkMs: chunkMs,
                                        verifySpeaker: mode.verifies, verificationThreshold: threshold)
        engine.update(options: options)
        engine.update(voiceSample: mode.needsSample ? reference : nil)
        let wake = Unmanaged<DispatchSemaphore>.fromOpaque(io.pointee.wakeup).takeUnretainedValue()
        var active = [0, 0]
        var first = [-1, -1]
        var last = [-1, -1]
        var queued = [-1, -1]
        var output = [Float](repeating: 0, count: tick)
        let segmentTicks = input.count / tick / 2
        let start = DispatchTime.now().uptimeNanoseconds
        let cpu = clock()
        engine.start()
        for index in 0..<(segmentTicks * 2) {
            let segment = index / segmentTicks
            let elapsedMs = (index % segmentTicks) * 10
            if index == segmentTicks - 100, let noise, noise.before != noise.after {
                options.removeNoise = noise.after
                engine.update(options: options)
            }
            let written = input.withUnsafeBufferPointer { vi_ring_write(io.pointee.in_ring, $0.baseAddress! + index * tick, tick) }
            precondition(written == tick)
            wake.signal()
            if engine.currentStats().hasQueuedSpeech && queued[segment] < 0 { queued[segment] = elapsedMs }
            let count = output.withUnsafeMutableBufferPointer { vi_io_pull_output(io, $0.baseAddress, tick) }
            if count > 0 && output.reduce(Float.zero, { $0 + $1 * $1 }) > 0.000025 * Float(tick) {
                active[segment] += 1
                if first[segment] < 0 { first[segment] = elapsedMs }
                last[segment] = elapsedMs
            }
            let deadline = start + UInt64(index + 1) * 10_000_000
            let now = DispatchTime.now().uptimeNanoseconds
            if now < deadline { usleep(UInt32((deadline - now) / 1000)) }
        }
        engine.stop()
        let work = Double(clock() - cpu) / Double(CLOCKS_PER_SEC)
        let stats = engine.currentStats()
        guard stats.modelError == nil, stats.voiceActive == mode.needsSample, !stats.voiceFallback else {
            fatalError(stats.modelError ?? "Voice processing inactive or overloaded")
        }
        precondition(mode.needsSample || stats.voiceChunks == 0)
        let extra = noise.map { ",\($0.before),\($0.after),\(last[0]),\(last[1]),\(mode.rawValue)" } ?? ""
        let profile = models.selection.uniform?.rawValue ?? "mixed"
        print("\(profile),\(scene),\(threshold),\(chunkMs),\(loadMs),\(work)," +
              "\(active[0]),\(active[1]),\(first[0]),\(first[1]),\(queued[0]),\(queued[1])," +
              "\(io.pointee.underruns),\(io.pointee.discards),\(stats.backlogDrops)" + extra)
        fflush(stdout)
    }

    static func main() throws {
        let compareNoise = CommandLine.arguments.last == "--noise"
        let custom = CommandLine.arguments.count >= 5
        guard let threshold = Float(custom ? CommandLine.arguments[3] : "0.35"), (0...1).contains(threshold),
              let chunkMs = Int(custom ? CommandLine.arguments[4] : "40"), [20, 40, 80].contains(chunkMs) else {
            FileHandle.standardError.write(Data("Expected threshold 0...1 and chunk_ms 20, 40 or 80\n".utf8))
            exit(2)
        }
        let directory = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let standard = ModelFiles.at(directory: directory),
              let lite = ModelFiles.at(directory: directory, profile: .lite) else {
            fatalError("Run scripts/fetch-deps.sh --with-lite first")
        }
        let reference = try read("reference", seconds: 12)
        let target = try read("target", seconds: 4)
        let other = try read("other", seconds: 4)
        let ratio = sqrt(target.reduce(Float.zero) { $0 + $1 * $1 } / other.reduce(Float.zero) { $0 + $1 * $1 })
        let normalized = other.map { $0 * ratio }
        let mixed = zip(target, normalized).map { $0 + 0.5 * $1 }
        let pause = [Float](repeating: 0, count: 3 * rate)
        let repeated = target + pause + target + pause
        let competing = normalized + pause + mixed + pause
        let header = "profile,scene,threshold,chunk_ms,load_ms,cpu_s,active1_ticks,active2_ticks,first1_ms,first2_ms,queue1_ms,queue2_ms,underruns,discards,backlog_drops"
        if CommandLine.arguments.last == "--mixed" {
            checkSelections(standard: standard, lite: lite, reference: reference)
            checkVerificationSilence(models: lite, sample: nil)
            let missing = directory.appendingPathComponent("missing.onnx")
            let unavailable = ModelFiles(selection: lite.selection, noise: missing, voxEnroll: missing,
                                         voxChunk: missing, speaker: missing)
            checkVerificationSilence(models: unavailable, sample: reference)
            var selection = lite.selection
            selection.noise = .standard
            let mixedModels = ModelFiles.select(selection, standard: standard, lite: lite)!
            print(header + ",noise1,noise2,last1_ms,last2_ms,voice_mode")
            for (scene, input) in [("repeat", repeated), ("overlap", competing)] {
                run(models: mixedModels, reference: reference, input: input, scene: scene, chunkMs: chunkMs,
                    threshold: threshold, noise: (true, true))
            }
            return
        }
        if compareNoise || CommandLine.arguments.last == "--chains" {
            print(header + ",noise1,noise2,last1_ms,last2_ms,voice_mode")
            if !compareNoise {
                for mode in [VoiceMode.verification, .verified, .isolation, .noise] {
                    for enabled in [false, true] {
                        for (scene, input) in [("repeat", repeated), ("overlap", competing)] {
                            run(models: lite, reference: reference, input: input, scene: scene, chunkMs: chunkMs,
                                threshold: threshold, noise: (enabled, enabled), mode: mode)
                        }
                    }
                }
                return
            }
            for enabled in [true, false, false, true] {
                for (scene, input) in [("repeat", repeated), ("overlap", competing)] {
                    run(models: lite, reference: reference, input: input, scene: scene, chunkMs: chunkMs,
                        threshold: threshold, noise: (enabled, enabled))
                }
            }
            for enabled in [true, false] {
                run(models: lite, reference: reference, input: repeated, scene: "switch", chunkMs: chunkMs,
                    threshold: threshold, noise: (enabled, !enabled))
            }
            return
        }
        print(header)
        for models in [standard, lite] {
            run(models: models, reference: reference, input: repeated, scene: "repeat", chunkMs: chunkMs, threshold: threshold)
        }
        if !custom {
            for duration in [20, 80] {
                run(models: lite, reference: reference, input: repeated, scene: "repeat", chunkMs: duration, threshold: threshold)
            }
        }
        for models in [standard, lite] {
            run(models: models, reference: reference, input: competing, scene: "overlap", chunkMs: chunkMs, threshold: threshold)
        }
    }
}
