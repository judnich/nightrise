import AppKit
import NightriseCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Snapshot debug runs use a controller that never touches the saved session or system settings.
    @MainActor lazy var controller = AwakeController(persistSession: !DebugTools.isSnapshotRun)
    @MainActor var statusItem: StatusItemController?
    private var signalSources: [DispatchSourceSignal] = []
    /// Held for the life of the process, so only one copy ever manages system settings.
    private var instanceLock: InstanceLock?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Route kill/Ctrl-C/logout signals through a normal quit so system settings get restored.
        // Installed first, before the controller can change any system settings.
        for sig in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { MainActor.assumeIsolated { AppDelegate.quit() } }
            src.resume()
            signalSources.append(src)
        }
        // One copy at a time: two would fight over the same settings and system power state.
        // The lock file is the guarantee, since the kernel releases it however a copy dies.
        if !DebugTools.isSnapshotRun {
            instanceLock = InstanceLock(at: AwakeController.supportDir.appendingPathComponent("owner.lock"))
            if instanceLock == nil {
                NSLog("Nightrise: another copy is already running; quitting this one")
                exit(0)
            }
        }
        MainActor.assumeIsolated {
            AppIcon.followAppearance()
            let item = StatusItemController(controller: controller)
            statusItem = item
            // "Open at login" was switched off: don't wait for a click to say so.
            if !DebugTools.isSnapshotRun, controller.loginItemOff {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { MainActor.assumeIsolated { item.openPanel() } }
            }
            // While the utilization window is open, readings are written as they are taken.
            if !DebugTools.isSnapshotRun { UtilizationHelper.watch { [controller] open in controller.activity.detailOpen = open } }
            PanelSnapshot.runIfRequested(item: item, controller: controller)
            TransitionSnapshot.runIfRequested(item: item, controller: controller)
            ScreenshotTool.runIfRequested(item: item, controller: controller)
            SettingsRecording.runIfRequested(item: item, controller: controller)
        }
    }

    /// Set by the ways of quitting that are meant: the popup's Close and Uninstall, and a
    /// signal (the installer replacing the app).
    @MainActor private static var quitMeant = false

    /// Quits Nightrise on purpose.
    @MainActor static func quit() {
        quitMeant = true
        NSApplication.shared.terminate(nil)
    }

    /// Nightrise only quits when asked to in its own popup, or when the Mac is logging out,
    /// restarting or shutting down. Any other request to quit closes its windows and leaves it
    /// running in the menu bar, still keeping the Mac awake.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            if Self.quitMeant || DebugTools.isSnapshotRun { return .terminateNow }
            let reason = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: kAEQuitReason)?.typeCodeValue
            let leaving: [OSType] = [kAELogOut, kAEReallyLogOut, kAERestart, kAEShowRestartDialog, kAEShutDown, kAEShowShutdownDialog]
            if let reason, leaving.contains(reason) { return .terminateNow }
            for window in sender.windows where window.styleMask.contains(.titled) && !(window is NSPanel) && (window.isVisible || window.isMiniaturized) {
                window.close()
            }
            return .terminateCancel
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            UtilizationHelper.close()
            controller.shutdown()
        }
    }
}

/// Plain AppKit entry point. There is deliberately no SwiftUI `App`/`Scene`: even an empty
/// `Settings` scene makes SwiftUI open a blank window whenever the app is activated.
@main
enum NightriseMain {
    @MainActor static let delegate = AppDelegate()

    static func main() {
        MainActor.assumeIsolated {
            PreviewRenderer.runIfRequested()
            PreviewRenderer.runPlotIfRequested()
            PreviewRenderer.runDetailIfRequested()
            PreviewRenderer.writeIconIfRequested()
            if UtilizationApp.isCurrentProcess { UtilizationApp.run() }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            app.delegate = delegate
            app.run()
        }
    }
}
