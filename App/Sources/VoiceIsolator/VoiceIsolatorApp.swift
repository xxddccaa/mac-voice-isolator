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
            panel.title = "微信听写 · 链路与首尾测试"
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

private struct PanelSize: ViewModifier {
    let width: CGFloat

    func body(content: Content) -> some View {
        ViewThatFits(in: .vertical) {
            content.fixedSize(horizontal: false, vertical: true)
            ScrollView { content }
        }
        .frame(width: width)
        .frame(maxHeight: (NSScreen.main?.visibleFrame.height ?? 800) - 60)
    }
}

struct DictationView: View {
    private enum Page { case timing, chains, noise }

    @EnvironmentObject var controller: AppController
    @FocusState private var focused: Int?
    @State private var page = Page.timing
    @State private var text = Array(repeating: "", count: 10)
    private let steps = ["照常：按住 Win 就说，说完立即松开。",
                         "只留句尾：按住就说，说完等 2 秒再松开。",
                         "首尾都留：按住等半秒再说，说完等 2 秒再松开。",
                         "标准 + 软件关闭", "标准 + 软件始终开启",
                         "语音突显 + 软件自动", "语音突显 + 软件始终开启",
                         "组合 A", "组合 B", "组合 C"]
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
                Text("每次选好组合后，点一个新框，按住 Win 等半秒再读，读完等 2 秒松开。每行保留当时的链路，最后选中的设置会继续生效。")
                    .fixedSize(horizontal: false, vertical: true)
            case .noise:
                NoiseReductionPicker()
                Text(controller.chainDescription).font(.caption).foregroundStyle(.secondary)
                Text("按每行提示手动选好组合，再点框听写。按住 Win 等半秒再读，读完等 2 秒松开。对照实际模式和首尾字。软件选项会保留，测完请选回日常设置。")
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
                    TextField("点这里，再按住 Win 说话", text: $text[index])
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
                Button("关闭并清空") { NSApp.keyWindow?.close() }
            }
        }
        .padding(20).modifier(PanelSize(width: 562))
        .onAppear { focused = 0; controller.dictationRow = 0 }
        .onChange(of: page) { _ in focused = rows.lowerBound }
        .onChange(of: focused) { controller.dictationRow = $0 }
    }
}

// MARK: - Menu bar panel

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
                    .disabled(!c.isEnabled || c.isRecording || c.isTesting || c.handsFreeEnabled)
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

            if c.isTesting {
                ModelProfilePicker()
                NoiseReductionPicker()
                ChainControls()
            } else {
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
