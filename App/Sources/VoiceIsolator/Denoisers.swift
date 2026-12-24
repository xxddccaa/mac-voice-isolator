import AVFoundation
import CSherpaOnnx
import Foundation
import VoiceIsolatorCore

/// Thin Swift wrapper over sherpa-onnx's streaming speech denoiser.
/// Not thread-safe: create and use each instance on one thread.
final class StreamingDenoiser {
    private let handle: OpaquePointer
    let modelSampleRate: Int

    private init?(configure: (inout SherpaOnnxOnlineSpeechDenoiserConfig, inout [UnsafeMutablePointer<CChar>]) -> Void) {
        var config = SherpaOnnxOnlineSpeechDenoiserConfig()
        var owned: [UnsafeMutablePointer<CChar>] = []
        defer { owned.forEach { free($0) } }

        func dup(_ s: String) -> UnsafeMutablePointer<CChar> {
            let p = strdup(s)!
            owned.append(p)
            return p
        }
        config.model.num_threads = 1
        config.model.debug = 0
        config.model.provider = UnsafePointer(dup("cpu"))
        configure(&config, &owned)

        guard let h = SherpaOnnxCreateOnlineSpeechDenoiser(&config) else { return nil }
        handle = h
        modelSampleRate = Int(SherpaOnnxOnlineSpeechDenoiserGetSampleRate(h))
    }

    /// DPDFNet's streaming output lags its input by exactly this many samples
    /// (40 ms at 48 kHz), whatever the chunk size. Measured; a test guards it.
    static let noiseModelDelaySamples = 1920

    /// Note: sherpa-onnx's `dpdfnet.attenuation_limit_db` only works offline;
    /// the streaming denoiser ignores it. Use `DelayedDryMix` instead.
    static func noiseSuppressor(model: URL, profile: ModelProfile = .standard) -> StreamingDenoiser? {
        StreamingDenoiser { config, owned in
            let path = strdup(model.path)!
            owned.append(path)
            switch profile {
            case .standard: config.model.dpdfnet.model = UnsafePointer(path)
            case .lite: config.model.gtcrn.model = UnsafePointer(path)
            }
        }
    }

    static func voiceIsolator(enrollModel: URL, chunkModel: URL, threads: Int) -> StreamingDenoiser? {
        StreamingDenoiser { config, owned in
            let e = strdup(enrollModel.path)!
            let c = strdup(chunkModel.path)!
            owned.append(contentsOf: [e, c])
            config.model.num_threads = Int32(max(1, threads))
            config.model.voxlock.enroll_model = UnsafePointer(e)
            config.model.voxlock.chunk_model = UnsafePointer(c)
        }
    }

    /// Loads, enrolls, warms up and resets a VoxLock streaming isolator.
    static func makeWarmedVoiceIsolator(enrollModel: URL, chunkModel: URL, sample: [Float],
                                        sampleRate: Int, threads: Int,
                                        warmupChunkSamples: Int) -> StreamingDenoiser? {
        guard let model = voiceIsolator(enrollModel: enrollModel, chunkModel: chunkModel, threads: threads),
              model.modelSampleRate == 16000,
              model.setVoiceSample(sample, sampleRate: sampleRate) else { return nil }
        let silence = [Float](repeating: 0, count: warmupChunkSamples)
        for _ in 0..<4 { _ = model.process(silence, sampleRate: sampleRate) }
        model.reset()
        return model
    }

    deinit {
        SherpaOnnxDestroyOnlineSpeechDenoiser(handle)
    }

    /// Feeds one chunk. Output is at `modelSampleRate` and may be shorter or
    /// longer than the input while the model's internal buffers settle.
    func process(_ samples: [Float], sampleRate: Int) -> [Float] {
        let result = samples.withUnsafeBufferPointer { buf in
            SherpaOnnxOnlineSpeechDenoiserRun(handle, buf.baseAddress, Int32(buf.count), Int32(sampleRate))
        }
        guard let result else { return [] }
        defer { SherpaOnnxDestroyDenoisedAudio(result) }
        let n = Int(result.pointee.n)
        guard n > 0, let p = result.pointee.samples else { return [] }
        return Array(UnsafeBufferPointer(start: p, count: n))
    }

    /// VoxLock only: the voice to keep. Needs at least 3 s of speech.
    @discardableResult
    func setVoiceSample(_ samples: [Float], sampleRate: Int) -> Bool {
        samples.withUnsafeBufferPointer { buf in
            SherpaOnnxOnlineSpeechDenoiserSetVoiceSample(
                handle, buf.baseAddress, Int32(buf.count), Int32(sampleRate)) == 0
        }
    }

    func reset() {
        SherpaOnnxOnlineSpeechDenoiserReset(handle)
    }
}

final class NoiseStage {
    private let model: StreamingDenoiser
    private let decimator: Decimator3x?
    private let upsampler: StreamResampler?
    private var dryMix: DelayedDryMix

    init?(models: ModelFiles) {
        let profile = models.selection.noise
        let rate = profile == .lite ? 16000 : Processor.rate
        guard let model = StreamingDenoiser.noiseSuppressor(model: models.noise, profile: profile),
              model.modelSampleRate == rate else { return nil }
        self.model = model
        if rate == 16000 && Processor.rate == 48000 {
            guard let up = StreamResampler(from: Double(rate), to: Double(Processor.rate)) else { return nil }
            decimator = Decimator3x()
            upsampler = up
        } else {
            decimator = nil
            upsampler = nil
        }
        let delay = profile == .lite ? 0 : StreamingDenoiser.noiseModelDelaySamples
        dryMix = DelayedDryMix(gain: Processor.noiseDryGain, delay: delay, speechGated: true, sampleRate: rate)
    }

    func process(_ samples: [Float]) -> [Float] {
        let input = decimator?.process(samples) ?? samples
        guard !input.isEmpty else { return [] }
        dryMix.push(input)
        let mixed = dryMix.mix(model.process(input, sampleRate: model.modelSampleRate))
        return upsampler?.process(mixed) ?? mixed
    }

    func reset() {
        model.reset()
        decimator?.reset()
        upsampler?.reset()
        dryMix.reset()
    }
}

/// Mixes the unprocessed signal back in under a streaming model's output, at
/// `gain`, delayed to line up sample-exactly with what the model returns. Push
/// exactly what is fed to the model and mix exactly what comes out. Aligned,
/// this caps how far the model can pull anything down at 20*log10(gain) dB.
///
/// With `speechGated`, the floor is only there while the user is talking: it
/// opens on frames where the model keeps a fair part of the input (speech,
/// even under loud noise; noise alone it cuts by 30 dB and more), holds through `holdSeconds` of ducked frames (the
/// model pushing the voice down under a knock), then fades out, so noise in
/// pauses and noise on its own is removed completely, as without the floor.
struct DelayedDryMix {
    let gain: Float
    let delay: Int
    let speechGated: Bool
    private var dry: [Float]
    private var head = 0

    // Speech gate.
    private let frame: Int
    static let holdSeconds = 0.5
    // Speech: the model keeps at least -20 dB of the input. Noise alone it cuts
    // by 30-60 dB; voice under loud steady noise, or ducked, sits in between.
    static let speechRatio: Float = 0.01
    static let minSpeechEnergy: Float = 1e-6    // per sample, -60 dBFS
    private var gate: Float = 0
    private var holdLeft = 0
    private let hold: Int
    private let attackStep: Float
    private let releaseStep: Float

    init(gain: Float, delay: Int, speechGated: Bool = false, sampleRate: Int = Processor.rate) {
        self.gain = gain
        self.delay = delay
        self.speechGated = speechGated
        frame = sampleRate / 100
        hold = Int(Self.holdSeconds * Double(sampleRate))
        attackStep = 1 / (0.01 * Float(sampleRate))
        releaseStep = 1 / (0.2 * Float(sampleRate))
        dry = [Float](repeating: 0, count: delay)
    }

    mutating func push(_ samples: [Float]) {
        dry.append(contentsOf: samples)
    }

    mutating func mix(_ wet: [Float]) -> [Float] {
        let n = min(wet.count, dry.count - head)
        var out = wet
        var start = 0
        while start < n {
            let end = min(n, start + frame)
            if speechGated {
                var ew: Float = 0, ed: Float = 0
                for i in start..<end {
                    ew += wet[i] * wet[i]
                    let d = dry[head + i]
                    ed += d * d
                }
                let speech = ew >= Self.speechRatio * ed && ew >= Self.minSpeechEnergy * Float(end - start)
                holdLeft = speech ? hold : max(0, holdLeft - (end - start))
            }
            let target: Float = !speechGated || holdLeft > 0 ? 1 : 0
            for i in start..<end {
                if gate < target { gate = min(target, gate + attackStep) }
                else if gate > target { gate = max(target, gate - releaseStep) }
                out[i] += gain * gate * dry[head + i]
            }
            start = end
        }
        head += n
        if head >= 48000 {
            dry.removeFirst(head)
            head = 0
        }
        return out
    }

    mutating func reset() {
        dry = [Float](repeating: 0, count: delay)
        head = 0
        gate = 0
        holdLeft = 0
    }
}

/// Streaming mono sample-rate converter that keeps its filter state and reuses
/// its internal PCM buffers across calls, so consecutive chunks join without
/// clicks or per-chunk Objective-C allocations.
final class StreamResampler {
    let inputRate: Double
    let outputRate: Double
    private let converter: AVAudioConverter
    private let inFormat: AVAudioFormat
    private let outFormat: AVAudioFormat
    private var inBuffer: AVAudioPCMBuffer?
    private var outBuffer: AVAudioPCMBuffer?

    init?(from inputRate: Double, to outputRate: Double) {
        guard
            let inF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inputRate, channels: 1, interleaved: false),
            let outF = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: outputRate, channels: 1, interleaved: false),
            let conv = AVAudioConverter(from: inF, to: outF)
        else { return nil }
        conv.sampleRateConverterQuality = AVAudioQuality.high.rawValue
        self.inputRate = inputRate
        self.outputRate = outputRate
        self.inFormat = inF
        self.outFormat = outF
        self.converter = conv
    }

    func process(_ samples: [Float]) -> [Float] {
        guard !samples.isEmpty else { return [] }
        return samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return [] }
            return process(base, count: buf.count)
        }
    }

    func process(_ samples: UnsafePointer<Float>, count: Int) -> [Float] {
        guard count > 0 else { return [] }
        let inFrames = AVAudioFrameCount(count)
        if inBuffer == nil || inBuffer!.frameCapacity < inFrames {
            inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: max(inFrames, 4096))
        }
        guard let inBuf = inBuffer else { return [] }
        inBuf.frameLength = inFrames
        inBuf.floatChannelData![0].update(from: samples, count: count)

        let outFrames = AVAudioFrameCount(Double(count) * outputRate / inputRate) + 64
        if outBuffer == nil || outBuffer!.frameCapacity < outFrames {
            outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: max(outFrames, 4096))
        }
        guard let outBuf = outBuffer else { return [] }
        outBuf.frameLength = 0

        var supplied = false
        var error: NSError?
        let status = converter.convert(to: outBuf, error: &error) { _, outStatus in
            if supplied {
                outStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            outStatus.pointee = .haveData
            return inBuf
        }
        guard status != .error, outBuf.frameLength > 0 else { return [] }
        return Array(UnsafeBufferPointer(start: outBuf.floatChannelData![0], count: Int(outBuf.frameLength)))
    }

    func reset() {
        converter.reset()
    }
}
