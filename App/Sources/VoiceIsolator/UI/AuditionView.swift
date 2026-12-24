import SwiftUI
import VoiceIsolatorCore

struct AuditionView: View {
    @EnvironmentObject var c: AppController
    @ObservedObject var audition: StageAuditionController

    private var currentDiffers: Bool {
        audition.settings != c.auditionSettingsSnapshot()
    }

    private func stageModel(_ key: WritableKeyPath<ModelSelection, ModelProfile>) -> Binding<ModelProfile> {
        Binding(
            get: { audition.settings.modelSelection[keyPath: key] },
            set: { profile in
                audition.settings.modelSelection[keyPath: key] = profile
                audition.reprocess(controller: c)
            })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("分层试听").font(.title2.bold())
                    Text("录一句话并自动保存在本机（Application Support，权限 0600，不进 Git、不发往微信输入法），以后打开可直接复用同一段录音测试算法。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("录音目录…") { audition.openStorageDirectory() }.buttonStyle(.link)
                Button("系统模式…") { c.openMicModePicker() }.buttonStyle(.link)
            }

            // Capture bar.
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if c.isAuditionRecording {
                        Button("停止并保存") { audition.stopRecording(controller: c) }
                            .keyboardShortcut(.defaultAction)
                        Button("取消") { audition.clearMemory(controller: c) }
                    } else {
                        Button("录新一句（最长 12 秒）") {
                            audition.startRecording(controller: c)
                        }
                        .disabled(!c.isEnabled || !c.micAllowed || !c.driverInstalled || c.isRecording || audition.isProcessing)
                        if audition.selectedClipID != nil {
                            Button("删除当前", role: .destructive) { audition.deleteSelectedClip(controller: c) }
                                .disabled(audition.isProcessing)
                        }
                    }
                    Spacer()
                    if audition.hasRecording {
                        Text(String(format: "当前 %.1f 秒", audition.recordingDurationSec) +
                             (audition.captureDeviceName.isEmpty ? "" : " · \(audition.captureDeviceName)"))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    } else if c.handsFreeEnabled {
                        Text("开始录音时会先关闭免按键听写")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                if !audition.savedClips.isEmpty && !c.isAuditionRecording {
                    Picker("已保存录音", selection: Binding(
                        get: { audition.selectedClipID ?? audition.savedClips.first?.id },
                        set: { id in
                            if let id { audition.selectClip(id, controller: c) }
                        })) {
                        ForEach(audition.savedClips) { clip in
                            Text(String(format: "%@（%.1f 秒）", clip.name, clip.durationSec))
                                .tag(UUID?.some(clip.id))
                        }
                    }
                    .disabled(audition.isProcessing)
                }
                if c.isAuditionRecording {
                    LiveLevelRow(label: "麦克风", meters: c.meters, kind: .input)
                    ProgressView(value: c.auditionProgress) {
                        Text("正在录音，请说一句话（可随时点“停止并生成各层”）… 还剩 \(recordSecondsLeft) 秒")
                            .font(.caption)
                    }
                }
                if let error = audition.errorMessage ?? c.auditionError {
                    Text(error).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
                if !c.hasVoiceSample {
                    Text("尚未录入 12 秒声音样本：可试听「原始麦克风」与「软件降噪后」，录入后可体验提取与声纹核验。")
                        .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))

            // Draft settings controls (re-run on the same utterance without touching daily prefs).
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("试听参数（改完自动重算同一句）").font(.subheadline.weight(.medium))
                    Spacer()
                    if let applied = audition.appliedMessage {
                        Text(applied).font(.caption).foregroundStyle(c.canSwitchModels ? Color.green : Color.orange)
                    }
                    Button("应用到日常设置") { audition.applySettings(to: c) }
                        .disabled(!currentDiffers || !c.canSwitchModels || audition.isProcessing || c.isAuditionRecording)
                }
                HStack(spacing: 12) {
                    Picker("软件降噪", selection: Binding(
                        get: { audition.settings.noiseReduction },
                        set: { value in
                            audition.settings.noiseReduction = value
                            audition.reprocess(controller: c)
                        })) {
                        Text("自动").tag(NoiseReductionMode.automatic)
                        Text("始终开启").tag(NoiseReductionMode.always)
                        Text("关闭").tag(NoiseReductionMode.off)
                    }
                    .pickerStyle(.segmented)

                    Toggle("人声提取", isOn: Binding(
                        get: { audition.settings.mode.extracts },
                        set: { value in
                            audition.settings.mode = VoiceMode(extract: value, verify: audition.settings.mode.verifies)
                            audition.reprocess(controller: c)
                        }))
                    .toggleStyle(.switch).controlSize(.small)

                    Toggle("声纹核验", isOn: Binding(
                        get: { audition.settings.mode.verifies },
                        set: { value in
                            audition.settings.mode = VoiceMode(extract: audition.settings.mode.extracts, verify: value)
                            audition.reprocess(controller: c)
                        }))
                    .toggleStyle(.switch).controlSize(.small)
                }

                if c.liteAvailable {
                    HStack(spacing: 10) {
                        Picker("降噪模型", selection: stageModel(\.noise)) {
                            Text("DPDFNet2").tag(ModelProfile.standard)
                            Text("GTCRN").tag(ModelProfile.lite)
                        }
                        Picker("提取模型", selection: stageModel(\.extraction)) {
                            Text("VoxLock").tag(ModelProfile.standard)
                            Text("VoxLock x5").tag(ModelProfile.lite)
                        }
                        Picker("核验模型", selection: stageModel(\.verification)) {
                            Text("CAM++ FP32").tag(ModelProfile.standard)
                            Text("CAM++ FP16").tag(ModelProfile.lite)
                        }
                    }
                    .font(.caption)
                }

                HStack(spacing: 12) {
                    Picker("策略", selection: Binding(
                        get: { audition.settings.gateMode },
                        set: { value in
                            audition.settings.gateMode = value
                            audition.reprocess(controller: c)
                        })) {
                        Text("整句平滑").tag(VoiceGateMode.smooth)
                        Text("逐段严格").tag(VoiceGateMode.strict)
                    }
                    .frame(width: 155)

                    Picker("门槛", selection: Binding(
                        get: { audition.settings.threshold },
                        set: { value in
                            audition.settings.threshold = value
                            audition.reprocess(controller: c)
                        })) {
                        Text("0.25").tag(0.25)
                        Text("0.35").tag(0.35)
                        Text("0.45").tag(0.45)
                    }
                    .frame(width: 112)

                    Picker("分块", selection: Binding(
                        get: { audition.settings.chunkMs },
                        set: { value in
                            audition.settings.chunkMs = value
                            audition.reprocess(controller: c)
                        })) {
                        Text("20 ms").tag(20)
                        Text("40 ms").tag(40)
                        Text("80 ms").tag(80)
                    }
                    .frame(width: 115)

                    HStack(spacing: 6) {
                        Text("增益").font(.caption)
                        Slider(value: $audition.settings.outputGainDB, in: -12...12, step: 1) { editing in
                            if !editing { audition.reprocess(controller: c) }
                        }
                        Text("\(Int(audition.settings.outputGainDB)) dB")
                            .font(.caption).monospacedDigit().frame(width: 38, alignment: .trailing)
                    }
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.06)))

            if audition.isProcessing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(audition.statusMessage ?? "正在生成各层音频…").font(.caption).foregroundStyle(.secondary)
                }
            } else if let status = audition.statusMessage {
                Text(status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            if !audition.stages.isEmpty {
                Divider()
                AuditionPlaybackBar(audition: audition, playhead: audition.playhead)

                VStack(spacing: 6) {
                    ForEach(audition.stages) { stage in
                        StageResultCard(
                            stage: stage,
                            isSelected: audition.selectedStage == stage.kind,
                            isPlaying: audition.isPlaying && audition.selectedStage == stage.kind,
                            threshold: audition.settings.threshold,
                            playhead: audition.playhead,
                            onSelect: { audition.selectAndPlay(stage.kind, toggleIfSame: true) })
                        if stage.kind != .final {
                            Image(systemName: "arrow.down")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                }
                Text("说明：试听已按已知模型延迟对齐（DPDFNet2 40 ms、CAM++ 480 ms），方便在同一字句处切换对比；不包含免按键 1.6 秒安静待机休眠和按住延迟。")
                    .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("关闭") { AuditionWindow.close() }
            }
        }
        .padding(18)
        .modifier(PanelSize(width: 604))
    }

    private var recordSecondsLeft: Int {
        Int((StageAuditionController.maxSeconds * (1 - c.auditionProgress)).rounded(.up))
    }
}

private struct AuditionPlaybackBar: View {
    @ObservedObject var audition: StageAuditionController
    @ObservedObject var playhead: AuditionPlayhead

    var body: some View {
        HStack(spacing: 10) {
            Button {
                audition.togglePlayback()
            } label: {
                Label(audition.isPlaying ? "暂停" : "播放", systemImage: audition.isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 60)
            }
            .disabled(audition.isProcessing || audition.currentStageResult?.samples.isEmpty != false)

            Slider(
                value: Binding(
                    get: { min(playhead.seconds, max(audition.durationSec, 0.01)) },
                    set: { audition.seek(to: $0) }),
                in: 0...max(audition.durationSec, 0.01))

            Text(String(format: "%.1f / %.1f s", min(playhead.seconds, audition.durationSec), audition.durationSec))
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                .frame(width: 84, alignment: .trailing)
        }
    }
}

private struct StageResultCard: View {
    let stage: StageResult
    let isSelected: Bool
    let isPlaying: Bool
    let threshold: Double
    @ObservedObject var playhead: AuditionPlayhead
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : (isSelected ? "play.circle.fill" : "play.circle"))
                        .font(.title3)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(stage.kind.title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                            if stage.skipped {
                                Text("已跳过")
                                    .font(.caption2)
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(Capsule().fill(Color.secondary.opacity(0.18)))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(stage.subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("RMS \(StageAuditionPipeline.formatDB(stage.levels.rmsDB))")
                        Text("峰值 \(StageAuditionPipeline.formatDB(stage.levels.peakDB))")
                    }
                    .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                }

                Text(stage.detail).font(.caption2).foregroundStyle(.secondary)
                if let warning = stage.limiterWarning {
                    Text(warning).font(.caption2).foregroundStyle(.orange)
                }

                if !stage.hops.isEmpty {
                    SpeakerScoreChart(
                        hops: stage.hops,
                        durationSec: stage.durationSec,
                        threshold: threshold,
                        playhead: playhead)
                    if let summary = stage.hopSummary {
                        Text(summaryText(summary))
                            .font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.secondary.opacity(0.06)))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.75) : Color.secondary.opacity(0.16), lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func summaryText(_ summary: SpeakerHopSummary) -> String {
        var base = "声纹放行 \(summary.openHops) / \(summary.totalHops) 段"
        if summary.heldHops > 0 { base += "（平滑保持 \(summary.heldHops) 段）" }
        guard let low = summary.minScore, let med = summary.medianScore, let high = summary.maxScore else {
            return base + "（未检测到足够响度的有声片段）"
        }
        return base + String(format: " · 有声片段相似度 %.2f–%.2f（中位 %.2f）", low, high, med)
    }
}

private struct SpeakerScoreChart: View {
    let hops: [SpeakerHop]
    let durationSec: Double
    let threshold: Double
    @ObservedObject var playhead: AuditionPlayhead

    var body: some View {
        Canvas { context, size in
            guard size.width > 4, size.height > 4, durationSec > 0 else { return }
            let total = max(durationSec, 0.16)
            let barWidth = max(2, size.width * CGFloat(0.16 / total))

            for hop in hops {
                let x = CGFloat(hop.timeSec / total) * size.width
                let clamped = CGFloat(min(1, max(0, hop.score ?? 0)))
                let h = hop.score == nil ? 2 : max(3, clamped * size.height)
                let rect = CGRect(x: x, y: size.height - h, width: barWidth, height: h)
                let color: Color
                if hop.isOpen {
                    color = hop.held ? .mint.opacity(0.70) : .green.opacity(0.78)
                } else {
                    color = hop.score == nil ? .secondary.opacity(0.25) : .secondary.opacity(0.45)
                }
                context.fill(Path(rect), with: .color(color))
            }

            let thresholdY = size.height * CGFloat(1 - min(1, max(0, threshold)))
            var line = Path()
            line.move(to: CGPoint(x: 0, y: thresholdY))
            line.addLine(to: CGPoint(x: size.width, y: thresholdY))
            context.stroke(line, with: .color(.orange.opacity(0.85)), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))

            let headX = CGFloat(min(1, max(0, playhead.seconds / total))) * size.width
            var head = Path()
            head.move(to: CGPoint(x: headX, y: 0))
            head.addLine(to: CGPoint(x: headX, y: size.height))
            context.stroke(head, with: .color(.accentColor), lineWidth: 1.5)
        }
        .frame(height: 44)
        .background(RoundedRectangle(cornerRadius: 4).fill(Color.primary.opacity(0.04)))
    }
}
