import AppKit
import SwiftUI

struct TimbreApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model: AppModel

    init() {
        if AppModel.shared == nil { AppModel.shared = AppModel() }
        model = AppModel.shared
    }

    var body: some Scene {
        MenuBarExtra {
            PanelView(model: model) { section in Windows.shared.showSettings(section) }
        } label: {
            Image(systemName: menuSymbol)
        }
        .menuBarExtraStyle(.window)
    }

    private var menuSymbol: String {
        guard model.welcomed, model.enabled else { return "waveform.badge.minus" }
        switch model.engineState {
        case .active: return "waveform"
        case .pausedForCall: return "waveform.badge.mic"
        case .failed, .unsupported: return "waveform.badge.exclamationmark"
        default: return "waveform"
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let model = AppModel.shared!
        Self.quitOtherCopies()
        NSApp.setActivationPolicy(model.prefs.showInDock ? .regular : .accessory)
        model.start()
        if !model.welcomed { Windows.shared.showWelcome() }
        // pkill / logout send SIGTERM: quit the normal way so the volume make-up is given back and settings saved
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApp.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }
    }
    private var signalSources: [DispatchSourceSignal] = []

    /// Two copies would each tap and mute the other's sound: the Mac goes silent. The newest launch wins (it is the
    /// one just installed or opened); older copies quit the normal way and give their volume back first.
    private static func quitOtherCopies() {
        guard let id = Bundle.main.bundleIdentifier else { return }
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != getpid() }
        guard !others.isEmpty else { return }
        Log.write("app: another Timbre is running, asking it to quit")
        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(5)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        for o in others where !o.isTerminated { o.forceTerminate() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Windows.shared.showSettings(.sound)
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared?.engine.stop()
        AppModel.shared?.noise.stop()
        AppModel.shared?.store.saveNow()
        Log.write("app: quit")
        Log.flush()
    }
}

/// The two windows (welcome, settings), plain AppKit so they open exactly when asked.
final class Windows: NSObject, NSWindowDelegate {
    static let shared = Windows()
    private var settings: NSWindow?
    private var welcome: NSWindow?
    private var settingsSection = SettingsSectionBox()

    func showSettings(_ section: SettingsSection) {
        settingsSection.value = section
        if settings == nil {
            let root = SettingsRoot(model: AppModel.shared, box: settingsSection)
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 620),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = "Timbre"
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: root)
            w.center()
            w.setFrameAutosaveName("TimbreSettings")
            w.delegate = self
            settings = w
        }
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    func showWelcome() {
        if welcome == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 480),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.title = ""
            w.titlebarAppearsTransparent = true
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: WelcomeWindowView(model: AppModel.shared) { [weak self] in
                self?.welcome?.close()
            })
            w.center()
            w.delegate = self
            welcome = w
        }
        NSApp.activate(ignoringOtherApps: true)
        welcome?.makeKeyAndOrderFront(nil)
    }
}

extension Windows {
    /// Closing a window tears its views down, so a running hearing test or room sweep stops with it.
    func windowWillClose(_ notification: Notification) {
        guard let w = notification.object as? NSWindow else { return }
        DispatchQueue.main.async {
            w.contentView = nil
            if w === self.settings { self.settings = nil }
            if w === self.welcome { self.welcome = nil }
        }
    }
}

final class SettingsSectionBox: ObservableObject {
    @Published var value: SettingsSection = .sound
}

private struct SettingsRoot: View {
    @ObservedObject var model: AppModel
    @ObservedObject var box: SettingsSectionBox
    var body: some View {
        SettingsView(model: model, section: $box.value)
    }
}
