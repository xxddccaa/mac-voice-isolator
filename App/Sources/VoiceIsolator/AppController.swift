import AppKit
import AVFoundation
import Combine
import CoreAudio
import Foundation
import os
import ServiceManagement
import SwiftUI
import VoiceIsolatorCore

/// App state, settings and the glue between the UI and the audio pipeline.
@MainActor
final class AppController: ObservableObject {
    // Settings (persisted).
    @Published var isEnabled: Bool {
        didSet {
            guard !suppressSettingEffects else { return }
            save(); restart(); preloadVoice()
        }
    }
    @Published var noiseReduction: NoiseReductionMode {
        didSet {
            guard !suppressSettingEffects else { return }
            noiseReduction.save(to: defaults); refreshNoiseRoute()
        }
    }
    @Published var mode: VoiceMode {
        didSet {
            guard !suppressSettingEffects else { return }
            save(); restart(); preloadVoice()
        }
    }
    @Published var modelSelection = ModelSelection(.standard)
    @Published var threshold: Double {
        didSet {
            guard !suppressSettingEffects else { return }
            save(); pushOptions()
        }
    }
    @Published var gateMode: VoiceGateMode {
        didSet {
            guard !suppressSettingEffects else { return }
            gateMode.save(to: defaults); pushOptions()
        }
    }
    @Published var chunkMs: Int {
        didSet {
            guard !suppressSettingEffects else { return }
            save(); pushOptions()
        }
    }
    @Published var outputGainDB: Double {
        didSet {
            guard !suppressSettingEffects else { return }
            save(); pushOptions()
        }
    }
    @Published var selectedInputUID: String {
        didSet {
            guard !suppressSettingEffects else { return }
            save(); restart()
        }
    }
    @Published var handsFreeSilence: Double {
        didSet { defaults.set(handsFreeSilence, forKey: "handsFreeSilence") }
    }
    @Published var handsFreeShortcut: WeTypeShortcutKey = .leftCommand
    @Published var handsFreeSession = HandsFreeSession()
    var handsFreeEnabled: Bool { handsFreeSession.enabled }
    @Published var handsFreeMessage: String?

    // Live state.
    @Published private(set) var inputs: [AudioDevice] = []
    @Published var activeInputName = ""
    @Published private(set) var driverInstalled = false
    @Published private(set) var micAllowed = true
    @Published var modelsFound = true
    @Published var errorText: String?
    let meters = AudioMeters()
    let cpuMeter = CpuMeter()
    @Published var hasVoiceSample = false
    let speaker = SpeakerMeter()
    @Published var isTesting = false
    @Published var isAuditionRecording = false
    @Published var auditionProgress: Double = 0
    @Published var auditionError: String?
    @Published var dictationResults: [Int: DictationTiming.Result] = [:]
    var dictationRow: Int?
    var dictationTrial: (row: Int, timing: DictationTiming)?
    /// "Only my voice" was paused because this Mac can't run it in real time.
    @Published private(set) var voicePaused = false
    @Published private(set) var dictationOverloaded = false
    /// True while no call app is using the virtual mic: the real mic is closed.
    @Published var isIdle = false

    // Enrollment.
    @Published var isRecording = false
    @Published var recordProgress: Double = 0
    @Published var enrollMessage: String?
    /// The last recording was saved; the training window shows a clear "done".
    @Published var enrollSucceeded = false
    @Published var noiseRoute: NoiseRoute?
    private var micModeObserver: MicrophoneModeObserver?

    @Published var launchAtLogin: Bool = SMAppService.mainApp.status == .enabled {
        didSet { setLaunchAtLogin(launchAtLogin) }
    }

    static let enrollSeconds = 12.0
    static let audioLog = Logger(subsystem: "agency.prompt-digital.VoiceIsolator", category: "audio")

    let pipeline = AudioPipeline()
    let shortcut = WeTypeShortcut()
    var handsFree = HandsFreeDictation()
    var handsFreeRetryAt: TimeInterval?
    var handsFreeWaitingForListener = false
    var handsFreeOverloaded = false
    var handsFreeNoReaderTimeouts = 0
    var handsFreeObservers = Set<AnyCancellable>()
    var handoff = WeTypeHandoff.clear
    var listener = HandsFreeDictation.Listener.none
    let standardModels = ModelFiles.inBundle()
    let liteModels = ModelFiles.inBundle(profile: .lite)
    var models: ModelFiles? { ModelFiles.select(modelSelection, standard: standardModels, lite: liteModels) }
    var liteAvailable: Bool { liteModels != nil }
    var auditionVoiceSample: [Float]? { voiceSample }
    var auditionModels: (standard: ModelFiles?, lite: ModelFiles?) { (standardModels, liteModels) }
    var canSwitchModels: Bool {
        !isRecording && !isAuditionRecording && !handsFreeEnabled &&
            (isTesting || (!pipeline.isRunning && usageWatcher?.hasListener != true))
    }
    var chainStages: [String] {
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
    var trialDescription: String {
        let stages = chainStages
        let filters = stages.isEmpty ? "软件直通" : stages.joined(separator: " → ")
        return mode.verifies ? filters + String(format: " · 门槛 %.2f", threshold) : filters
    }
    var voiceSample: [Float]?
    private var watcher: AudioDeviceWatcher?
    private var meterTimer: Timer?
    private var editorPollTick = 0
    private var lastCounters: (underruns: UInt32, overflows: UInt32, discards: UInt32, inputFrames: UInt64)?
    private var lastBacklogDrops = 0
    private var lastCounterTime = Date()
    private var restartWork: DispatchWorkItem?
    var usageWatcher: VirtualMicUsageWatcher?
    private var usageWatcherDevice: AudioDeviceID = 0
    var recordingID: UUID?
    var auditionCaptureID: UUID?
    var suppressSettingEffects = false
    let defaults = UserDefaults.standard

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
        setupHandsFreeObservers()

        Task {
            await requestMicAccess()
            if CommandLine.arguments.contains("--enroll") { EnrollmentWindow.show(controller: self) }
            if CommandLine.arguments.contains("--dictation-test") { DictationWindow.show(controller: self) }
        }
    }

    deinit {
        meterTimer?.invalidate()
    }

    // MARK: - Meter timer lifecycle

    /// Runs the 15 Hz meter/state timer only when audio is running, hands-free
    /// actively needs polling, a WeType handoff is connected, or another app is
    /// using the virtual mic. Keeps idle / locked / asleep wakeups at 0.
    func updateMeterTimer() {
        let handsFreeNeedsTimer = handsFreeEnabled && !handsFreeSession.isSuspended &&
            (pipeline.isRunning || handsFreeRetryAt != nil || handsFreeWaitingForListener ||
             (driverInstalled && errorText == nil))
        let needsTimer = pipeline.isRunning || handsFreeNeedsTimer ||
            handoff == .connected || usageWatcher?.isDriverBusy == true
        if needsTimer, meterTimer == nil {
            editorPollTick = 0
            let timer = Timer(timeInterval: 1.0 / 15, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickMeters() }
            }
            RunLoop.main.add(timer, forMode: .common)
            meterTimer = timer
        } else if !needsTimer, let timer = meterTimer {
            timer.invalidate()
            meterTimer = nil
        }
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

    func pushOptions() {
        guard let noiseRoute else { return }
        pipeline.processor?.update(options: options(for: noiseRoute))
    }

    private func initialOptions() -> ProcessingOptions {
        let route = noiseReduction.route(for: AVCaptureDevice.activeMicrophoneMode)
        noiseRoute = route
        return options(for: route)
    }

    func refreshNoiseRoute() {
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

    func restart() {
        defer { updateMeterTimer() }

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
            errorText = "麦克风权限未开启，请在系统设置中允许访问。"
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
        errorText = models == nil ? "应用包内缺少 AI 模型文件，请重新构建安装。" : nil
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

    func micNeeded() -> Bool {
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
            updateMeterTimer()
        }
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

    func tickMeters(usageNotification: Bool = false) {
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
            // Poll focused AX editor off the main thread immediately on activation
            // and at ~3.75 Hz (every 4th tick) as a fallback for in-app focus changes.
            if editorPollTick == 0 {
                pollHandsFreeEditor()
            }
            editorPollTick = (editorPollTick + 1) % 4
        } else if changed || usageNotification || previousHandoff != handoff {
            usageChanged()
            updateMeterTimer()
        } else if !pipeline.isRunning {
            updateMeterTimer()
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

    /// Loads the voice model ahead of the next call, so it starts in voice
    /// mode from the first sample instead of switching (and gapping) mid-call.
    func preloadVoice() {
        guard isEnabled, mode.needsSample, let sample = voiceSample else { return }
        VoiceEngineCache.shared.preload(sample: sample, models: models, mode: mode)
    }

    // MARK: - Settings

    func save() {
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
            errorText = "无法更改登录时启动设置：\(error.localizedDescription)"
        }
    }
}
