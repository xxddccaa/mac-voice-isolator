import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import os
import ServiceManagement
import SwiftUI

@MainActor
final class AudioMeters: ObservableObject {
    @Published private(set) var input: Float = 0
    @Published private(set) var output: Float = 0

    func update(input rawInput: Float, output rawOutput: Float) {
        let nextInput = Self.decay(current: input, sample: rawInput)
        let nextOutput = Self.decay(current: output, sample: rawOutput)
        if nextInput != input { input = nextInput }
        if nextOutput != output { output = nextOutput }
    }

    func reset() {
        if input != 0 { input = 0 }
        if output != 0 { output = 0 }
    }

    private static func decay(current: Float, sample: Float) -> Float {
        let value = max(sample, current * 0.8)
        return value < 0.0001 ? 0 : value
    }
}

@MainActor
final class SpeakerMeter: ObservableObject {
    @Published private(set) var score: Float?
    @Published private(set) var accepted = false

    func update(score nextScore: Float?, accepted nextAccepted: Bool) {
        if score != nextScore { score = nextScore }
        if accepted != nextAccepted { accepted = nextAccepted }
    }

    func reset() {
        if score != nil { score = nil }
        if accepted { accepted = false }
    }
}

@MainActor
final class CpuMeter: ObservableObject {
    @Published private(set) var load: Double = 0

    func update(load nextLoad: Double) {
        if abs(load - nextLoad) >= 0.005 || (nextLoad == 0 && load != 0) {
            load = nextLoad
        }
    }

    func reset() {
        if load != 0 { load = 0 }
    }
}

/// App state, settings and the glue between the UI and the audio pipeline.
@MainActor
final class AppController: ObservableObject {
    // Settings (persisted).
    @Published var isEnabled: Bool { didSet { save(); restart(); preloadVoice() } }
    @Published var noiseReduction: NoiseReductionMode {
        didSet { noiseReduction.save(to: defaults); refreshNoiseRoute() }
    }
    @Published private(set) var mode: VoiceMode { didSet { save(); restart(); preloadVoice() } }
    @Published private(set) var modelSelection = ModelSelection(.standard)
    @Published var threshold: Double { didSet { save(); restart() } }
    @Published var gateMode: VoiceGateMode { didSet { gateMode.save(to: defaults); pushOptions() } }
    @Published var chunkMs: Int { didSet { save(); pushOptions() } }
    @Published var outputGainDB: Double { didSet { save(); pushOptions() } }
    @Published var selectedInputUID: String { didSet { save(); restart() } }
    @Published var handsFreeSilence: Double { didSet { defaults.set(handsFreeSilence, forKey: "handsFreeSilence") } }
    @Published private(set) var handsFreeShortcut: WeTypeShortcutKey = .leftCommand
    @Published private var handsFreeSession = HandsFreeSession()
    var handsFreeEnabled: Bool { handsFreeSession.enabled }
    @Published private(set) var handsFreeMessage: String?

    // Live state.
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var activeInputName = ""
    @Published private(set) var driverInstalled = false
    @Published private(set) var micAllowed = true
    @Published private(set) var modelsFound = true
    @Published private(set) var errorText: String?
    let meters = AudioMeters()
    let cpuMeter = CpuMeter()
    @Published private(set) var hasVoiceSample = false
    let speaker = SpeakerMeter()
    @Published private(set) var isTesting = false
    @Published private(set) var isAuditionRecording = false
    @Published private(set) var auditionProgress: Double = 0
    @Published private(set) var auditionError: String?
    @Published private(set) var dictationResults: [Int: DictationTiming.Result] = [:]
    var dictationRow: Int?
    private var dictationTrial: (row: Int, timing: DictationTiming)?
    /// "Only my voice" was paused because this Mac can't run it in real time.
    @Published private(set) var voicePaused = false
    @Published private(set) var dictationOverloaded = false
    /// True while no call app is using the virtual mic: the real mic is closed.
    @Published private(set) var isIdle = false

    // Enrollment.
    @Published private(set) var isRecording = false
    @Published private(set) var recordProgress: Double = 0
    @Published var enrollMessage: String?
    /// The last recording was saved; the training window shows a clear "done".
    @Published private(set) var enrollSucceeded = false
    @Published private(set) var noiseRoute: NoiseRoute?
    private var micModeObserver: MicrophoneModeObserver?

    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    static let enrollSeconds = 12.0

    private let pipeline = AudioPipeline()
    private let shortcut = WeTypeShortcut()
    private var handsFree = HandsFreeDictation()
    private var handsFreeRetryAt: TimeInterval?
    private var handsFreeWaitingForListener = false
    private var handsFreeOverloaded = false
    private var handsFreeNoReaderTimeouts = 0
    private var handsFreeObservers = Set<AnyCancellable>()
    private var handoff = WeTypeHandoff.clear
    private var listener = HandsFreeDictation.Listener.none
    private let standardModels = ModelFiles.inBundle()
    private let liteModels = ModelFiles.inBundle(profile: .lite)
    private var models: ModelFiles? { ModelFiles.select(modelSelection, standard: standardModels, lite: liteModels) }
    var liteAvailable: Bool { liteModels != nil }
    var auditionVoiceSample: [Float]? { voiceSample }
    var auditionModels: (standard: ModelFiles?, lite: ModelFiles?) { (standardModels, liteModels) }
    var canSwitchModels: Bool {
        !isRecording && !isAuditionRecording && !handsFreeEnabled &&
            (isTesting || (!pipeline.isRunning && usageWatcher?.hasListener != true))
    }
    private var chainStages: [String] {
        var stages: [String] = []
        if noiseRoute?.microphone == .voiceIsolation { stages.append("系统突显") }
        if noiseRoute?.softwareOn ?? (noiseReduction == .always) {
            stages.append(modelSelection.noise == .lite ? "GTCRN" : "DPDFNet2")
        } else if noiseRoute == nil && noiseReduction == .automatic {
            stages.append("自动降噪")
        }
        if isRecording { return stages }
        if mode.extracts { stages.append(modelSelection.extraction == .lite ? "VoxLock x5" : "VoxLock") }
        if mode.verifies { stages.append(modelSelection.verification == .lite ? "CAM++ FP16" : "CAM++ FP32") }
        return stages
    }
    var chainDescription: String {
        let destination = isRecording ? "录入样本" : (isTesting ? "本机试音" : "虚拟输出")
        return (["麦克风"] + chainStages + [destination]).joined(separator: " → ")
    }
    private var trialDescription: String {
        let stages = chainStages
        let filters = stages.isEmpty ? "软件直通" : stages.joined(separator: " → ")
        return mode.verifies ? filters + String(format: " · 门槛 %.2f", threshold) : filters
    }
    private var voiceSample: [Float]?
    private var watcher: AudioDeviceWatcher?
    private var meterTimer: Timer?
    private static let audioLog = Logger(subsystem: "agency.prompt-digital.VoiceIsolator", category: "audio")
    private var lastCounters: (underruns: UInt32, overflows: UInt32, discards: UInt32, inputFrames: UInt64)?
    private var lastBacklogDrops = 0
    private var lastCounterTime = Date()
    private var restartWork: DispatchWorkItem?
    private var usageWatcher: VirtualMicUsageWatcher?
    private var usageWatcherDevice: AudioDeviceID = 0
    private var recordingID: UUID?
    private var auditionCaptureID: UUID?
    private let defaults = UserDefaults.standard

    var menuBarIcon: String {
        if !isEnabled { return "mic.slash" }
        if errorText != nil || !driverInstalled { return "exclamationmark.triangle" }
        if handsFreeEnabled { return handsFree.isSending ? "mic.fill" : "ear" }
        if isIdle { return "waveform.circle" }
        return mode.needsSample && hasVoiceSample ? "person.wave.2.fill" : "waveform.circle.fill"
    }

    /// Orange menu bar icon while "Only my voice" is paused; the panel says why.
    var menuBarIconIsWarning: Bool {
        isEnabled && voicePaused && mode.needsSample && !isIdle
    }

    init() {
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            "isEnabled": true, "verificationThreshold": 0.35,
            "chunkMs": 40, "outputGainDB": 0.0, "selectedInputUID": "",
        ])
        isEnabled = defaults.bool(forKey: "isEnabled")
        noiseReduction = NoiseReductionMode(defaults: defaults)
        mode = VoiceMode(defaults: defaults)
        threshold = defaults.double(forKey: "verificationThreshold")
        gateMode = VoiceGateMode(defaults: defaults)
        chunkMs = defaults.integer(forKey: "chunkMs")
        outputGainDB = defaults.double(forKey: "outputGainDB")
        selectedInputUID = defaults.string(forKey: "selectedInputUID") ?? ""
        let silence = defaults.double(forKey: "handsFreeSilence")
        handsFreeSilence = [0.8, 1.2, 2.0].contains(silence) ? silence : 1.2
        let savedShortcut = WeTypeShortcutKey(defaults: defaults)
        handsFreeShortcut = savedShortcut
        shortcut.key = savedShortcut

        modelSelection = ModelSelection(defaults: defaults, liteAvailable: liteAvailable)
        modelsFound = models?.hasSpeakerModel == true
        voiceSample = VoiceSampleStore.load()
        hasVoiceSample = voiceSample != nil
        preloadVoice()

        watcher = AudioDeviceWatcher { [weak self] in
            Task { @MainActor in self?.devicesChanged() }
        }
        micModeObserver = MicrophoneModeObserver { [weak self] in
            Task { @MainActor in self?.refreshNoiseRoute() }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        observeInterruption(.systemSleep, workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification)
        observeInterruption(.displaySleep, workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification)
        observeInterruption(.inactiveSession, workspace, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        observeInterruption(.lock, DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"),
                            Notification.Name("com.apple.screenIsUnlocked"))
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            self?.shortcut.release()
        }.store(in: &handsFreeObservers)
        let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tickMeters() }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer

        Task {
            await requestMicAccess()
            if CommandLine.arguments.contains("--enroll") { EnrollmentWindow.show(controller: self) }
            if CommandLine.arguments.contains("--dictation-test") { DictationWindow.show(controller: self) }
        }
    }

    private func observeInterruption(_ reason: HandsFreeSession.Interruption, _ center: NotificationCenter,
                                     _ begin: Notification.Name, _ end: Notification.Name) {
        center.publisher(for: begin).map { _ in true }
            .merge(with: center.publisher(for: end).map { _ in false })
            .receive(on: DispatchQueue.main).sink { [weak self] active in
                guard let self, self.handsFreeSession.setInterrupted(reason, active: active) else { return }
                Self.audioLog.notice("HANDS_FREE \(active ? "suspend" : "resume", privacy: .public) \(reason.rawValue, privacy: .public)")
                self.restart()
            }.store(in: &handsFreeObservers)
    }

    // MARK: - Mic permission

    private func requestMicAccess() async {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            micAllowed = true
        case .notDetermined:
            micAllowed = await AVCaptureDevice.requestAccess(for: .audio)
        default:
            micAllowed = false
        }
        restart()
    }

    func openMicPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Pipeline

    private func options(for route: NoiseRoute) -> ProcessingOptions {
        if isAuditionRecording {
            return ProcessingOptions(
                enabled: false,
                removeNoise: false,
                extractVoice: false,
                chunkMs: chunkMs,
                outputGainDB: 0,
                verifySpeaker: false,
                verificationThreshold: Float(threshold),
                verificationGateMode: gateMode)
        }
        return ProcessingOptions(
            enabled: isEnabled,
            removeNoise: route.softwareOn,
            extractVoice: mode.extracts && !isRecording,
            chunkMs: chunkMs,
            outputGainDB: Float(outputGainDB),
            verifySpeaker: mode.verifies && !isRecording,
            verificationThreshold: Float(threshold),
            verificationGateMode: gateMode)
    }

    private func pushOptions() {
        guard let noiseRoute else { return }
        pipeline.processor?.update(options: options(for: noiseRoute))
    }

    private func initialOptions() -> ProcessingOptions {
        let route = noiseReduction.route(for: AVCaptureDevice.activeMicrophoneMode)
        noiseRoute = route
        return options(for: route)
    }

    private func refreshNoiseRoute() {
        guard pipeline.isRunning, let previous = noiseRoute else { return }
        let route = noiseReduction.route(for: AVCaptureDevice.activeMicrophoneMode)
        guard route != previous else { return }
        noiseRoute = route
        dictationTrial?.timing.observeNoise(route)
        if route.softwareOn != previous.softwareOn { pushOptions() }
    }

    func selectChain(_ next: VoiceMode, noise: NoiseReductionMode? = nil) {
        guard canSwitchModels else { return }
        if let noise, noiseReduction != noise { noiseReduction = noise }
        guard mode != next else { return }
        if !next.needsSample { VoiceEngineCache.shared.clear() }
        mode = next
    }

    func selectModels(_ selection: ModelSelection) {
        guard canSwitchModels, selection != modelSelection,
              ModelFiles.select(selection, standard: standardModels, lite: liteModels) != nil else { return }
        modelSelection = selection
        selection.save(to: defaults)
        modelsFound = models?.hasSpeakerModel == true
        restart()
        preloadVoice()
    }

    private func devicesChanged() {
        // Coalesce the bursts of notifications CoreAudio sends.
        restartWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in self?.restartIfNeeded() }
        }
        restartWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    private func restartIfNeeded() {
        let devices = AudioDevices.all()
        inputs = AudioDevices.inputs(in: devices)
        let wanted = AudioDevices.resolveInput(uid: selectedInputUID, from: inputs)
        let virtualPresent = AudioDevices.virtualMic(in: devices) != nil
        let inputChanged = pipeline.isRunning && wanted?.id != pipeline.inputDevice?.id
        if inputChanged || virtualPresent != driverInstalled || (!pipeline.isRunning && (micNeeded() || errorText != nil)) {
            restart()
        }
    }

    private func restart() {
        shortcut.release()
        pipeline.stop()
        noiseRoute = nil
        handsFreeRetryAt = nil
        handsFreeWaitingForListener = false
        handsFreeOverloaded = false
        handsFreeNoReaderTimeouts = 0
        if !isEnabled || !mode.verifies || !hasVoiceSample {
            clearHandsFree("disabled_or_unverified")
        } else if isRecording || isTesting || isAuditionRecording {
            clearHandsFree("local_audio", message: "录入、试音或分层试听已关闭免按键听写，结束后请手动开启。")
        }
        if !handsFreeSession.canListen { shortcut.forgetEditor() }
        handsFree = HandsFreeDictation()
        if handsFreeEnabled { handsFreeMessage = nil }
        dictationTrial = nil
        if recordingID != nil {
            recordingID = nil
            isRecording = false
            enrollMessage = "录入已中断，请确认设备后重录。"
        }
        if auditionCaptureID != nil {
            auditionCaptureID = nil
            isAuditionRecording = false
            auditionProgress = 0
            auditionError = "试听录音已中断，请确认设备后重录。"
        }
        if !isEnabled { isTesting = false }
        speaker.reset()
        voicePaused = false
        dictationOverloaded = false
        meters.reset()
        cpuMeter.reset()
        isIdle = true
        activeInputName = ""
        if handsFreeEnabled && handsFreeSession.isSuspended {
            handsFreeMessage = "免按键已暂停，解锁并返回当前用户后自动恢复。"
            return
        }
        let devices = AudioDevices.all()
        inputs = AudioDevices.inputs(in: devices)
        guard let virtualMic = AudioDevices.virtualMic(in: devices) else {
            usageWatcher = nil
            usageWatcherDevice = 0
            driverInstalled = false
            errorText = PipelineError.noVirtualMic.localizedDescription
            if handsFreeEnabled {
                handsFreeMessage = "免按键已暂停，等待虚拟麦克风恢复。"
                Self.audioLog.notice("HANDS_FREE pause no_virtual_mic")
            }
            return
        }
        driverInstalled = true
        watchUsage(of: virtualMic.id)

        if handsFreeEnabled { micAllowed = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
        guard micAllowed else {
            clearHandsFree("microphone_permission", message: "麦克风权限已关闭，免按键听写已停止。")
            errorText = "Microphone access is off for Mac Voice Isolator."
            return
        }
        guard let input = AudioDevices.resolveInput(uid: selectedInputUID, from: inputs),
              selectedInputUID.isEmpty || input.uid == selectedInputUID else {
            errorText = "所选麦克风未连接，已静音。请重新选择输入设备。"
            if handsFreeEnabled {
                handsFreeMessage = "免按键已暂停，麦克风重新连接后自动恢复。"
                Self.audioLog.notice("HANDS_FREE pause input_disconnected")
            }
            return
        }

        activeInputName = input.name

        guard modelsFound || (!mode.verifies && !isRecording) else {
            clearHandsFree("missing_models", message: "缺少声纹模型，免按键听写已关闭。")
            errorText = "缺少声纹或降噪模型，请重新构建安装。"
            return
        }
        errorText = models == nil ? "AI models are missing from the app bundle." : nil
        guard micNeeded() else {
            if handsFreeEnabled { handsFreeMessage = "等待微信输入法的普通输入框，麦克风未开启。" }
            return
        }
        if handsFreeEnabled {
            guard usageWatcher?.hasListener == false, handoff != .connected else {
                handsFreeWaitingForListener = true
                shortcut.forgetEditor()
                handsFreeMessage = "等待当前收音结束后恢复免按键听写。"
                Self.audioLog.notice("HANDS_FREE pause listener_busy")
                return
            }
            guard WeTypeShortcut.permitted else {
                clearHandsFree("accessibility", message: "辅助功能权限已关闭，免按键听写已停止。")
                return
            }
            if let problem = WeTypeSettings.problem(expected: handsFreeShortcut) {
                if problem == .unavailable {
                    retryHandsFree("wetype_settings_unavailable", "暂时无法读取微信输入法设置，已暂停，稍后自动重试。")
                } else {
                    clearHandsFree("wetype_settings", message: problem.message)
                }
                return
            }
        }

        do {
            let localOnly = isRecording || isTesting || isAuditionRecording
            let sample = !isAuditionRecording && mode.needsSample && !isRecording ? voiceSample : nil
            try pipeline.start(input: input, output: virtualMic, models: models,
                               options: initialOptions, voiceSample: sample,
                               localOnly: localOnly,
                               handsFree: handsFreeEnabled)
            isIdle = false
            if handsFreeEnabled { handsFreeMessage = "正在准备声纹核验…" }
        } catch {
            noiseRoute = nil
            errorText = error.localizedDescription
            if handsFreeEnabled { retryHandsFree("pipeline_start", "麦克风暂时无法启动，免按键已暂停，稍后自动重试。") }
        }
    }

    private func micNeeded() -> Bool {
        if !isEnabled { return false }
        if isRecording || isTesting || isAuditionRecording { return true }
        if handsFreeEnabled { return handsFreeSession.canListen && shortcut.hasEditor }
        if handoff == .connected { return false }
        if mode.needsSample && !hasVoiceSample { return false }
        return usageWatcher?.hasListener == true
    }

    private func watchUsage(of device: AudioDeviceID) {
        guard usageWatcherDevice != device else { return }
        usageWatcherDevice = device
        usageWatcher = VirtualMicUsageWatcher(device: device) { [weak self] in
            Task { @MainActor in
                self?.usageWatcher?.refreshDriver()
                self?.tickMeters(usageNotification: true)
            }
        }
    }

    private func usageChanged() {
        let needed = micNeeded()
        if needed && !pipeline.isRunning {
            let start = ProcessInfo.processInfo.systemUptime
            let row = NSApp.isActive ? dictationRow : nil
            restart()
            if let row, pipeline.isRunning, !isTesting, !isRecording {
                dictationResults[row] = nil
                dictationTrial = (row, DictationTiming(start: start, noise: noiseRoute, chain: trialDescription))
            }
        } else if !needed && pipeline.isRunning && !isRecording {
            if mode.verifies && pipeline.processor?.currentStats().voiceFallback == true {
                dictationOverloaded = true
            }
            finishDictationTrial()
            pipeline.stop()
            noiseRoute = nil
            isIdle = true
            meters.reset()
            cpuMeter.reset()
            voicePaused = false
            speaker.reset()
        }
    }

    func selectHandsFreeShortcut(_ next: WeTypeShortcutKey) {
        guard !handsFreeEnabled, next != handsFreeShortcut else { return }
        let previous = handsFreeShortcut
        handsFreeShortcut = next
        next.save(to: defaults)
        shortcut.key = next
        if case .shortcut = WeTypeSettings.problem(expected: previous) {
            handsFreeMessage = nil
        }
    }

    func setHandsFree(_ enabled: Bool) {
        guard enabled else {
            if handsFreeEnabled {
                clearHandsFree("manual")
                restart()
            }
            return
        }
        guard #available(macOS 14.2, *) else {
            handsFreeMessage = "免按键听写需要 macOS 14.2 或更新版本。"
            return
        }
        guard !handsFreeEnabled, !handsFreeSession.isSuspended, isEnabled, mode.verifies, hasVoiceSample, micAllowed,
              driverInstalled, modelsFound, !isRecording, !isTesting, !isAuditionRecording else { return }
        guard usageWatcher?.hasListener == false, handoff != .connected else {
            handsFreeMessage = "请先结束当前收音，再打开免按键听写。"
            return
        }
        if let problem = WeTypeSettings.problem(expected: handsFreeShortcut) {
            handsFreeMessage = problem.message
            return
        }
        guard WeTypeShortcut.permitted else {
            handsFreeMessage = "请在「隐私与安全性 → 辅助功能」允许 Mac Voice Isolator，再打开此开关。"
            WeTypeShortcut.requestPermission()
            return
        }
        handsFreeSession.enabled = true
        Self.audioLog.notice("HANDS_FREE enabled")
        restart()
    }

    private func clearHandsFree(_ reason: String, message: String? = nil) {
        guard handsFreeEnabled else { return }
        handsFreeSession.enabled = false
        shortcut.forgetEditor()
        handsFreeMessage = message
        Self.audioLog.notice("HANDS_FREE off \(reason, privacy: .public)")
    }

    private func disableHandsFree(_ reason: String, _ message: String) {
        clearHandsFree(reason, message: message)
        restart()
    }

    private func retryHandsFree(_ reason: String, _ message: String) {
        handsFreeMessage = message
        handsFreeRetryAt = ProcessInfo.processInfo.systemUptime + 3
        Self.audioLog.notice("HANDS_FREE pause \(reason, privacy: .public)")
    }

    private func pauseHandsFreeForRetry(_ reason: String, _ message: String) {
        shortcut.release()
        restart()
        guard handsFreeEnabled, !handsFreeSession.isSuspended, handsFreeRetryAt == nil,
              !handsFreeWaitingForListener, driverInstalled, errorText == nil, pipeline.isRunning else { return }
        pipeline.stop()
        noiseRoute = nil
        isIdle = true
        activeInputName = ""
        retryHandsFree(reason, message)
    }

    @available(macOS 14.2, *)
    private func updateReaders() {
        var weType = false
        listener = .none
        if let usageWatcher, usageWatcher.hasListener {
            let readers = usageWatcher.readers(for: WeTypeShortcut.bundleID)
            weType = readers.present
            listener = readers.exclusive ? .weType : .other
        }
        handoff.observe(weTypeReading: weType, manualKeyDown: weType && !handsFree.isAutomatic && shortcut.manualKeyDown)
    }

    private func tickHandsFree(stats: Processor.Stats, output: Float) {
        guard stats.modelError == nil else {
            disableHandsFree("model_error", "声纹核验不可用，免按键听写已关闭。")
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if stats.voiceFallback {
            shortcut.release()
            do {
                try pipeline.closeDictationOutput()
            } catch {
                pauseHandsFreeForRetry("pipeline_io_error", "虚拟麦克风暂时启动或停止失败，免按键已暂停，稍后自动重试。")
                return
            }
            if !handsFreeOverloaded {
                handsFreeOverloaded = true
                handsFreeNoReaderTimeouts = 0
                handsFree.recover(now: now)
                Self.audioLog.notice("HANDS_FREE suspend overload")
            }
            handsFreeMessage = "处理跟不上，免按键已暂停，等待恢复。"
            return
        }
        if handsFreeOverloaded {
            handsFreeOverloaded = false
            handsFreeMessage = nil
            Self.audioLog.notice("HANDS_FREE resume overload")
        }
        let speech = stats.voiceActive && stats.hasQueuedSpeech
        if handsFree.shouldTrimPreRoll(speech: speech) {
            pipeline.keepPreRoll()
        }
        let action = handsFree.update(now: now, listener: listener, speech: speech, output: output,
                                     focused: shortcut.hasEditor, silence: handsFreeSilence,
                                     manualKeyDown: listener == .weType && handoff == .clear && shortcut.manualKeyDown)
        do {
            switch action {
            case .none:
                if handsFree.isWaiting && !handsFree.isRecovering && !speech {
                    let message = !stats.voiceActive ? "正在准备声纹核验…" :
                        (listener == .other ? "其他应用正在收音，自动听写暂停。" : nil)
                    if handsFreeMessage != message { handsFreeMessage = message }
                }
            case .press:
                if let problem = WeTypeSettings.problem(expected: handsFreeShortcut) {
                    if problem == .unavailable {
                        Self.audioLog.notice("HANDS_FREE pause wetype_settings_unavailable")
                        restart()
                    } else {
                        disableHandsFree("wetype_settings", problem.message)
                    }
                    return
                }
                guard shortcut.press() else {
                    handsFree.cancel(now: now)
                    try pipeline.closeDictationOutput()
                    handsFreeMessage = "请切到微信输入法，点击普通输入框后再说。"
                    return
                }
                handoff = .pending
                handsFreeMessage = "已确认声纹，等待微信收音…"
            case .open:
                handsFreeNoReaderTimeouts = 0
                if !handsFree.isAutomatic { try pipeline.closeDictationOutput() }
                try pipeline.startOutput()
                handsFreeMessage = handsFree.isAutomatic ? "微信正在听写，停顿后自动结束。" : "正在手动听写，松键结束。"
            case .finish:
                shortcut.release()
                try pipeline.closeDictationOutput()
                handsFreeMessage = nil
            case .timeout:
                shortcut.release()
                try pipeline.closeDictationOutput()
                if listener == .weType {
                    handsFreeNoReaderTimeouts = 0
                    handsFreeMessage = "松键后微信仍在收音，已静音，等待微信结束后恢复。"
                    Self.audioLog.notice("HANDS_FREE recover late_release")
                } else {
                    handsFreeNoReaderTimeouts += 1
                    if handsFreeNoReaderTimeouts >= 3 {
                        disableHandsFree("repeated_no_reader", "微信连续 3 次未开始收音，已关闭免按键听写。请检查快捷键、音源和辅助功能权限。")
                        return
                    }
                    handsFreeMessage = "微信没有开始收音，已松键，稍后可继续说话。"
                    Self.audioLog.notice("HANDS_FREE recover no_reader")
                }
            }
        } catch {
            pauseHandsFreeForRetry("pipeline_io_error", "虚拟麦克风暂时启动或停止失败，免按键已暂停，稍后自动重试。")
        }
    }

    func clearDictationTrials() {
        dictationRow = nil
        dictationTrial = nil
        dictationResults.removeAll()
    }

    private func finishDictationTrial() {
        guard var trial = dictationTrial else { return }
        dictationTrial = nil
        let end = ProcessInfo.processInfo.systemUptime
        let levels = pipeline.takeLevels()
        trial.timing.observe(at: end, input: levels.input, output: levels.output)
        let counters = pipeline.counters
        let drops = pipeline.processor?.currentStats().backlogDrops ?? 0
        let glitches = Int(counters.underruns) + Int(counters.overflows) + Int(counters.discards) + drops
        let result = trial.timing.finish(at: end, glitches: glitches)
        guard result.durationMs >= 200 else { return }
        dictationResults[trial.row] = result
        let line = "row=\(trial.row + 1) duration=\(result.durationMs) first=\(result.firstOutputMs ?? -1) inputTail=\(result.inputTailMs ?? -1) outputTail=\(result.outputTailMs ?? -1) glitches=\(glitches)"
        Self.audioLog.notice("DICTATION_MS \(line, privacy: .public)")
    }

    func enrollmentWindowOpened() {
        if !isRecording {
            // A message from an earlier session would read as this one's result.
            enrollMessage = nil
            enrollSucceeded = false
        }
    }

    func enrollmentWindowClosed() {
        if isRecording { cancelEnrollment() }
        if isTesting { toggleLocalTest() }
    }

    func toggleLocalTest() {
        guard !isRecording, !isAuditionRecording, hasVoiceSample else { return }
        isTesting.toggle()
        restart()
        if !pipeline.isRunning { isTesting = false }
    }

    // MARK: - Stage audition

    func auditionSettingsSnapshot() -> StageAuditionSettings {
        StageAuditionSettings(
            noiseReduction: noiseReduction,
            mode: mode,
            modelSelection: modelSelection,
            threshold: threshold,
            gateMode: gateMode,
            chunkMs: chunkMs,
            outputGainDB: outputGainDB)
    }

    @discardableResult
    func applyAuditionSettings(_ settings: StageAuditionSettings) -> Bool {
        guard canSwitchModels else { return false }
        if ModelFiles.select(settings.modelSelection, standard: standardModels, lite: liteModels) != nil,
           settings.modelSelection != modelSelection {
            modelSelection = settings.modelSelection
            settings.modelSelection.save(to: defaults)
            modelsFound = models?.hasSpeakerModel == true
        }
        if noiseReduction != settings.noiseReduction { noiseReduction = settings.noiseReduction }
        if chunkMs != settings.chunkMs { chunkMs = settings.chunkMs }
        if outputGainDB != settings.outputGainDB { outputGainDB = settings.outputGainDB }
        if gateMode != settings.gateMode { gateMode = settings.gateMode }
        if threshold != settings.threshold { threshold = settings.threshold }
        if mode != settings.mode {
            if !settings.mode.needsSample { VoiceEngineCache.shared.clear() }
            mode = settings.mode
        } else {
            preloadVoice()
        }
        return true
    }

    func startAuditionCapture(completion: @escaping ([Float], AVCaptureDevice.MicrophoneMode, String) -> Void) {
        guard !isRecording, !isAuditionRecording, isEnabled else { return }
        isTesting = false
        isAuditionRecording = true
        auditionProgress = 0
        auditionError = nil
        restart()
        guard let processor = pipeline.processor, let mic = pipeline.inputDevice else {
            isAuditionRecording = false
            auditionError = errorText ?? "麦克风未就绪，请检查权限和设备。"
            restart()
            return
        }
        let micMode = AVCaptureDevice.activeMicrophoneMode
        let deviceName = mic.name
        let token = UUID()
        auditionCaptureID = token
        processor.capture(seconds: StageAuditionController.maxSeconds) { [weak self] progress in
            Task { @MainActor in
                if self?.auditionCaptureID == token { self?.auditionProgress = progress }
            }
        } completion: { [weak self] samples in
            Task { @MainActor in
                guard let self, self.auditionCaptureID == token else { return }
                self.auditionCaptureID = nil
                self.isAuditionRecording = false
                self.auditionProgress = 0
                self.restart()
                completion(samples, micMode, deviceName)
            }
        }
    }

    func finishAuditionCapture() {
        guard isAuditionRecording else { return }
        pipeline.processor?.finishCaptureEarly()
    }

    func cancelAuditionCapture() {
        guard isAuditionRecording || auditionCaptureID != nil else { return }
        pipeline.processor?.cancelCapture()
        auditionCaptureID = nil
        isAuditionRecording = false
        auditionProgress = 0
        auditionError = nil
        restart()
    }

    func auditionWindowClosed() {
        cancelAuditionCapture()
    }

    /// Once a second while audio runs: mic frames per second and the glitch
    /// counters. Logged as a notice when one moved, else at debug level:
    /// `/usr/bin/log stream --level debug --predicate 'category == "audio"'`.
    private func logGlitches() {
        guard pipeline.processor != nil else { lastCounters = nil; return }
        let now = Date()
        guard now.timeIntervalSince(lastCounterTime) >= 1 else { return }
        let c = pipeline.counters
        let drops = pipeline.processor?.currentStats().backlogDrops ?? 0
        if let last = lastCounters, c.inputFrames >= last.inputFrames, c.underruns >= last.underruns,
           c.overflows >= last.overflows, c.discards >= last.discards, drops >= lastBacklogDrops {
            let dt = now.timeIntervalSince(lastCounterTime)
            let rate = Double(c.inputFrames &- last.inputFrames) / dt
            let du = c.underruns &- last.underruns, dov = c.overflows &- last.overflows
            let dd = c.discards &- last.discards, db = drops - lastBacklogDrops
            let line = "mic \(Int(rate))/s underruns +\(du) overflows +\(dov) discards +\(dd) backlogDrops +\(db)"
            if du + dov + dd > 0 || db > 0 {
                Self.audioLog.notice("GLITCH \(line, privacy: .public)")
            } else {
                Self.audioLog.debug("\(line, privacy: .public)")
            }
        }
        lastCounters = c
        lastBacklogDrops = drops
        lastCounterTime = now
    }

    func openMicModePicker() {
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }

    private func tickMeters(usageNotification: Bool = false) {
        let changed = usageWatcher?.refreshListener() == true
        let previousHandoff = handoff
        if #available(macOS 14.2, *), handsFreeEnabled || handoff != .clear { updateReaders() }
        if handsFreeEnabled {
            if handsFreeSession.isSuspended { return }
            if let retryAt = handsFreeRetryAt {
                if ProcessInfo.processInfo.systemUptime >= retryAt {
                    _ = shortcut.refreshEditor()
                    restart()
                }
                return
            }
            if handsFreeWaitingForListener {
                guard usageWatcher?.hasListener == false, handoff != .connected else { return }
                _ = shortcut.refreshEditor()
                restart()
                return
            }
            if !pipeline.isRunning && (!driverInstalled || errorText != nil) { return }
            guard WeTypeShortcut.permitted else {
                disableHandsFree("accessibility", "辅助功能权限已关闭，免按键听写已停止。")
                return
            }
            if shortcut.refreshEditor() {
                restart()
                return
            }
        } else if changed || usageNotification || previousHandoff != handoff {
            usageChanged()
        }
        logGlitches()
        guard pipeline.isRunning else { return }
        let levels = pipeline.takeLevels()
        dictationTrial?.timing.observe(at: ProcessInfo.processInfo.systemUptime, input: levels.input, output: levels.output)
        // Smooth falloff for the meters without invalidating the whole panel.
        meters.update(input: levels.input, output: levels.output)
        if let stats = pipeline.processor?.currentStats() {
            if handsFreeEnabled {
                tickHandsFree(stats: stats, output: levels.output)
                if !handsFreeEnabled { return }
            }
            cpuMeter.update(load: stats.load)
            speaker.update(score: stats.speakerScore, accepted: stats.speakerAccepted)
            if voicePaused != stats.voiceFallback { voicePaused = stats.voiceFallback }
            if mode.verifies && stats.voiceFallback && !isTesting && !dictationOverloaded {
                dictationOverloaded = true
            }
            if let modelError = stats.modelError, errorText == nil {
                errorText = modelError
            }
        } else if voicePaused {
            voicePaused = false
        }
    }

    // MARK: - Voice enrollment

    func startEnrollment() {
        guard !isRecording, !isAuditionRecording, isEnabled else { return }
        isTesting = false
        isRecording = true
        recordProgress = 0
        enrollMessage = nil
        enrollSucceeded = false
        restart()
        guard let processor = pipeline.processor, models != nil else {
            isRecording = false
            enrollMessage = errorText ?? "麦克风或模型未就绪，请检查权限和设备。"
            restart()
            return
        }
        let token = UUID()
        recordingID = token
        processor.capture(seconds: Self.enrollSeconds) { [weak self] progress in
            Task { @MainActor in
                if self?.recordingID == token { self?.recordProgress = progress }
            }
        } completion: { [weak self] samples in
            Task { @MainActor in await self?.finishEnrollment(samples, token: token) }
        }
    }

    func cancelEnrollment() {
        pipeline.processor?.cancelCapture()
        recordingID = nil
        isRecording = false
        recordProgress = 0
        restart()
    }

    private func finishEnrollment(_ samples: [Float], token: UUID) async {
        guard recordingID == token, let model = models?.speaker else { return }
        let issue = await Task.detached(priority: .userInitiated) { () -> String? in
            let rms = sqrt(samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(max(1, samples.count)))
            guard rms > 0.005 else { return "声音太轻，请靠近麦克风后重录。" }
            guard let verifier = SpeakerVerifier(model: model, sample: samples) else {
                return "声纹模型不可用，请检查模型文件。"
            }
            guard verifier.consistentEnrollment(samples) else {
                return "三段声音不够一致，可能有其他人说话或停顿太久。请靠近麦克风重录。"
            }
            return nil
        }.value
        guard recordingID == token else { return }
        recordingID = nil
        isRecording = false
        if let issue {
            enrollMessage = issue
            restart()
            return
        }
        do {
            try VoiceSampleStore.save(samples)
            voiceSample = samples
            hasVoiceSample = true
            let enrolledMode: VoiceMode = mode.needsSample ? mode : .verified
            mode = enrolledMode
            enrollSucceeded = true
            enrollMessage = "样本已保存在本机，已按所选链路启用。"
        } catch {
            enrollMessage = "无法保存声音样本：\(error.localizedDescription)"
            restart()
        }
    }

    /// Loads the voice model ahead of the next call, so it starts in voice
    /// mode from the first sample instead of switching (and gapping) mid-call.
    private func preloadVoice() {
        guard isEnabled, mode.needsSample, let sample = voiceSample else { return }
        VoiceEngineCache.shared.preload(sample: sample, models: models, mode: mode)
    }

    func deleteVoiceSample() {
        isTesting = false
        do {
            try VoiceSampleStore.delete()
        } catch {
            enrollMessage = "无法删除声音样本：\(error.localizedDescription)"
            restart()
            return
        }
        VoiceEngineCache.shared.clear()
        voiceSample = nil
        hasVoiceSample = false
        enrollSucceeded = false
        enrollMessage = nil
        mode = .verified
    }

    // MARK: - Settings

    private func save() {
        defaults.set(isEnabled, forKey: "isEnabled")
        defaults.set(mode.rawValue, forKey: "voiceMode")
        defaults.set(threshold, forKey: "verificationThreshold")
        defaults.set(chunkMs, forKey: "chunkMs")
        defaults.set(outputGainDB, forKey: "outputGainDB")
        defaults.set(selectedInputUID, forKey: "selectedInputUID")
    }

    private func setLaunchAtLogin(_ on: Bool) {
        do {
            if on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            errorText = "Couldn't change Launch at Login: \(error.localizedDescription)"
        }
    }
}

/// The enrolled voice, kept locally as raw 48 kHz float samples.
enum VoiceSampleStore {
    static var url: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VoiceIsolator", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("voice-sample-48k.f32")
    }

    static func load() -> [Float]? {
        guard let data = try? Data(contentsOf: url), data.count >= 4 * 48000 * 3 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    static func save(_ samples: [Float]) throws {
        let data = samples.withUnsafeBufferPointer { Data(buffer: $0) }
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.deletingLastPathComponent().path)
        try data.write(to: url, options: .atomic)
    }

    static func delete() throws {
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
}
