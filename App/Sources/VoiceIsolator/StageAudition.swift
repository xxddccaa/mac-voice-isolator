import AppKit
import AVFoundation
import Foundation
import VoiceIsolatorCore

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
        processor.cancelPending()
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
            raw: raw, microphoneMode: micMode, settings: snapshot,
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
            MainActor.assumeIsolated {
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
