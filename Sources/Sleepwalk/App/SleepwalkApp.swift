import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Snapshot debug runs use a controller that never touches the saved session or system settings.
    @MainActor lazy var controller = AwakeController(persistSession: !DebugTools.isSnapshotRun)
    @MainActor var statusItem: StatusItemController?
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Route kill/Ctrl-C/logout signals through a normal quit so system settings get restored.
        // Installed first, before the controller can change any system settings.
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { NSApplication.shared.terminate(nil) }
            src.resume()
            signalSources.append(src)
        }
        // One copy at a time: two would fight over the same settings and system power state.
        if !DebugTools.isSnapshotRun, Self.anotherCopyIsRunning {
            NSLog("Sleepwalk: another copy is already running; quitting this one")
            exit(0)
        }
        MainActor.assumeIsolated {
            let item = StatusItemController(controller: controller)
            statusItem = item
            PanelSnapshot.runIfRequested(item: item, controller: controller)
            TransitionSnapshot.runIfRequested(item: item, controller: controller)
            ScreenshotTool.runIfRequested(item: item, controller: controller)
            SettingsRecording.runIfRequested(item: item, controller: controller)
        }
    }

    private static var anotherCopyIsRunning: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let me = ProcessInfo.processInfo.processIdentifier
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.processIdentifier != me }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { controller.shutdown() }
    }
}

/// Plain AppKit entry point. There is deliberately no SwiftUI `App`/`Scene`: even an empty
/// `Settings` scene makes SwiftUI open a blank window whenever the app is activated.
@main
enum SleepwalkMain {
    @MainActor static let delegate = AppDelegate()

    static func main() {
        MainActor.assumeIsolated {
            PreviewRenderer.runIfRequested()
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.delegate = delegate
            app.run()
        }
    }
}
