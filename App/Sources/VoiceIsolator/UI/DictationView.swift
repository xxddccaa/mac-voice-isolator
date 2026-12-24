import SwiftUI

struct DictationView: View {
    private enum Page { case timing, chains, noise }

    @EnvironmentObject var controller: AppController
    @FocusState private var focused: Int?
    @State private var page = Page.timing
    @State private var text = Array(repeating: "", count: 10)
    private var shortcutLabel: String { controller.handsFreeShortcut.shortName }
    private var steps: [String] {
        [
            "照常：按住 \(shortcutLabel) 就说，说完立即松开。",
            "只留句尾：按住就说，说完等 2 秒再松开。",
            "首尾都留：按住等半秒再说，说完等 2 秒再松开。",
            "标准 + 软件关闭", "标准 + 软件始终开启",
            "语音突显 + 软件自动", "语音突显 + 软件始终开启",
            "组合 A", "组合 B", "组合 C"
        ]
    }
    private var rows: Range<Int> {
        switch page {
        case .timing: return 0..<3
        case .noise: return 3..<7
        case .chains: return 7..<10
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("测试内容", selection: $page) {
                Text("首尾时间").tag(Page.timing)
                Text("链路对比").tag(Page.chains)
                Text("降噪对比").tag(Page.noise)
            }
            .pickerStyle(.segmented).labelsHidden()
            .disabled(controller.noiseRoute != nil)
            Text("七点出发，八点到站，九点开会。")
                .font(.title2).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            switch page {
            case .chains:
                NoiseReductionPicker()
                ModelProfilePicker()
                ChainControls()
                Text("每次选好组合后，点一个新框，按住 \(shortcutLabel) 等半秒再读，读完等 2 秒松开。每行保留当时的链路，最后选中的设置会继续生效。")
                    .fixedSize(horizontal: false, vertical: true)
            case .noise:
                NoiseReductionPicker()
                Text(controller.chainDescription).font(.caption).foregroundStyle(.secondary)
                Text("按每行提示手动选好组合，再点框听写。按住 \(shortcutLabel) 等半秒再读，读完等 2 秒松开。对照实际模式和首尾字。软件选项会保留，测完请选回日常设置。")
                    .fixedSize(horizontal: false, vertical: true)
            case .timing:
                Text("切到微信输入法，依次点进三个框听写。对比每行开头的“七点”和结尾的“开会”。")
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(rows, id: \.self) { index in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text("\(index - rows.lowerBound + 1). \(steps[index])").font(.headline)
                        if page != .timing, let result = controller.dictationResults[index] {
                            Spacer()
                            Text(page == .chains ? result.chainLabel : result.noiseLabel)
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    TextField("点这里，再按住 \(shortcutLabel) 说话", text: $text[index])
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                        .autocorrectionDisabled().focused($focused, equals: index)
                    Text(controller.dictationResults[index]?.summary ?? "等待听写")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Divider()
            Text("时间从检测到收音开始，按音量估算，背景声也会影响结果。测试结果和文字只在本窗口显示，不保存录音或文字。微信仍照常处理语音。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let error = controller.errorText { Text(error).foregroundStyle(.orange) }
                else if !controller.isEnabled || controller.isRecording || controller.isTesting {
                    Text("请开启隔离器并结束本机试音和声纹录入。").foregroundStyle(.orange)
                } else if controller.mode.needsSample && !controller.hasVoiceSample {
                    Text("所选链路需要先录入声音，当前保持静音。").foregroundStyle(.orange)
                } else if !controller.isIdle { Label("正在收音", systemImage: "mic.fill").foregroundStyle(.green) }
                Spacer()
                Button("关闭并清空") { DictationWindow.close() }
            }
        }
        .padding(20).modifier(PanelSize(width: 562))
        .onAppear { focused = 0; controller.dictationRow = 0 }
        .onChange(of: page) { _ in focused = rows.lowerBound }
        .onChange(of: focused) { controller.dictationRow = $0 }
    }
}
