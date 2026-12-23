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

@MainActor
enum AuditionWindow {
    private static var window: NSWindow?
    private static var closeObserver: NSObjectProtocol?
    private static var audition: StageAuditionController?

    static func show(controller: AppController) {
        if window == nil {
            let state = StageAuditionController(initialSettings: controller.auditionSettingsSnapshot())
            audition = state
            let host = NSHostingController(
                rootView: AuditionView(audition: state).environmentObject(controller))
            let panel = NSWindow(contentViewController: host)
            panel.title = "分层试听 · 逐层听写效果"
            panel.styleMask = [.titled, .closable]
            panel.isReleasedWhenClosed = false
            panel.isRestorable = false
            panel.center()
            window = panel
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: panel, queue: .main
            ) { _ in
                Task { @MainActor in
                    state.windowClosed(controller: controller)
                    if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
                    closeObserver = nil
                    audition = nil
                    window = nil
                }
            }
        }
        audition?.syncInitialSettings(from: controller)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

private struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct PanelSize: ViewModifier {
    let width: CGFloat
    @State private var contentHeight: CGFloat = 0

    func body(content: Content) -> some View {
        let maxHeight = max(240, (NSScreen.main?.visibleFrame.height ?? 800) - 60)
        let measured = content
            .fixedSize(horizontal: false, vertical: true)
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(key: PanelHeightKey.self, value: proxy.size.height)
                }
            )
        Group {
            if contentHeight > maxHeight {
                ScrollView { measured }.frame(height: maxHeight)
            } else {
                measured
            }
        }
        .frame(width: width)
        .onPreferenceChange(PanelHeightKey.self) { height in
            let rounded = ceil(height)
            if rounded > 0, rounded != contentHeight { contentHeight = rounded }
        }
    }
}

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

// MARK: - Stage audition window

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
                Button("关闭") { NSApp.keyWindow?.close() }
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
