import SwiftUI

struct EnrollmentView: View {
    @EnvironmentObject var c: AppController

    private let script = """
    今天上午，我想把手头的工作整理一下。请先打开昨天的项目，检查有没有还没完成的任务。\
    如果下午天气不错，我们可以去楼下走一走，回来再确认明天开会的时间和地点。
    """

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(c.isTesting ? "本机试音" : "录入你的声音").font(.title2).bold()
            Text("设备：\(c.activeInputName.isEmpty ? "未就绪" : c.activeInputName) · 录入和试音时，不向虚拟麦克风发送声音。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text(c.isTesting ? "先正常说一句，再停下让旁边的人说话，最后试试同时开口。观察核验状态和过滤后的音量。试音不保存录音。" : script)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
                .fixedSize(horizontal: false, vertical: true)

            if c.isTesting {
                ModelProfilePicker()
                NoiseReductionPicker()
                ChainControls()
            } else {
                Text("靠近麦克风，尽量避开同事说话的时段。按平时语速读满 12 秒。保存的是本机声音样本，可随时删除。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LiveLevelRow(label: "麦克风", meters: c.meters, kind: .input)

            if !c.micAllowed {
                Button("允许麦克风访问后重新打开应用") { c.openMicPrivacySettings() }
            } else if let error = c.errorText {
                Text(error).foregroundStyle(.orange)
            } else if c.isTesting {
                LiveLevelRow(label: "过滤后", meters: c.meters, kind: .output)
                if c.mode.verifies { VerificationStatus() }
            } else if c.isRecording {
                ProgressView(value: c.recordProgress) {
                    Text(secondsLeft > 0 ? "正在录入，请继续说话… 还剩 \(secondsLeft) 秒" : "正在核对三段声音…")
                }
            } else if c.enrollSucceeded {
                Label(c.enrollMessage ?? "已保存。", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green).font(.callout)
            } else if let message = c.enrollMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(c.hasVoiceSample ? "已有本机样本。重录通过后才会替换。" : "点击“开始录入”才会录音。")
                    .font(.callout)
            }

            HStack {
                if c.hasVoiceSample && !c.isRecording && !c.isTesting {
                    Button("删除样本", role: .destructive) { c.deleteVoiceSample() }
                }
                Spacer()
                if c.isRecording {
                    Button("取消") { c.cancelEnrollment() }
                } else if c.isTesting {
                    Button("结束试音") { c.toggleLocalTest() }.keyboardShortcut(.defaultAction)
                } else {
                    Button(c.hasVoiceSample ? "重新录入" : "开始录入") { c.startEnrollment() }
                        .disabled(!c.micAllowed || !c.driverInstalled || !c.isEnabled || !c.modelsFound || c.activeInputName.isEmpty)
                    if c.hasVoiceSample {
                        Button("本机试音") { c.toggleLocalTest() }.disabled(!c.isEnabled || !c.micAllowed)
                        Button("完成") { EnrollmentWindow.close() }.keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(24)
        .modifier(PanelSize(width: 492))
    }

    private var secondsLeft: Int {
        Int((AppController.enrollSeconds * (1 - c.recordProgress)).rounded(.up))
    }
}
