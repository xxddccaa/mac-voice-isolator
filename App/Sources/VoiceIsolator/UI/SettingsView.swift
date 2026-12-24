import SwiftUI
import VoiceIsolatorCore

struct SettingsView: View {
    @EnvironmentObject var c: AppController

    private func stage(_ key: WritableKeyPath<ModelSelection, ModelProfile>) -> Binding<ModelProfile> {
        Binding(get: { c.modelSelection[keyPath: key] }, set: { profile in
            var selection = c.modelSelection
            selection[keyPath: key] = profile
            c.selectModels(selection)
        })
    }

    var body: some View {
        Form {
            if c.liteAvailable {
                Section("分项模型") {
                    Picker("软件降噪", selection: stage(\.noise)) {
                        Text("DPDFNet2 · 48 kHz").tag(ModelProfile.standard)
                        Text("GTCRN · 16 kHz").tag(ModelProfile.lite)
                    }
                    Picker("人声提取", selection: stage(\.extraction)) {
                        Text("VoxLock · 标准").tag(ModelProfile.standard)
                        Text("VoxLock x5 Mask · 轻量").tag(ModelProfile.lite)
                    }
                    Picker("声纹核验", selection: stage(\.verification)) {
                        Text("CAM++ · FP32").tag(ModelProfile.standard)
                        Text("CAM++ · FP16").tag(ModelProfile.lite)
                    }
                    Text(c.canSwitchModels ? "只选择模型，不会打开已关闭的环节。菜单栏可一键切回整套方案。" : "关闭免按键、结束收音后可更改。也可在本机试音中切换。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .disabled(!c.canSwitchModels)
            }
            Picker("核验策略", selection: $c.gateMode) {
                Text("整句平滑").tag(VoiceGateMode.smooth)
                Text("逐段严格").tag(VoiceGateMode.strict)
            }
            Text("整句平滑：确认声纹后整句顺滑放行（加 12 ms 淡入淡出），停顿 0.8 秒或连续 3 段明显不符才关闭。逐段严格：每 160 ms 都需达标，停顿 0.32 秒重新确认。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Picker("声纹门槛", selection: $c.threshold) {
                Text("宽松 · 0.25").tag(0.25)
                Text("标准 · 0.35").tag(0.35)
                Text("严格 · 0.45").tag(0.45)
            }
            .disabled(c.isRecording)
            Text("自己的话经常漏掉就调低；旁人容易被放行就调高。相似度不是识别概率。")
                .font(.caption).foregroundStyle(.secondary)
            Picker("降噪分块", selection: $c.chunkMs) {
                Text("20 毫秒 · 优先响应").tag(20)
                Text("40 毫秒 · 均衡").tag(40)
                Text("80 毫秒 · 节省算力").tag(80)
            }
            HStack {
                Slider(value: $c.outputGainDB, in: -12...12, step: 1) {
                    Text("输出增益")
                }
                Text("\(Int(c.outputGainDB)) dB")
                    .monospacedDigit()
                    .frame(width: 44, alignment: .trailing)
            }
            LabeledContent("模型耗时占比") {
                CpuLoadLabel(isIdle: c.isIdle, cpu: c.cpuMeter)
            }
            Picker("免按键触发键", selection: Binding(get: { c.handsFreeShortcut }, set: c.selectHandsFreeShortcut)) {
                ForEach(WeTypeShortcutKey.allCases) { key in
                    Text(key.displayName).tag(key)
                }
            }
            .disabled(c.handsFreeEnabled)
            Text(c.handsFreeEnabled
                 ? "请先关闭免按键听写，再修改触发按键。"
                 : "需与微信输入法的「按住说话」单次按住按键一致。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle("登录时启动", isOn: $c.launchAtLogin)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
    }
}
