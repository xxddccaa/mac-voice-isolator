import AppKit
import AVFoundation
import Foundation

struct StageResult: Identifiable {
    let kind: StageKind
    let subtitle: String
    let detail: String
    let skipped: Bool
    let samples: [Float]
    let levels: StageLevels
    let hops: [SpeakerHop]
    let hopSummary: SpeakerHopSummary?
    let latencyMs: Int?
    let limiterWarning: String?

    var id: String { kind.rawValue }
    var durationSec: Double { Double(samples.count) / Double(Processor.rate) }
}

struct StageAuditionOutput {
    let stages: [StageResult]
    let elapsedMs: Int
    let warning: String?
}

/// Offline runner that mirrors `Processor.swift` stage by stage so the user can
/// hear and compare every layer on the exact same in-memory utterance.
final class StageAuditionProcessor {
    private let workQueue = DispatchQueue(label: "VoiceIsolator.StageAudition", qos: .userInitiated)
    private let stateLock = NSLock()
    private var latestRunID = 0
    private var cachedExtractorKey: ExtractorKey?
    private var cachedExtractor: StreamingDenoiser?
    private var cachedVerifierKey: VerifierKey?
    private var cachedVerifier: SpeakerVerifier?

    private struct ExtractorKey: Equatable {
        let profile: ModelProfile
        let sampleHash: Int
    }

    private struct VerifierKey: Equatable {
        let profile: ModelProfile
        let sampleHash: Int
    }

    func clearCache() {
        stateLock.lock()
        latestRunID += 1
        stateLock.unlock()
        workQueue.async { [self] in
            cachedExtractorKey = nil
            cachedExtractor = nil
            cachedVerifierKey = nil
            cachedVerifier = nil
        }
    }

    func enqueue(runID: Int, raw: [Float], microphoneMode: AVCaptureDevice.MicrophoneMode,
                 settings: StageAuditionSettings, standardModels: ModelFiles?,
                 liteModels: ModelFiles?, voiceSample: [Float]?,
                 completion: @escaping (StageAuditionOutput?) -> Void) {
        stateLock.lock()
        latestRunID = runID
        stateLock.unlock()
        workQueue.async { [self] in
            stateLock.lock()
            let isLatest = latestRunID == runID
            stateLock.unlock()
            guard isLatest else {
                completion(nil)
                return
            }
            let output = process(
                raw: raw, microphoneMode: microphoneMode, settings: settings,
                standardModels: standardModels, liteModels: liteModels,
                voiceSample: voiceSample)
            completion(output)
        }
    }

    private func sampleHash(_ sample: [Float]) -> Int {
        var hasher = Hasher()
        hasher.combine(sample.count)
        sample.withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }

    private func extractor(for files: ModelFiles, sample: [Float]) -> StreamingDenoiser? {
        let key = ExtractorKey(profile: files.selection.extraction, sampleHash: sampleHash(sample))
        if cachedExtractorKey == key, let model = cachedExtractor {
            model.reset()
            return model
        }

        guard let model = StreamingDenoiser.voiceIsolator(
            enrollModel: files.voxEnroll, chunkModel: files.voxChunk, threads: Processor.voiceModelThreads()),
            model.modelSampleRate == 16000,
            model.setVoiceSample(sample, sampleRate: Processor.rate)
        else { return nil }
        let silence = [Float](repeating: 0, count: Processor.minVoiceChunkMs * Processor.rate / 1000)
        for _ in 0..<4 { _ = model.process(silence, sampleRate: Processor.rate) }
        model.reset()

        cachedExtractorKey = key
        cachedExtractor = model
        return model
    }

    private func verifier(for files: ModelFiles, sample: [Float]) -> SpeakerVerifier? {
        let key = VerifierKey(profile: files.selection.verification, sampleHash: sampleHash(sample))
        if cachedVerifierKey == key, let model = cachedVerifier {
            return model
        }

        guard let model = SpeakerVerifier(model: files.speaker, sample: sample) else { return nil }
        cachedVerifierKey = key
        cachedVerifier = model
        return model
    }

    func process(raw: [Float], microphoneMode: AVCaptureDevice.MicrophoneMode,
                 settings: StageAuditionSettings, standardModels: ModelFiles?,
                 liteModels: ModelFiles?, voiceSample: [Float]?) -> StageAuditionOutput {
        let started = DispatchTime.now().uptimeNanoseconds
        let rate = Processor.rate
        let cleanRaw = StageAuditionPipeline.sanitizeAndClamp(raw)
        let route = settings.noiseReduction.route(for: microphoneMode)
        let selectedModels = ModelFiles.select(settings.modelSelection, standard: standardModels, lite: liteModels)
        var warnings: [String] = []

        // Stage 0: Raw 48 kHz microphone input (after macOS system mic mode).
        let systemModeLabel: String
        switch microphoneMode {
        case .standard: systemModeLabel = "标准"
        case .wideSpectrum: systemModeLabel = "宽谱"
        case .voiceIsolation: systemModeLabel = "语音突显"
        @unknown default: systemModeLabel = "未知"
        }
        let rawStage = StageResult(
            kind: .raw,
            subtitle: "48 kHz · 系统模式：\(systemModeLabel)",
            detail: "未经过软件模型和输出增益",
            skipped: false,
            samples: cleanRaw,
            levels: StageAuditionPipeline.levels(of: cleanRaw),
            hops: [],
            hopSummary: nil,
            latencyMs: 0,
            limiterWarning: nil)

        // Stage 1: Software noise reduction (matches Processor.runNoiseStage).
        let noiseSamples: [Float]
        let noiseSubtitle: String
        let noiseDetail: String
        let noiseSkipped: Bool
        let noiseLatencyMs: Int?
        if route.softwareOn {
            if let files = selectedModels, let stage = NoiseStage(models: files) {
                let modelName = files.selection.noise == .lite ? "GTCRN · 16 kHz" : "DPDFNet2 · 48 kHz"
                let delay = files.selection.noise == .lite ? 0 : StreamingDenoiser.noiseModelDelaySamples
                let chunk = max(1, settings.chunkMs * rate / 1000)
                let padded = cleanRaw + [Float](repeating: 0, count: delay + chunk)
                var processed: [Float] = []
                processed.reserveCapacity(padded.count)
                var offset = 0
                while offset + chunk <= padded.count {
                    let block = Array(padded[offset..<offset + chunk])
                    processed.append(contentsOf: stage.process(block))
                    offset += chunk
                }
                let aligned = StageAuditionPipeline.alignOutput(
                    StageAuditionPipeline.sanitizeAndClamp(processed),
                    expectedCount: cleanRaw.count,
                    leadingDelay: delay)
                noiseSamples = aligned
                noiseSubtitle = modelName
                noiseDetail = delay > 0 ? "含语音门控 -20 dB 限幅 · 实时延迟约 40 ms（试听已对齐）" : "含语音门控 -20 dB 限幅 · 分块 \(settings.chunkMs) ms"
                noiseSkipped = false
                noiseLatencyMs = delay > 0 ? 40 : settings.chunkMs
            } else {
                noiseSamples = settings.mode.verifies ? [Float](repeating: 0, count: cleanRaw.count) : cleanRaw
                noiseSubtitle = "降噪模型不可用"
                noiseDetail = settings.mode.verifies ? "开启声纹核验时，降噪模型失败会静音。" : "未能加载降噪模型，暂沿用原始音频。"
                noiseSkipped = true
                noiseLatencyMs = nil
                warnings.append("降噪模型加载失败。")
            }
        } else {
            noiseSamples = cleanRaw
            noiseSubtitle = settings.noiseReduction == .automatic ? "已跳过（系统语音突显生效）" : "已关闭"
            noiseDetail = "等同于第 0 层原始麦克风"
            noiseSkipped = true
            noiseLatencyMs = 0
        }
        let noiseStage = StageResult(
            kind: .noise,
            subtitle: noiseSubtitle,
            detail: noiseDetail,
            skipped: noiseSkipped,
            samples: noiseSamples,
            levels: StageAuditionPipeline.levels(of: noiseSamples),
            hops: [],
            hopSummary: nil,
            latencyMs: noiseLatencyMs,
            limiterWarning: nil)

        // Stage 2: Voice extraction (matches Processor.runVoiceStage).
        let expected16k = Int((Double(cleanRaw.count) * 16000.0 / Double(rate)).rounded())
        var extracted16k: [Float] = []
        let extractionSamples: [Float]
        let extractionSubtitle: String
        let extractionDetail: String
        let extractionSkipped: Bool
        let extractionLatencyMs: Int?
        var extractionFailed = false

        if settings.mode.extracts {
            if let sample = voiceSample, let files = selectedModels, let model = extractor(for: files, sample: sample),
               let up = StreamResampler(from: 16000, to: Double(rate)) {
                let modelName = files.selection.extraction == .lite ? "VoxLock x5 Mask · 轻量" : "VoxLock · 标准"
                let chunkMs = max(settings.chunkMs, Processor.minVoiceChunkMs)
                let chunk = chunkMs * rate / 1000
                let tailPad = chunk * 2
                let padded = noiseSamples + [Float](repeating: 0, count: tailPad)
                var out16k: [Float] = []
                out16k.reserveCapacity(expected16k + 8000)
                var offset = 0
                while offset + chunk <= padded.count {
                    let block = Array(padded[offset..<offset + chunk])
                    out16k.append(contentsOf: model.process(block, sampleRate: rate))
                    offset += chunk
                }
                extracted16k = StageAuditionPipeline.alignOutput(
                    StageAuditionPipeline.sanitizeAndClamp(out16k),
                    expectedCount: expected16k,
                    leadingDelay: 0)
                let upsampled = up.process(extracted16k)
                extractionSamples = StageAuditionPipeline.alignOutput(
                    StageAuditionPipeline.sanitizeAndClamp(upsampled),
                    expectedCount: cleanRaw.count,
                    leadingDelay: 0)
                extractionSubtitle = modelName
                extractionDetail = "分块 \(chunkMs) ms · 尚未施加输出增益"
                extractionSkipped = false
                extractionLatencyMs = chunkMs
            } else {
                extractionFailed = true
                extractionSamples = settings.mode.verifies ? [Float](repeating: 0, count: cleanRaw.count) : noiseSamples
                extractionSubtitle = voiceSample == nil ? "缺少声音样本，未执行提取" : "人声提取模型不可用"
                extractionDetail = voiceSample == nil
                    ? "请先在「录入我的声音」录满 12 秒，再体验提取和核验。"
                    : (settings.mode.verifies ? "开启声纹核验时保持静音。" : "暂沿用上一层音频。")
                extractionSkipped = true
                extractionLatencyMs = nil
                warnings.append(voiceSample == nil ? "尚未录入 12 秒声音样本，无法运行提取和核验。" : "人声提取模型加载失败。")
            }
        } else {
            if settings.mode.verifies, let down = StreamResampler(from: Double(rate), to: 16000) {
                let raw16k = down.process(noiseSamples)
                extracted16k = StageAuditionPipeline.alignOutput(
                    StageAuditionPipeline.sanitizeAndClamp(raw16k),
                    expectedCount: expected16k,
                    leadingDelay: 0)
            }
            extractionSamples = noiseSamples
            extractionSubtitle = settings.mode.verifies ? "已跳过（仅转 16 kHz 送入核验）" : "已关闭"
            extractionDetail = "等同于上一层音频"
            extractionSkipped = true
            extractionLatencyMs = 0
        }
        let extractionStage = StageResult(
            kind: .extraction,
            subtitle: extractionSubtitle,
            detail: extractionDetail,
            skipped: extractionSkipped,
            samples: extractionSamples,
            levels: StageAuditionPipeline.levels(of: extractionSamples),
            hops: [],
            hopSummary: nil,
            latencyMs: extractionLatencyMs,
            limiterWarning: nil)

        // Stage 3: CAM++ verification gate + output gain (what WeType receives).
        let finalSamples: [Float]
        let finalSubtitle: String
        let finalDetail: String
        let finalSkipped: Bool
        let finalLatencyMs: Int?
        let finalLimiterWarning: String?
        var hops: [SpeakerHop] = []
        let gainText = settings.outputGainDB == 0 ? "0 dB" : String(format: "%+.0f dB", settings.outputGainDB)

        if settings.mode.verifies {
            if !extractionFailed, let sample = voiceSample, let files = selectedModels,
               let speaker = verifier(for: files, sample: sample) {
                let modelName = files.selection.verification == .lite ? "CAM++ FP16" : "CAM++ FP32"
                let hop = VoiceGate.hop
                let trailingZeros = VoiceGate.delay + hop * 2
                let paddedCount = ((extracted16k.count + hop - 1) / hop) * hop + trailingZeros
                var input16k = extracted16k
                input16k.append(contentsOf: repeatElement(0, count: max(0, paddedCount - input16k.count)))
                let realHopCount = max(0, (extracted16k.count + hop - 1) / hop)
                var preGain48k: [Float] = []

                if settings.mode.extracts, let up = StreamResampler(from: 16000, to: Double(rate)) {
                    var gate = VoiceGate(mode: settings.gateMode)
                    var gated16k: [Float] = []
                    gated16k.reserveCapacity(input16k.count)
                    var hopIndex = 0
                    var offset = 0
                    let threshold = Float(settings.threshold)
                    while offset + hop <= input16k.count {
                        let block = Array(input16k[offset..<offset + hop])
                        let out = gate.process(block, threshold: threshold) { speaker.score($0) }
                        gated16k.append(contentsOf: out)
                        // VoiceGate's internal lookahead reaches the first real hop after 2 * hop samples
                        // (history is 4.5 * hop and evaluation starts at 7.5 * hop).
                        let alignedHopIndex = hopIndex - 2
                        if alignedHopIndex >= 0, alignedHopIndex < realHopCount {
                            hops.append(SpeakerHop(
                                id: alignedHopIndex,
                                timeSec: Double(alignedHopIndex * hop) / 16000.0,
                                score: gate.score,
                                isOpen: gate.isOpen,
                                held: gate.heldByLatch))
                        }
                        hopIndex += 1
                        offset += hop
                    }
                    let aligned16k = StageAuditionPipeline.alignOutput(
                        gated16k, expectedCount: extracted16k.count, leadingDelay: VoiceGate.delay)
                    let upsampled = up.process(aligned16k)
                    preGain48k = StageAuditionPipeline.alignOutput(
                        upsampled, expectedCount: cleanRaw.count, leadingDelay: 0)
                    finalSubtitle = "\(modelName) · \(settings.gateMode.title) · 门槛 \(String(format: "%.2f", settings.threshold)) · 增益 \(gainText)"
                } else {
                    var fullGate = FullBandVoiceGate(mode: settings.gateMode)
                    var input48k = noiseSamples
                    let needed48 = input16k.count * 3
                    if input48k.count < needed48 {
                        input48k.append(contentsOf: repeatElement(0, count: needed48 - input48k.count))
                    }
                    var gated48k: [Float] = []
                    gated48k.reserveCapacity(needed48)
                    let hop48 = FullBandVoiceGate.hop48
                    var hopIndex = 0
                    var offset16 = 0
                    var offset48 = 0
                    let threshold = Float(settings.threshold)
                    while offset16 + hop <= input16k.count, offset48 + hop48 <= input48k.count {
                        let block16 = Array(input16k[offset16..<offset16 + hop])
                        let block48 = Array(input48k[offset48..<offset48 + hop48])
                        let out = fullGate.process(audio48k: block48, analysis16k: block16, threshold: threshold) {
                            speaker.score($0)
                        }
                        gated48k.append(contentsOf: out.audio48k)
                        let alignedHopIndex = hopIndex - 2
                        if alignedHopIndex >= 0, alignedHopIndex < realHopCount {
                            hops.append(SpeakerHop(
                                id: alignedHopIndex,
                                timeSec: Double(alignedHopIndex * hop) / 16000.0,
                                score: fullGate.score,
                                isOpen: fullGate.isOpen,
                                held: fullGate.heldByLatch))
                        }
                        hopIndex += 1
                        offset16 += hop
                        offset48 += hop48
                    }
                    preGain48k = StageAuditionPipeline.alignOutput(
                        gated48k, expectedCount: cleanRaw.count, leadingDelay: FullBandVoiceGate.delay48)
                    finalSubtitle = "\(modelName) · 48 kHz 直通 · \(settings.gateMode.title) · 门槛 \(String(format: "%.2f", settings.threshold)) · 增益 \(gainText)"
                }

                let prePeakDB = StageAuditionPipeline.preLimiterPeakDB(preGain48k, gainDB: Float(settings.outputGainDB))
                finalLimiterWarning = prePeakDB > -0.2
                    ? String(format: "增益后峰值 %.1f dBFS，已触发软限幅（建议调低增益避免发破）", prePeakDB)
                    : nil
                finalSamples = StageAuditionPipeline.applyGain(preGain48k, gainDB: Float(settings.outputGainDB))
                finalDetail = settings.gateMode == .smooth
                    ? "确认后整句平滑放行（12 ms 淡入淡出，停顿 0.8 s 或连续 3 段明显不符才关）；实时延迟约 480 ms（已对齐）"
                    : "每 160 ms 严格核验，未达标片段直接静音；实时延迟约 480 ms（试听已对齐）"
                finalSkipped = false
                finalLatencyMs = 480
            } else {
                finalSamples = [Float](repeating: 0, count: cleanRaw.count)
                finalSubtitle = voiceSample == nil ? "缺少声音样本，输出保持静音" : "声纹核验不可用，输出保持静音"
                finalDetail = "与真实运行一致：开启核验但无法验证时不放行原声。"
                finalSkipped = false
                finalLatencyMs = nil
                finalLimiterWarning = nil
                if !extractionFailed && voiceSample != nil { warnings.append("声纹核验模型加载失败。") }
            }
        } else {
            let prePeakDB = StageAuditionPipeline.preLimiterPeakDB(extractionSamples, gainDB: Float(settings.outputGainDB))
            finalLimiterWarning = prePeakDB > -0.2
                ? String(format: "增益后峰值 %.1f dBFS，已触发软限幅（建议调低增益避免发破）", prePeakDB)
                : nil
            finalSamples = StageAuditionPipeline.applyGain(extractionSamples, gainDB: Float(settings.outputGainDB))
            finalSubtitle = "未开启核验 · 输出增益 \(gainText)"
            finalDetail = "对上一层施加输出增益并软限幅"
            finalSkipped = false
            finalLatencyMs = 0
        }
        let hopSummary = hops.isEmpty ? nil : StageAuditionPipeline.summarizeHops(hops)
        let finalStage = StageResult(
            kind: .final,
            subtitle: finalSubtitle,
            detail: finalDetail,
            skipped: finalSkipped,
            samples: finalSamples,
            levels: StageAuditionPipeline.levels(of: finalSamples),
            hops: hops,
            hopSummary: hopSummary,
            latencyMs: finalLatencyMs,
            limiterWarning: finalLimiterWarning)

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        return StageAuditionOutput(
            stages: [rawStage, noiseStage, extractionStage, finalStage],
            elapsedMs: elapsedMs,
            warning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
    }
}

@MainActor
final class AuditionPlayhead: ObservableObject {
    @Published private(set) var seconds: Double = 0

    func update(_ value: Double) {
        if abs(seconds - value) >= 0.015 || (value == 0 && seconds != 0) {
            seconds = value
        }
    }
}

@MainActor
final class StageAuditionController: ObservableObject {
    static let maxSeconds = 12.0
    static let minSamples = Processor.rate / 2

    @Published var settings: StageAuditionSettings
    @Published private(set) var stages: [StageResult] = []
    @Published var selectedStage: StageKind = .final
    @Published private(set) var hasRecording = false
    @Published private(set) var recordingDurationSec: Double = 0
    @Published private(set) var captureNoiseMode: AVCaptureDevice.MicrophoneMode?
    @Published private(set) var captureDeviceName = ""
    @Published private(set) var isProcessing = false
    @Published private(set) var isPlaying = false
    @Published private(set) var lastElapsedMs: Int?
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var appliedMessage: String?
    @Published private(set) var savedClips: [AuditionClipMeta] = []
    @Published private(set) var selectedClipID: UUID?

    let playhead = AuditionPlayhead()
    let store: StageAuditionStore

    private let processor = StageAuditionProcessor()
    private var rawSamples: [Float] = []
    private var runID = 0
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var activeBuffer: AVAudioPCMBuffer?
    private var playTimer: Timer?
    private var playbackBaseFrame: AVAudioFramePosition = 0
    private var playbackGeneration = 0
    private let pcmFormat = AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: Double(Processor.rate), channels: 1, interleaved: false)!

    init(initialSettings: StageAuditionSettings, store: StageAuditionStore = StageAuditionStore()) {
        settings = initialSettings
        self.store = store
    }

    var currentStageResult: StageResult? {
        stages.first { $0.kind == selectedStage }
    }

    var durationSec: Double {
        currentStageResult?.durationSec ?? recordingDurationSec
    }

    func syncInitialSettings(from controller: AppController) {
        if !hasRecording {
            settings = controller.auditionSettingsSnapshot()
        }
        appliedMessage = nil
        savedClips = store.list()
        if !hasRecording, let latest = savedClips.first {
            selectClip(latest.id, controller: controller)
        }
    }

    func selectClip(_ id: UUID, controller: AppController) {
        guard let meta = savedClips.first(where: { $0.id == id }) else { return }
        do {
            let samples = try store.loadSamples(id: id)
            guard !samples.isEmpty else {
                errorMessage = "这条录音文件为空，请重新录制或删除。"
                return
            }
            stopPlayback()
            rawSamples = samples
            selectedClipID = id
            hasRecording = true
            recordingDurationSec = Double(samples.count) / Double(Processor.rate)
            captureNoiseMode = AVCaptureDevice.MicrophoneMode(rawValue: meta.microphoneModeRaw) ?? .standard
            captureDeviceName = meta.deviceName
            errorMessage = nil
            playhead.update(0)
            reprocess(controller: controller)
        } catch {
            errorMessage = "无法读取本地试听录音：\(error.localizedDescription)"
        }
    }

    func deleteSelectedClip(controller: AppController) {
        guard let id = selectedClipID else {
            clearMemory(controller: controller)
            return
        }
        do {
            try store.delete(id: id)
            savedClips = store.list()
            clearMemory(controller: controller)
            if let next = savedClips.first {
                selectClip(next.id, controller: controller)
            }
        } catch {
            errorMessage = "无法删除本地试听录音：\(error.localizedDescription)"
        }
    }

    func openStorageDirectory() {
        do {
            try store.ensureDirectory()
            NSWorkspace.shared.open(store.directory)
        } catch {
            errorMessage = "无法打开录音目录：\(error.localizedDescription)"
        }
    }

    func startRecording(controller: AppController) {
        stopPlayback()
        errorMessage = nil
        appliedMessage = nil
        statusMessage = nil
        controller.startAuditionCapture { [weak self] samples, mode, deviceName in
            Task { @MainActor in
                self?.didFinishRecording(samples, microphoneMode: mode, deviceName: deviceName, controller: controller)
            }
        }
    }

    func stopRecording(controller: AppController) {
        controller.finishAuditionCapture()
    }

    private func didFinishRecording(_ samples: [Float], microphoneMode: AVCaptureDevice.MicrophoneMode,
                                    deviceName: String, controller: AppController) {
        guard samples.count >= Self.minSamples else {
            errorMessage = "录音太短，请至少说半秒钟。"
            return
        }
        rawSamples = samples
        hasRecording = true
        recordingDurationSec = Double(samples.count) / Double(Processor.rate)
        captureNoiseMode = microphoneMode
        captureDeviceName = deviceName
        errorMessage = nil
        do {
            let meta = try store.save(
                samples: samples,
                sampleRate: Processor.rate,
                microphoneModeRaw: microphoneMode.rawValue,
                deviceName: deviceName)
            savedClips = store.list()
            selectedClipID = meta.id
        } catch {
            selectedClipID = nil
            errorMessage = "已录完但保存到本机失败：\(error.localizedDescription)"
        }
        reprocess(controller: controller)
    }

    func clearMemory(controller: AppController) {
        stopPlayback()
        controller.cancelAuditionCapture()
        rawSamples = []
        selectedClipID = nil
        stages = []
        hasRecording = false
        recordingDurationSec = 0
        captureNoiseMode = nil
        captureDeviceName = ""
        lastElapsedMs = nil
        statusMessage = nil
        errorMessage = nil
        appliedMessage = nil
        playhead.update(0)
        runID += 1
        isProcessing = false
    }

    func windowClosed(controller: AppController) {
        clearMemory(controller: controller)
        processor.clearCache()
        teardownAudioEngine()
    }

    func reprocess(controller: AppController) {
        guard !rawSamples.isEmpty else { return }
        stopPlayback()
        appliedMessage = nil
        errorMessage = nil
        statusMessage = "正在按当前配置逐层处理…"
        isProcessing = true
        runID += 1
        let currentRun = runID
        let raw = rawSamples
        let snapshot = settings
        let micMode = captureNoiseMode ?? AVCaptureDevice.activeMicrophoneMode
        let bundleModels = controller.auditionModels
        let sample = controller.auditionVoiceSample
        let processor = self.processor

        processor.enqueue(
            runID: currentRun, raw: raw, microphoneMode: micMode, settings: snapshot,
            standardModels: bundleModels.standard, liteModels: bundleModels.lite,
            voiceSample: sample
        ) { [weak self] output in
            guard let output else { return }
            Task { @MainActor in
                guard let self, self.runID == currentRun else { return }
                self.isProcessing = false
                self.stages = output.stages
                self.lastElapsedMs = output.elapsedMs
                self.statusMessage = output.warning ?? "已生成 4 层试听结果（耗时 \(output.elapsedMs) ms），点击任意一层即可试听或无缝切换。"
                if !self.stages.contains(where: { $0.kind == self.selectedStage }) {
                    self.selectedStage = .final
                }
            }
        }
    }

    func selectAndPlay(_ kind: StageKind, toggleIfSame: Bool = false) {
        guard let target = stages.first(where: { $0.kind == kind }), !target.samples.isEmpty else { return }
        if selectedStage == kind && isPlaying {
            if toggleIfSame { stopPlayback() }
            return
        }
        let currentOffset = isPlaying ? currentFramePosition() : frameForSeconds(playhead.seconds, in: target.samples.count)
        let shouldAutoPlay = isPlaying || toggleIfSame
        selectedStage = kind
        if shouldAutoPlay {
            let startFrame = currentOffset >= target.samples.count - 480 ? 0 : currentOffset
            startPlayback(stage: target, fromFrame: startFrame)
        }
    }

    func togglePlayback() {
        if isPlaying {
            stopPlayback()
            return
        }
        guard let stage = currentStageResult, !stage.samples.isEmpty else { return }
        let startFrame = frameForSeconds(playhead.seconds, in: stage.samples.count)
        startPlayback(stage: stage, fromFrame: startFrame >= stage.samples.count - 480 ? 0 : startFrame)
    }

    func seek(to seconds: Double) {
        let clamped = max(0, min(durationSec, seconds))
        playhead.update(clamped)
        if isPlaying, let stage = currentStageResult {
            startPlayback(stage: stage, fromFrame: frameForSeconds(clamped, in: stage.samples.count))
        }
    }

    func stopPlayback() {
        let pausedSeconds = isPlaying ? Double(currentFramePosition()) / Double(Processor.rate) : playhead.seconds
        playbackGeneration += 1
        playTimer?.invalidate()
        playTimer = nil
        player?.stop()
        isPlaying = false
        playhead.update(min(pausedSeconds, durationSec))
    }

    func applySettings(to controller: AppController) {
        if controller.applyAuditionSettings(settings) {
            appliedMessage = "已应用到日常设置。"
        } else {
            appliedMessage = "请先关闭免按键听写并结束外部收音后再应用。"
        }
    }

    private func startPlayback(stage: StageResult, fromFrame: Int) {
        do {
            try ensureAudioEngine()
            guard let engine, let player else { return }
            let remaining = stage.samples.count - fromFrame
            guard remaining > 0 else {
                playhead.update(0)
                return
            }
            guard let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(remaining)) else { return }
            buffer.frameLength = AVAudioFrameCount(remaining)
            stage.samples.withUnsafeBufferPointer { source in
                buffer.floatChannelData![0].update(from: source.baseAddress! + fromFrame, count: remaining)
            }

            playbackGeneration += 1
            let generation = playbackGeneration
            player.stop()
            activeBuffer = buffer
            playbackBaseFrame = AVAudioFramePosition(fromFrame)
            playhead.update(Double(fromFrame) / Double(Processor.rate))
            if !engine.isRunning { try engine.start() }
            player.scheduleBuffer(buffer, at: nil, options: .interrupts) { [weak self] in
                Task { @MainActor in
                    guard let self, self.playbackGeneration == generation else { return }
                    self.playTimer?.invalidate()
                    self.playTimer = nil
                    self.isPlaying = false
                    self.playhead.update(0)
                }
            }
            player.play()
            isPlaying = true
            startPlayheadTimer()
        } catch {
            isPlaying = false
            errorMessage = "无法播放音频：\(error.localizedDescription)"
        }
    }

    private func ensureAudioEngine() throws {
        if let engine, player != nil {
            if !engine.isRunning { try engine.start() }
            return
        }
        let newEngine = AVAudioEngine()
        let newPlayer = AVAudioPlayerNode()
        newEngine.attach(newPlayer)
        newEngine.connect(newPlayer, to: newEngine.mainMixerNode, format: pcmFormat)
        try newEngine.start()
        engine = newEngine
        player = newPlayer
    }

    private func teardownAudioEngine() {
        playbackGeneration += 1
        playTimer?.invalidate()
        playTimer = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        activeBuffer = nil
        isPlaying = false
    }

    private func startPlayheadTimer() {
        playTimer?.invalidate()
        let timer = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isPlaying else { return }
                let sec = Double(self.currentFramePosition()) / Double(Processor.rate)
                self.playhead.update(min(sec, self.durationSec))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        playTimer = timer
    }

    private func currentFramePosition() -> Int {
        guard let player, let nodeTime = player.lastRenderTime, let playerTime = player.playerTime(forNodeTime: nodeTime) else {
            return Int(playbackBaseFrame)
        }
        let frame = Int(playbackBaseFrame + playerTime.sampleTime)
        return max(0, min(currentStageResult?.samples.count ?? 0, frame))
    }

    private func frameForSeconds(_ seconds: Double, in count: Int) -> Int {
        guard count > 0 else { return 0 }
        return max(0, min(count - 1, Int((seconds * Double(Processor.rate)).rounded())))
    }
}
