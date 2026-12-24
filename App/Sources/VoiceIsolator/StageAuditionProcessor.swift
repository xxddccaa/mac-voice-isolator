import AVFoundation
import Foundation
import VoiceIsolatorCore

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
///
/// Models and intermediate stage outputs are cached on the serial work queue,
/// so tweaking gain, verification threshold, gate mode or downstream models
/// reuses upstream results without re-running earlier ONNX models.
final class StageAuditionProcessor {
    private let workQueue = DispatchQueue(label: "VoiceIsolator.StageAudition", qos: .userInitiated)
    private let stateLock = NSLock()
    private var latestRunID = 0

    // Model caches (accessed only on `workQueue`).
    private var cachedNoiseKey: NoiseModelKey?
    private var cachedNoiseStage: NoiseStage?
    private var cachedExtractorKey: ExtractorModelKey?
    private var cachedExtractor: StreamingDenoiser?
    private var cachedVerifierKey: VerifierModelKey?
    private var cachedVerifier: SpeakerVerifier?

    // Intermediate stage output caches (accessed only on `workQueue`).
    private var cachedStage1: (key: Stage1Key, result: Stage1Output)?
    private var cachedStage2: (key: Stage2Key, result: Stage2Output)?
    private var cachedStage3: (key: Stage3Key, result: Stage3Output)?

    private struct NoiseModelKey: Equatable {
        let profile: ModelProfile
        let modelPath: String
    }

    private struct ExtractorModelKey: Equatable {
        let profile: ModelProfile
        let enrollPath: String
        let chunkPath: String
        let sampleHash: Int
    }

    private struct VerifierModelKey: Equatable {
        let profile: ModelProfile
        let speakerPath: String
        let sampleHash: Int
    }

    private struct Stage1Key: Equatable {
        let rawHash: Int
        let rawCount: Int
        let noiseReduction: NoiseReductionMode
        let softwareOn: Bool
        let noiseProfile: ModelProfile
        let noiseModelPath: String?
        let chunkMs: Int
    }

    private struct Stage1Output {
        let stage: StageResult
        let warning: String?
    }

    private struct Stage2Key: Equatable {
        let stage1: Stage1Key
        let extracts: Bool
        let verifies: Bool
        let extractionProfile: ModelProfile
        let enrollPath: String?
        let chunkPath: String?
        let sampleHash: Int?
        let chunkMs: Int
    }

    private struct Stage2Output {
        let stage: StageResult
        let extracted16k: [Float]
        let extractionFailed: Bool
        let warning: String?
    }

    private struct Stage3Key: Equatable {
        let stage2: Stage2Key
        let verifies: Bool
        let verificationProfile: ModelProfile
        let modelPath: String?
        let sampleHash: Int?
        let threshold: Double
        let gateMode: VoiceGateMode
    }

    private struct Stage3Output {
        let preGain48k: [Float]
        let subtitlePrefix: String
        let detail: String
        let skipped: Bool
        let hops: [SpeakerHop]
        let hopSummary: SpeakerHopSummary?
        let latencyMs: Int?
        let warning: String?
        let isMutedFallback: Bool
    }

    /// Cancels any queued (not yet started) runs without evicting loaded models.
    func cancelPending() {
        stateLock.lock()
        latestRunID += 1
        stateLock.unlock()
    }

    func clearCache() {
        stateLock.lock()
        latestRunID += 1
        stateLock.unlock()
        workQueue.async { [self] in
            cachedNoiseKey = nil
            cachedNoiseStage = nil
            cachedExtractorKey = nil
            cachedExtractor = nil
            cachedVerifierKey = nil
            cachedVerifier = nil
            cachedStage1 = nil
            cachedStage2 = nil
            cachedStage3 = nil
        }
    }

    func enqueue(raw: [Float], microphoneMode: AVCaptureDevice.MicrophoneMode,
                 settings: StageAuditionSettings, standardModels: ModelFiles?,
                 liteModels: ModelFiles?, voiceSample: [Float]?,
                 completion: @escaping (StageAuditionOutput?) -> Void) {
        stateLock.lock()
        latestRunID += 1
        let token = latestRunID
        stateLock.unlock()
        workQueue.async { [self] in
            stateLock.lock()
            let isLatest = latestRunID == token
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

    private func noiseStage(for files: ModelFiles) -> NoiseStage? {
        let key = NoiseModelKey(profile: files.selection.noise, modelPath: files.noise.path)
        if cachedNoiseKey == key, let stage = cachedNoiseStage {
            stage.reset()
            return stage
        }
        guard let stage = NoiseStage(models: files) else { return nil }
        cachedNoiseKey = key
        cachedNoiseStage = stage
        return stage
    }

    private func extractor(for files: ModelFiles, sample: [Float], hash: Int) -> StreamingDenoiser? {
        let key = ExtractorModelKey(
            profile: files.selection.extraction,
            enrollPath: files.voxEnroll.path,
            chunkPath: files.voxChunk.path,
            sampleHash: hash)
        if cachedExtractorKey == key, let model = cachedExtractor {
            model.reset()
            return model
        }
        guard let model = StreamingDenoiser.makeWarmedVoiceIsolator(
            enrollModel: files.voxEnroll, chunkModel: files.voxChunk,
            sample: sample, sampleRate: Processor.rate,
            threads: Processor.voiceModelThreads(),
            warmupChunkSamples: Processor.minVoiceChunkMs * Processor.rate / 1000) else { return nil }
        cachedExtractorKey = key
        cachedExtractor = model
        return model
    }

    private func verifier(for files: ModelFiles, sample: [Float], hash: Int) -> SpeakerVerifier? {
        let key = VerifierModelKey(
            profile: files.selection.verification,
            speakerPath: files.speaker.path,
            sampleHash: hash)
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
        let cleanRaw = AudioDSP.sanitizeAndClamp(raw)
        let rawHash = AudioDSP.sampleHash(cleanRaw)
        let sampleHash = voiceSample.map(AudioDSP.sampleHash)
        let route = settings.noiseReduction.route(for: microphoneMode)
        let selectedModels = ModelFiles.select(settings.modelSelection, standard: standardModels, lite: liteModels)

        // Stage 0: Raw 48 kHz microphone input (after macOS system mic mode).
        let rawStage = StageResult(
            kind: .raw,
            subtitle: "48 kHz · 系统模式：\(NoiseRoute.systemModeName(for: microphoneMode))",
            detail: "未经过软件模型和输出增益",
            skipped: false,
            samples: cleanRaw,
            levels: AudioDSP.levels(of: cleanRaw),
            hops: [],
            hopSummary: nil,
            latencyMs: 0,
            limiterWarning: nil)

        // Stage 1: Software noise reduction (cached on success).
        let stage1Key = Stage1Key(
            rawHash: rawHash,
            rawCount: cleanRaw.count,
            noiseReduction: settings.noiseReduction,
            softwareOn: route.softwareOn,
            noiseProfile: settings.modelSelection.noise,
            noiseModelPath: selectedModels?.noise.path,
            chunkMs: settings.chunkMs)
        let stage1: Stage1Output
        if let cached = cachedStage1, cached.key == stage1Key {
            stage1 = cached.result
        } else {
            stage1 = computeStage1(
                cleanRaw: cleanRaw, route: route, settings: settings,
                selectedModels: selectedModels, rate: rate)
            if stage1.warning == nil {
                cachedStage1 = (stage1Key, stage1)
            } else {
                cachedStage1 = nil
            }
        }

        // Stage 2: Voice extraction or 3:1 analysis decimation (cached on success).
        let stage2Key = Stage2Key(
            stage1: stage1Key,
            extracts: settings.mode.extracts,
            verifies: settings.mode.verifies,
            extractionProfile: settings.modelSelection.extraction,
            enrollPath: selectedModels?.voxEnroll.path,
            chunkPath: selectedModels?.voxChunk.path,
            sampleHash: sampleHash,
            chunkMs: settings.chunkMs)
        let stage2: Stage2Output
        if stage1.warning == nil, let cached = cachedStage2, cached.key == stage2Key {
            stage2 = cached.result
        } else {
            stage2 = computeStage2(
                cleanRawCount: cleanRaw.count, noiseSamples: stage1.stage.samples,
                settings: settings, selectedModels: selectedModels,
                voiceSample: voiceSample, sampleHash: sampleHash, rate: rate)
            if stage1.warning == nil && (!stage2.extractionFailed || voiceSample == nil) {
                cachedStage2 = (stage2Key, stage2)
            } else {
                cachedStage2 = nil
            }
        }

        // Stage 3 (pre-gain): CAM++ verification gate (cached on success).
        let stage3Key = Stage3Key(
            stage2: stage2Key,
            verifies: settings.mode.verifies,
            verificationProfile: settings.modelSelection.verification,
            modelPath: selectedModels?.speaker.path,
            sampleHash: sampleHash,
            threshold: settings.threshold,
            gateMode: settings.gateMode)
        let stage3: Stage3Output
        if stage1.warning == nil && (!stage2.extractionFailed || voiceSample == nil),
           let cached = cachedStage3, cached.key == stage3Key {
            stage3 = cached.result
        } else {
            stage3 = computeStage3(
                cleanRawCount: cleanRaw.count, noiseSamples: stage1.stage.samples,
                stage2: stage2, settings: settings, selectedModels: selectedModels,
                voiceSample: voiceSample, sampleHash: sampleHash, rate: rate)
            if stage1.warning == nil && (!stage2.extractionFailed || voiceSample == nil)
                && (stage3.warning == nil || voiceSample == nil) {
                cachedStage3 = (stage3Key, stage3)
            } else {
                cachedStage3 = nil
            }
        }

        // Final output gain + soft limiter (always cheap, never needs ONNX).
        let gainText = settings.outputGainDB == 0 ? "0 dB" : String(format: "%+.0f dB", settings.outputGainDB)
        let finalSamples: [Float]
        let finalSubtitle: String
        let finalLimiterWarning: String?
        if stage3.isMutedFallback {
            finalSamples = stage3.preGain48k
            finalSubtitle = stage3.subtitlePrefix
            finalLimiterWarning = nil
        } else {
            let prePeakDB = AudioDSP.preLimiterPeakDB(stage3.preGain48k, gainDB: Float(settings.outputGainDB))
            finalLimiterWarning = prePeakDB > -0.2
                ? String(format: "增益后峰值 %.1f dBFS，已触发软限幅（建议调低增益避免发破）", prePeakDB)
                : nil
            finalSamples = AudioDSP.applyGain(stage3.preGain48k, gainDB: Float(settings.outputGainDB))
            finalSubtitle = "\(stage3.subtitlePrefix) · 增益 \(gainText)"
        }

        let finalStage = StageResult(
            kind: .final,
            subtitle: finalSubtitle,
            detail: stage3.detail,
            skipped: stage3.skipped,
            samples: finalSamples,
            levels: AudioDSP.levels(of: finalSamples),
            hops: stage3.hops,
            hopSummary: stage3.hopSummary,
            latencyMs: stage3.latencyMs,
            limiterWarning: finalLimiterWarning)

        let warnings = [stage1.warning, stage2.warning, stage3.warning].compactMap { $0 }
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds - started) / 1_000_000)
        return StageAuditionOutput(
            stages: [rawStage, stage1.stage, stage2.stage, finalStage],
            elapsedMs: elapsedMs,
            warning: warnings.isEmpty ? nil : warnings.joined(separator: " "))
    }

    // MARK: - Stage computation

    private func computeStage1(cleanRaw: [Float], route: NoiseRoute, settings: StageAuditionSettings,
                               selectedModels: ModelFiles?, rate: Int) -> Stage1Output {
        let noiseSamples: [Float]
        let noiseSubtitle: String
        let noiseDetail: String
        let noiseSkipped: Bool
        let noiseLatencyMs: Int?
        var warning: String?

        if route.softwareOn {
            if let files = selectedModels, let stage = noiseStage(for: files) {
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
                AudioDSP.sanitizeAndClampInPlace(&processed)
                noiseSamples = StageAuditionPipeline.alignOutput(
                    processed, expectedCount: cleanRaw.count, leadingDelay: delay)
                noiseSubtitle = modelName
                noiseDetail = delay > 0
                    ? "含语音门控 -20 dB 限幅 · 实时延迟约 40 ms（试听已对齐）"
                    : "含语音门控 -20 dB 限幅 · 分块 \(settings.chunkMs) ms"
                noiseSkipped = false
                noiseLatencyMs = delay > 0 ? 40 : settings.chunkMs
            } else {
                noiseSamples = settings.mode.verifies ? [Float](repeating: 0, count: cleanRaw.count) : cleanRaw
                noiseSubtitle = "降噪模型不可用"
                noiseDetail = settings.mode.verifies ? "开启声纹核验时，降噪模型失败会静音。" : "未能加载降噪模型，暂沿用原始音频。"
                noiseSkipped = true
                noiseLatencyMs = nil
                warning = "降噪模型加载失败。"
            }
        } else {
            noiseSamples = cleanRaw
            noiseSubtitle = settings.noiseReduction == .automatic ? "已跳过（系统语音突显生效）" : "已关闭"
            noiseDetail = "等同于第 0 层原始麦克风"
            noiseSkipped = true
            noiseLatencyMs = 0
        }

        let stage = StageResult(
            kind: .noise,
            subtitle: noiseSubtitle,
            detail: noiseDetail,
            skipped: noiseSkipped,
            samples: noiseSamples,
            levels: AudioDSP.levels(of: noiseSamples),
            hops: [],
            hopSummary: nil,
            latencyMs: noiseLatencyMs,
            limiterWarning: nil)
        return Stage1Output(stage: stage, warning: warning)
    }

    private func computeStage2(cleanRawCount: Int, noiseSamples: [Float], settings: StageAuditionSettings,
                               selectedModels: ModelFiles?, voiceSample: [Float]?,
                               sampleHash: Int?, rate: Int) -> Stage2Output {
        let expected16k = Int((Double(cleanRawCount) * 16000.0 / Double(rate)).rounded())
        var extracted16k: [Float] = []
        let extractionSamples: [Float]
        let extractionSubtitle: String
        let extractionDetail: String
        let extractionSkipped: Bool
        let extractionLatencyMs: Int?
        var extractionFailed = false
        var warning: String?

        if settings.mode.extracts {
            if let sample = voiceSample, let sampleHash, let files = selectedModels,
               let model = extractor(for: files, sample: sample, hash: sampleHash),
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
                AudioDSP.sanitizeAndClampInPlace(&out16k)
                extracted16k = StageAuditionPipeline.alignOutput(
                    out16k, expectedCount: expected16k, leadingDelay: 0)
                var upsampled = up.process(extracted16k)
                AudioDSP.sanitizeAndClampInPlace(&upsampled)
                extractionSamples = StageAuditionPipeline.alignOutput(
                    upsampled, expectedCount: cleanRawCount, leadingDelay: 0)
                extractionSubtitle = modelName
                extractionDetail = "分块 \(chunkMs) ms · 尚未施加输出增益"
                extractionSkipped = false
                extractionLatencyMs = chunkMs
            } else {
                extractionFailed = true
                extractionSamples = settings.mode.verifies ? [Float](repeating: 0, count: cleanRawCount) : noiseSamples
                extractionSubtitle = voiceSample == nil ? "缺少声音样本，未执行提取" : "人声提取模型不可用"
                extractionDetail = voiceSample == nil
                    ? "请先在「录入我的声音」录满 12 秒，再体验提取和核验。"
                    : (settings.mode.verifies ? "开启声纹核验时保持静音。" : "暂沿用上一层音频。")
                extractionSkipped = true
                extractionLatencyMs = nil
                warning = voiceSample == nil ? "尚未录入 12 秒声音样本，无法运行提取和核验。" : "人声提取模型加载失败。"
            }
        } else {
            if settings.mode.verifies {
                let decimator = Decimator3x()
                var raw16k = decimator.process(noiseSamples)
                AudioDSP.sanitizeAndClampInPlace(&raw16k)
                extracted16k = StageAuditionPipeline.alignOutput(
                    raw16k, expectedCount: expected16k, leadingDelay: 0)
            }
            extractionSamples = noiseSamples
            extractionSubtitle = settings.mode.verifies ? "已跳过（仅转 16 kHz 送入核验）" : "已关闭"
            extractionDetail = "等同于上一层音频"
            extractionSkipped = true
            extractionLatencyMs = 0
        }

        let stage = StageResult(
            kind: .extraction,
            subtitle: extractionSubtitle,
            detail: extractionDetail,
            skipped: extractionSkipped,
            samples: extractionSamples,
            levels: AudioDSP.levels(of: extractionSamples),
            hops: [],
            hopSummary: nil,
            latencyMs: extractionLatencyMs,
            limiterWarning: nil)
        return Stage2Output(
            stage: stage,
            extracted16k: extracted16k,
            extractionFailed: extractionFailed,
            warning: warning)
    }

    private func computeStage3(cleanRawCount: Int, noiseSamples: [Float], stage2: Stage2Output,
                               settings: StageAuditionSettings, selectedModels: ModelFiles?,
                               voiceSample: [Float]?, sampleHash: Int?, rate: Int) -> Stage3Output {
        var hops: [SpeakerHop] = []

        if settings.mode.verifies {
            if !stage2.extractionFailed, let sample = voiceSample, let sampleHash, let files = selectedModels,
               let speaker = verifier(for: files, sample: sample, hash: sampleHash) {
                let modelName = files.selection.verification == .lite ? "CAM++ FP16" : "CAM++ FP32"
                let hop = VoiceGate.hop
                let trailingZeros = VoiceGate.delay + hop * 2
                let paddedCount = ((stage2.extracted16k.count + hop - 1) / hop) * hop + trailingZeros
                var input16k = stage2.extracted16k
                input16k.append(contentsOf: repeatElement(0, count: max(0, paddedCount - input16k.count)))
                let realHopCount = max(0, (stage2.extracted16k.count + hop - 1) / hop)
                var preGain48k: [Float] = []
                let subtitlePrefix: String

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
                        gated16k, expectedCount: stage2.extracted16k.count, leadingDelay: VoiceGate.delay)
                    let upsampled = up.process(aligned16k)
                    preGain48k = StageAuditionPipeline.alignOutput(
                        upsampled, expectedCount: cleanRawCount, leadingDelay: 0)
                    subtitlePrefix = "\(modelName) · \(settings.gateMode.title) · 门槛 \(String(format: "%.2f", settings.threshold))"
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
                        gated48k, expectedCount: cleanRawCount, leadingDelay: FullBandVoiceGate.delay48)
                    subtitlePrefix = "\(modelName) · 48 kHz 直通 · \(settings.gateMode.title) · 门槛 \(String(format: "%.2f", settings.threshold))"
                }

                let detail = settings.gateMode == .smooth
                    ? "确认后整句平滑放行（12 ms 淡入淡出，停顿 0.8 s 或连续 3 段明显不符才关）；实时延迟约 480 ms（已对齐）"
                    : "每 160 ms 严格核验，未达标片段直接静音；实时延迟约 480 ms（试听已对齐）"
                return Stage3Output(
                    preGain48k: preGain48k,
                    subtitlePrefix: subtitlePrefix,
                    detail: detail,
                    skipped: false,
                    hops: hops,
                    hopSummary: hops.isEmpty ? nil : StageAuditionPipeline.summarizeHops(hops),
                    latencyMs: 480,
                    warning: nil,
                    isMutedFallback: false)
            } else {
                let warning = (!stage2.extractionFailed && voiceSample != nil) ? "声纹核验模型加载失败。" : nil
                return Stage3Output(
                    preGain48k: [Float](repeating: 0, count: cleanRawCount),
                    subtitlePrefix: voiceSample == nil ? "缺少声音样本，输出保持静音" : "声纹核验不可用，输出保持静音",
                    detail: "与真实运行一致：开启核验但无法验证时不放行原声。",
                    skipped: false,
                    hops: [],
                    hopSummary: nil,
                    latencyMs: nil,
                    warning: warning,
                    isMutedFallback: true)
            }
        } else {
            return Stage3Output(
                preGain48k: stage2.stage.samples,
                subtitlePrefix: "未开启核验",
                detail: "对上一层施加输出增益并软限幅",
                skipped: false,
                hops: [],
                hopSummary: nil,
                latencyMs: 0,
                warning: nil,
                isMutedFallback: false)
        }
    }
}
