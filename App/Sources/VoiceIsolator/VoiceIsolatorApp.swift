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
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "人声模式已暂停")?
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

    static func close() {
        window?.close()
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

    static func close() {
        window?.close()
    }
}

private struct PanelHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

struct PanelSize: ViewModifier {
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
