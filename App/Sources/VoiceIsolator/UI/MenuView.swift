import AppKit
import SwiftUI
import VoiceIsolatorCore

struct MenuView: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Mac Voice Isolator").font(.headline)
                Spacer()
                Toggle("", isOn: $c.isEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .help("关闭后虚拟麦克风静音，不会传出原声。")
            }

            status

            Divider()

            Picker("输入设备", selection: $c.selectedInputUID) {
                Text("跟随系统").tag("")
                if !c.selectedInputUID.isEmpty && !c.inputs.contains(where: { $0.uid == c.selectedInputUID }) {
                    Text("所选设备已断开").tag(c.selectedInputUID)
                }
                ForEach(c.inputs) { d in
                    Text(d.name).tag(d.uid)
                }
            }
            .pickerStyle(.menu)
            .disabled(c.isRecording)

            NoiseReductionPicker()

            ModelProfilePicker()

            VStack(alignment: .leading, spacing: 8) {
                ChainControls()
                if c.mode.verifies {
                    VerificationStatus()
                    Toggle("免按键听写", isOn: Binding(get: { c.handsFreeEnabled }, set: c.setHandsFree))
                        .toggleStyle(.switch)
                        .disabled(!c.handsFreeEnabled && (!c.isEnabled || !c.hasVoiceSample || !c.micAllowed ||
                            !c.driverInstalled || !c.modelsFound || c.isRecording || c.isTesting || c.isAuditionRecording))
                    Picker("触发按键", selection: Binding(get: { c.handsFreeShortcut }, set: c.selectHandsFreeShortcut)) {
                        ForEach(WeTypeShortcutKey.allCases) { key in
                            Text(key.displayName).tag(key)
                        }
                    }
                    .pickerStyle(.menu)
                    .disabled(c.handsFreeEnabled)
                    if let message = c.handsFreeMessage {
                        Text(message)
                            .font(.caption).foregroundStyle(c.handsFreeEnabled ? Color.primary : Color.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if c.handsFreeEnabled {
                        Picker("停顿多久结束", selection: $c.handsFreeSilence) {
                            Text("0.8 秒").tag(0.8)
                            Text("1.2 秒").tag(1.2)
                            Text("2 秒").tag(2.0)
                        }
                        .pickerStyle(.segmented)
                    }
                    Text(c.handsFreeEnabled
                         ? "在微信输入法的普通输入框中持续听音，尾音送到微信后开始计时。与人交谈前请关闭，锁屏或休眠时自动暂停，解锁后恢复；退出应用后关闭。"
                         : "聚焦普通输入框时开启麦克风，在本机核验声纹，匹配后自动按住\(c.handsFreeShortcut.displayName)，无需唤醒词。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Button(c.hasVoiceSample ? "本机试音或重新录入…" : "录入我的声音（12 秒）…") {
                        EnrollmentWindow.show(controller: c)
                    }
                    .buttonStyle(.link)
                    .disabled(!c.isEnabled || c.isAuditionRecording)
                    Spacer()
                    Button("分层试听…") {
                        AuditionWindow.show(controller: c)
                    }
                    .buttonStyle(.link)
                    .disabled(!c.isEnabled || c.isRecording)
                }
            }

            Divider()

            LiveLevelRow(label: "麦克风", meters: c.meters, kind: .input)
            LiveLevelRow(label: c.isTesting ? "本机预览" : "虚拟输出", meters: c.meters,
                         kind: (c.isRecording || c.isAuditionRecording) ? .muted : .output)

            Divider()

            if !c.handsFreeEnabled {
                Text(c.mode.verifies ? "微信请选择 **Voice Isolator Microphone**。核验有延迟，先试说完等 1 秒再松键。" : "微信请选择 **Voice Isolator Microphone**，按住快捷键听写。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Button {
                    SettingsWindow.show(controller: c)
                } label: {
                    Label("设置…", systemImage: "gearshape")
                }
                Button("听写对比测试…") { DictationWindow.show(controller: c) }
                    .disabled(!c.isEnabled || c.isRecording || c.isTesting || c.isAuditionRecording || c.handsFreeEnabled)
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .modifier(PanelSize(width: 374))
    }

    @ViewBuilder
    private var status: some View {
        if !c.isEnabled {
            Label("已关闭，虚拟麦克风静音", systemImage: "mic.slash.fill")
        } else if !c.driverInstalled {
            Label("虚拟麦克风驱动未安装。", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.callout)
        } else if !c.micAllowed {
            VStack(alignment: .leading, spacing: 4) {
                Label("麦克风权限未开启。", systemImage: "mic.slash.fill")
                    .foregroundStyle(.orange).font(.callout)
                Button("打开隐私设置") { c.openMicPrivacySettings() }
                    .buttonStyle(.link)
            }
        } else if let error = c.errorText {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        } else if c.isRecording || c.isTesting || c.isAuditionRecording {
            Label("仅本机使用，虚拟麦克风静音", systemImage: "lock.fill")
        } else if c.isIdle {
            Label("待机中 · 麦克风未开启", systemImage: "moon.zzz.fill")
                .foregroundStyle(.secondary).font(.callout)
        } else {
            Label("输入：\(c.activeInputName)", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green).font(.callout)
                .lineLimit(1)
        }
    }
}

struct NoiseReductionPicker: View {
    @EnvironmentObject var controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker("软件降噪", selection: $controller.noiseReduction) {
                Text("自动").tag(NoiseReductionMode.automatic)
                Text("始终开启").tag(NoiseReductionMode.always)
                Text("关闭").tag(NoiseReductionMode.off)
            }
            .pickerStyle(.segmented)
            .help("自动：系统语音突显生效时跳过软件降噪，不改变人声提取或声纹核验。")
            HStack {
                if let route = controller.noiseRoute {
                    Text(route.label)
                } else {
                    Text(controller.noiseReduction == .automatic ? "语音突显生效时跳过软件降噪" : "收音时显示实际降噪组合")
                }
                Spacer(minLength: 4)
                Button("系统模式…") { controller.openMicModePicker() }.buttonStyle(.link)
            }
            .font(.caption).foregroundStyle(.secondary)
            if controller.noiseRoute?.stacked == true {
                Text("两层降噪可能漏字，可试「自动」。").font(.caption).foregroundStyle(.orange)
            }
        }
        .disabled(!controller.isEnabled || controller.isRecording)
    }
}

struct ChainControls: View {
    @EnvironmentObject var controller: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 14) {
                Toggle("人声提取", isOn: Binding(get: { controller.mode.extracts }, set: {
                    controller.selectChain(VoiceMode(extract: $0, verify: controller.mode.verifies))
                }))
                .help("VoxLock 从混音中提取你的人声，适合旁人也在说话时使用。")
                Toggle("声纹核验", isOn: Binding(get: { controller.mode.verifies }, set: {
                    controller.selectChain(VoiceMode(extract: controller.mode.extracts, verify: $0))
                }))
                .help("CAM++ 只放行通过核验的片段，保留约 480 毫秒音频。免按键听写需要此项。")
                Spacer(minLength: 0)
                Menu("常用组合") {
                    Button("多人办公室 · 自动降噪 + 提取 + 核验") { controller.selectChain(.verified, noise: .automatic) }
                    Button("安静独说 · 只核验") { controller.selectChain(.verification, noise: .off) }
                    Button("手动快说 · 只提取") { controller.selectChain(.isolation, noise: .off) }
                    Divider()
                    Button("不筛人声 · 只降噪") { controller.selectChain(.noise, noise: .always) }
                    Button("不筛人声 · 软件直通") { controller.selectChain(.noise, noise: .off) }
                }
                .fixedSize()
            }
            .toggleStyle(.switch).controlSize(.small)
            .foregroundStyle(.primary)
            .disabled(!controller.canSwitchModels || !controller.isEnabled)
            Text(controller.chainDescription)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !controller.canSwitchModels && !controller.isRecording {
                Text(controller.handsFreeEnabled ? "先关闭免按键听写，再切换人声链路或模型。" : "结束收音后可切换人声链路或模型。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !controller.isRecording, let warning {
                Text(warning).font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var warning: String? {
        switch controller.mode {
        case .noise: return "不筛选说话人，所有人声都可能传出。"
        case .isolation: return controller.hasVoiceSample ? "仅提取，不核验。模型未就绪或过载时可能传出旁人声音。" : "请先录入声音，当前保持静音。"
        case .verification: return "只核验，不分离。你和旁人同时说话时，两人的声音可能一起通过。"
        case .verified: return nil
        }
    }
}

struct ModelProfilePicker: View {
    @EnvironmentObject var controller: AppController

    var body: some View {
        if controller.liteAvailable {
            HStack {
                Picker("模型方案", selection: Binding(get: { controller.modelSelection.uniform }, set: { profile in
                    if let profile { controller.selectModels(ModelSelection(profile)) }
                })) {
                    Text("标准").tag(ModelProfile?.some(.standard))
                    Text("轻量").tag(ModelProfile?.some(.lite))
                    if controller.modelSelection.uniform == nil { Text("混搭").tag(ModelProfile?.none) }
                }
                .pickerStyle(.segmented)
                .disabled(!controller.canSwitchModels)
                Button("分项…") { SettingsWindow.show(controller: controller) }.buttonStyle(.link)
            }
        }
    }
}

struct VerificationStatus: View {
    @EnvironmentObject var controller: AppController

    var body: some View {
        Group {
            if !controller.isEnabled || controller.isRecording {
                Label("虚拟输出已静音", systemImage: "mic.slash")
            } else if !controller.hasVoiceSample {
                Label("尚未录入声音，保持静音", systemImage: "mic.slash")
            } else if controller.voicePaused {
                Label("处理跟不上，已静音。请先暂停高负载任务。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if controller.errorText != nil {
                Label("无法核验，保持静音", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if controller.isIdle && controller.dictationOverloaded {
                Label("上次听写处理过慢，部分声音已静音。请降低电脑负载后重试。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else if controller.isIdle {
                Label(controller.mode.extracts ? "提取与核验并行，停顿后重新确认" : "仅核验声纹，停顿后重新确认", systemImage: "person.wave.2")
            } else {
                LiveVerificationReadout(speaker: controller.speaker, threshold: controller.threshold)
            }
        }
        .font(.caption)
    }
}

struct LiveVerificationReadout: View {
    @ObservedObject var speaker: SpeakerMeter
    let threshold: Double

    var body: some View {
        HStack {
            Label(speaker.accepted ? "核验通过" : "未确认，静音中",
                  systemImage: speaker.accepted ? "checkmark.shield.fill" : "mic.slash")
                .foregroundStyle(speaker.accepted ? Color.green : Color.secondary)
            Spacer()
            let score = speaker.score.map { String(format: "%.2f", $0) } ?? "—"
            Text("相似度 \(score) / 门槛 \(String(format: "%.2f", threshold))")
                .monospacedDigit()
        }
    }
}

struct CpuLoadLabel: View {
    let isIdle: Bool
    @ObservedObject var cpu: CpuMeter

    var body: some View {
        Text(isIdle ? "待机" : String(format: "%.0f%%", cpu.load * 100))
            .foregroundStyle(cpu.load > 0.8 ? .orange : .secondary)
    }
}

struct LiveLevelRow: View {
    enum Kind { case input, output, muted }

    let label: String
    @ObservedObject var meters: AudioMeters
    let kind: Kind

    private var level: Float {
        switch kind {
        case .input: return meters.input
        case .output: return meters.output
        case .muted: return 0
        }
    }

    var body: some View {
        LevelRow(label: label, level: level)
    }
}

struct LevelRow: View {
    let label: String
    let level: Float

    var body: some View {
        HStack {
            Text(label).font(.caption).frame(width: 64, alignment: .leading)
            LevelMeter(level: level)
        }
    }
}

struct LevelMeter: View {
    let level: Float

    var body: some View {
        // Map -60...0 dBFS onto the bar.
        let db = 20 * log10(max(level, 1e-6))
        let fraction = CGFloat(max(0, min(1, (db + 60) / 60)))
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3).fill(Color.secondary.opacity(0.2))
                RoundedRectangle(cornerRadius: 3)
                    .fill(fraction > 0.92 ? Color.red : Color.green)
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 8)
    }
}
