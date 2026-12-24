import AppKit
import Combine
import Foundation
import VoiceIsolatorCore

// MARK: - Hands-free WeType dictation

extension AppController {
    func setupHandsFreeObservers() {
        let workspace = NSWorkspace.shared.notificationCenter
        observeInterruption(.systemSleep, workspace, NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification)
        observeInterruption(.displaySleep, workspace, NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification)
        observeInterruption(.inactiveSession, workspace, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        observeInterruption(.lock, DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsLocked"),
                            Notification.Name("com.apple.screenIsUnlocked"))
        workspace.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.pollHandsFreeEditor()
            }
            .store(in: &handsFreeObservers)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification).sink { [weak self] _ in
            self?.shortcut.release()
        }.store(in: &handsFreeObservers)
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

    func pollHandsFreeEditor() {
        guard handsFreeEnabled, !handsFreeSession.isSuspended, handsFreeRetryAt == nil,
              !handsFreeWaitingForListener, driverInstalled, errorText == nil || pipeline.isRunning,
              WeTypeShortcut.permitted else { return }
        shortcut.refreshEditorAsync { [weak self] in
            guard let self, self.handsFreeEnabled, !self.handsFreeSession.isSuspended,
                  self.handsFreeRetryAt == nil, !self.handsFreeWaitingForListener else { return }
            self.restart()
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

    func clearHandsFree(_ reason: String, message: String? = nil) {
        guard handsFreeEnabled else { return }
        handsFreeSession.enabled = false
        shortcut.forgetEditor()
        handsFreeMessage = message
        Self.audioLog.notice("HANDS_FREE off \(reason, privacy: .public)")
    }

    func disableHandsFree(_ reason: String, _ message: String) {
        clearHandsFree(reason, message: message)
        restart()
    }

    func retryHandsFree(_ reason: String, _ message: String) {
        handsFreeMessage = message
        handsFreeRetryAt = ProcessInfo.processInfo.systemUptime + 3
        Self.audioLog.notice("HANDS_FREE pause \(reason, privacy: .public)")
    }

    func pauseHandsFreeForRetry(_ reason: String, _ message: String) {
        shortcut.release()
        restart()
        guard handsFreeEnabled, !handsFreeSession.isSuspended, handsFreeRetryAt == nil,
              !handsFreeWaitingForListener, driverInstalled, errorText == nil, pipeline.isRunning else { return }
        pipeline.stop()
        noiseRoute = nil
        isIdle = true
        activeInputName = ""
        retryHandsFree(reason, message)
        updateMeterTimer()
    }

    @available(macOS 14.2, *)
    func updateReaders() {
        var weType = false
        listener = .none
        if let usageWatcher, usageWatcher.hasListener {
            let readers = usageWatcher.readers(for: WeTypeShortcut.bundleID)
            weType = readers.present
            listener = readers.exclusive ? .weType : .other
        }
        handoff.observe(weTypeReading: weType, manualKeyDown: weType && !handsFree.isAutomatic && shortcut.manualKeyDown)
    }

    func tickHandsFree(stats: Processor.Stats, output: Float) {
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
}
