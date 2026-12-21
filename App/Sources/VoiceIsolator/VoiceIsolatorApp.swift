import AppKit
import SwiftUI

@main
struct VoiceIsolatorApp: App {
    @StateObject private var controller = AppController()

    var body: some Scene {
        MenuBarExtra {
            MenuView()
                .environmentObject(controller)
        } label: {
            MenuBarIcon(symbol: controller.menuBarIcon, warning: controller.menuBarIconIsWarning)
        }
        .menuBarExtraStyle(.window)
    }
}

/// Menu bar icons are template images (drawn in the menu bar's own color), so
/// a colored warning icon has to be a non-template image.
struct MenuBarIcon: View {
    let symbol: String
    let warning: Bool

    var body: some View {
        if warning, let image = Self.orange(symbol) {
            Image(nsImage: image)
        } else {
            Image(systemName: symbol)
        }
    }

    // The label is re-evaluated often (level meters), so build each image once.
    private static var cache: [String: NSImage] = [:]

    private static func orange(_ symbol: String) -> NSImage? {
        if let cached = cache[symbol] { return cached }
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .regular)
            .applying(.init(paletteColors: [.systemOrange]))
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Only my voice paused")?
            .withSymbolConfiguration(config) else { return nil }
        image.isTemplate = false
        cache[symbol] = image
        return image
    }
}

/// The enrollment window is opened by hand (not as a SwiftUI scene) so it never
/// pops up on its own when the app launches.
@MainActor
enum EnrollmentWindow {
    private static var window: NSWindow?
    private static var closeObserver: NSObjectProtocol?

    static func show(controller: AppController) {
        if window == nil {
            let host = NSHostingController(rootView: EnrollmentView().environmentObject(controller))
            let w = NSWindow(contentViewController: host)
            w.title = "声音录入与本机试音"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: w, queue: .main
            ) { _ in
                Task { @MainActor in controller.enrollmentWindowClosed() }
            }
        }
        controller.enrollmentWindowOpened()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    static func close() {
        window?.close()
    }
}

/// Small window for the less common settings, so the menu bar panel keeps a
/// fixed height (a menu bar window does not grow reliably when content expands).
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?

    static func show(controller: AppController) {
        if window == nil {
            let host = NSHostingController(rootView: SettingsView().environmentObject(controller))
            let w = NSWindow(contentViewController: host)
            w.title = "Mac Voice Isolator 设置"
            w.styleMask = [.titled, .closable]
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

@MainActor
enum DictationWindow {
    private static var window: NSWindow?
    private static var closeObserver: NSObjectProtocol?

    static func show(controller: AppController) {
        if window == nil {
            let host = NSHostingController(rootView: DictationView().environmentObject(controller))
            let panel = NSWindow(contentViewController: host)
            panel.title = "微信听写 · 首尾测试"
            panel.styleMask = [.titled, .closable]
            panel.isReleasedWhenClosed = false
            panel.isRestorable = false
            panel.center()
            window = panel
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: panel, queue: .main
            ) { _ in
                Task { @MainActor in
                    controller.clearDictationTrials()
                    if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
                    closeObserver = nil
                    window = nil
                }
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

struct DictationView: View {
    @EnvironmentObject var controller: AppController
    @FocusState private var focused: Int?
    @State private var text = ["", "", ""]
    private let steps = ["照常：按住 Win 就说，说完立即松开。",
                         "只留句尾：按住就说，说完等 2 秒再松开。",
                         "首尾都留：按住等半秒再说，说完等 2 秒再松开。"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("三次都读同一句").font(.title2.bold())
            Text("七点出发，八点到站，九点开会。")
                .font(.title2).padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            Text("切到微信输入法，依次点进三个框听写。对比每行开头的“七点”和结尾的“开会”。")
                .fixedSize(horizontal: false, vertical: true)
            ForEach(steps.indices, id: \.self) { index in
                VStack(alignment: .leading, spacing: 5) {
                    Text("\(index + 1). \(steps[index])").font(.headline)
                    TextField("点这里，再按住 Win 说话", text: $text[index])
                        .textFieldStyle(.roundedBorder).controlSize(.large)
                        .autocorrectionDisabled().focused($focused, equals: index)
                    Text(controller.dictationResults[index]?.summary ?? "等待听写")
                        .font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Divider()
            Text("本工具只在本机记录时间和异常次数，不存录音或听写文字，不替换声纹。微信仍照常处理语音。时间从检测到收音开始，按音量估算，背景声也会影响结果。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                if let error = controller.errorText { Text(error).foregroundStyle(.orange) }
                else if !controller.isEnabled || controller.isRecording || controller.isTesting {
                    Text("请开启隔离器并结束本机试音和声纹录入。").foregroundStyle(.orange)
                } else if !controller.isIdle { Label("正在收音", systemImage: "mic.fill").foregroundStyle(.green) }
                Spacer()
                Button("关闭并清空") { NSApp.keyWindow?.close() }
            }
        }
        .padding(22).frame(width: 550).fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = 0; controller.dictationRow = 0 }
        .onChange(of: focused) { controller.dictationRow = $0 }
    }
}

// MARK: - Menu bar panel

struct MenuView: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Mac Voice Isolator").font(.headline)
                Spacer()
                Toggle("", isOn: $c.isEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .help("关闭后虚拟麦克风静音，不会传出原声。")
            }

            status

            if c.systemVoiceIsolationOn && c.isEnabled {
                VStack(alignment: .leading, spacing: 4) {
                    Label("系统也在做语音突显", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.callout)
                    Text("两次过滤会截断声音，请把 macOS 麦克风模式设为标准。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("更改麦克风模式…") { c.openMicModePicker() }
                        .buttonStyle(.link)
                }
            }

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

            Toggle("去除环境噪声", isOn: $c.removeNoise)
                .disabled(!c.isEnabled || c.isRecording)

            VStack(alignment: .leading, spacing: 8) {
                Picker("过滤模式", selection: $c.mode) {
                    Text("不筛人声").tag(VoiceMode.noise)
                    Text("仅提取").tag(VoiceMode.isolation)
                    Text("双重过滤").tag(VoiceMode.verified)
                }
                .labelsHidden().pickerStyle(.segmented)
                .disabled(!c.isEnabled || c.isRecording || c.isTesting)
                if c.mode == .verified {
                    VerificationStatus()
                    Toggle("免按键听写", isOn: Binding(get: { c.handsFreeEnabled }, set: c.setHandsFree))
                        .toggleStyle(.switch)
                        .disabled(!c.handsFreeEnabled && (!c.isEnabled || !c.hasVoiceSample || !c.micAllowed ||
                            !c.driverInstalled || !c.modelsFound || c.isRecording || c.isTesting))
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
                         ? "在微信输入法的普通输入框中持续听音，尾音送到微信后开始计时。与人交谈前请关闭，锁屏或退出后自动关闭。"
                         : "聚焦普通输入框时开启麦克风，在本机核验声纹，匹配后自动按住左 Command，无需唤醒词。")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(c.mode == .noise ? "所有人声都可能传出。" : "仅提取目标人声，模型暂停时会传出其他声音。")
                        .font(.caption).foregroundStyle(.orange)
                }
                Button(c.hasVoiceSample ? "本机试音或重新录入…" : "录入我的声音（12 秒）…") {
                    EnrollmentWindow.show(controller: c)
                }
                .buttonStyle(.link)
                .disabled(!c.isEnabled)
            }

            Divider()

            LevelRow(label: "麦克风", level: c.inputLevel)
            LevelRow(label: c.isTesting ? "本机预览" : "虚拟输出", level: c.isRecording ? 0 : c.outputLevel)

            Divider()

            if !c.handsFreeEnabled {
                Text("微信输入法请选择 **Voice Isolator Microphone**。双重过滤时，先试说完等 1 秒再松键；若漏尾字，再延长。")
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
                Button("听写首尾测试…") { DictationWindow.show(controller: c) }
                    .disabled(!c.isEnabled || c.isRecording || c.isTesting || c.handsFreeEnabled)
                Spacer()
                Button("退出") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 344)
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
        } else if c.isRecording || c.isTesting {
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
                Label("人声提取与声纹核验并行，停顿后重新确认", systemImage: "person.wave.2")
            } else {
                HStack {
                    Label(controller.speakerAccepted ? "核验通过" : "未确认，静音中",
                          systemImage: controller.speakerAccepted ? "checkmark.shield.fill" : "mic.slash")
                        .foregroundStyle(controller.speakerAccepted ? Color.green : Color.secondary)
                    Spacer()
                    let score = controller.speakerScore.map { String(format: "%.2f", $0) } ?? "—"
                    Text("相似度 \(score) / 门槛 \(String(format: "%.2f", controller.threshold))")
                        .monospacedDigit()
                }
            }
        }
        .font(.caption)
    }
}

// MARK: - Settings window

struct SettingsView: View {
    @EnvironmentObject var c: AppController

    var body: some View {
        Form {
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
                Text(c.isIdle ? "待机" : String(format: "%.0f%%", c.cpuLoad * 100))
                    .foregroundStyle(c.cpuLoad > 0.8 ? .orange : .secondary)
            }
            Toggle("登录时启动", isOn: $c.launchAtLogin)
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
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

// MARK: - Voice enrollment window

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

            if !c.isTesting {
                Text("靠近麦克风，尽量避开同事说话的时段。按平时语速读满 12 秒。保存的是本机声音样本，可随时删除。")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LevelRow(label: "麦克风", level: c.inputLevel)

            if !c.micAllowed {
                Button("允许麦克风访问后重新打开应用") { c.openMicPrivacySettings() }
            } else if let error = c.errorText {
                Text(error).foregroundStyle(.orange)
            } else if c.isTesting {
                LevelRow(label: "过滤后", level: c.outputLevel)
                if c.mode == .verified { VerificationStatus() }
                else { Text("当前未启用双重过滤，请在菜单栏切换模式。") }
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
        .frame(width: 492)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var secondsLeft: Int {
        Int((AppController.enrollSeconds * (1 - c.recordProgress)).rounded(.up))
    }
}
