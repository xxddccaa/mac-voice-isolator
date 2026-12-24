import AVFoundation
import Foundation
import VoiceIsolatorCore

// MARK: - Dictation timing, voice enrollment and stage audition capture

extension AppController {
    func clearDictationTrials() {
        dictationRow = nil
        dictationTrial = nil
        dictationResults.removeAll()
    }

    func finishDictationTrial() {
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

    // MARK: - Enrollment & local test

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
        let modelsChanged = ModelFiles.select(settings.modelSelection, standard: standardModels, lite: liteModels) != nil
            && settings.modelSelection != modelSelection
        let noiseChanged = noiseReduction != settings.noiseReduction
        let modeChanged = mode != settings.mode
        let gateChanged = gateMode != settings.gateMode
        let optionsChanged = chunkMs != settings.chunkMs || outputGainDB != settings.outputGainDB
            || threshold != settings.threshold || gateChanged

        suppressSettingEffects = true
        if modelsChanged {
            modelSelection = settings.modelSelection
            settings.modelSelection.save(to: defaults)
            modelsFound = models?.hasSpeakerModel == true
        }
        if noiseChanged {
            noiseReduction = settings.noiseReduction
            noiseReduction.save(to: defaults)
        }
        if gateChanged {
            gateMode = settings.gateMode
            gateMode.save(to: defaults)
        }
        chunkMs = settings.chunkMs
        outputGainDB = settings.outputGainDB
        threshold = settings.threshold
        if modeChanged {
            if !settings.mode.needsSample { VoiceEngineCache.shared.clear() }
            mode = settings.mode
        }
        suppressSettingEffects = false

        save()
        if modelsChanged || modeChanged {
            restart()
            preloadVoice()
        } else {
            if noiseChanged { refreshNoiseRoute() }
            if optionsChanged { pushOptions() }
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
}
