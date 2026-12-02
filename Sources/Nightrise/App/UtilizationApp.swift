import AppKit
import NightriseCore

/// The System Utilization window runs as a small app of its own, kept inside Nightrise.app. It
/// has a Dock icon and a place in the Command-Tab switcher, and quitting it there quits only
/// the window: Nightrise itself stays in the menu bar, keeping the Mac awake. It is the same
/// program started from a second bundle, and it only ever reads the journal.
@MainActor
final class UtilizationApp: NSObject, NSApplicationDelegate {
    nonisolated static let mainBundleID = "com.judnich.nightrise"
    nonisolated static let bundleID = "com.judnich.nightrise.utilization"
    nonisolated static var isCurrentProcess: Bool { Bundle.main.bundleIdentifier == bundleID }
    /// Posted by Nightrise each time it records an event (the power source changing, a session
    /// starting, the lid closing), so that an open window shows it at once.
    nonisolated static let eventNotification = Notification.Name("com.judnich.nightrise.event")

    private var window: DetailWindowController?
    private static let delegate = UtilizationApp()

    /// Runs this process as the utilization window. Never returns.
    static func run() -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        app.mainMenu = makeMenu()
        app.run()
        exit(0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppIcon.followAppearance()
        let url = AwakeController.supportDir.appendingPathComponent("journal.db")
        let journal: Journal
        do {
            journal = try Journal.openReadOnly(at: url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Nightrise's history couldn't be opened"
            alert.informativeText = "\(error)"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        let store = ActivityStore()
        store.attach(journal)
        let controller = DetailWindowController(store: store)
        window = controller
        controller.show()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    private static func makeMenu() -> NSMenu {
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "Hide System Utilization", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        let others = app.addItem(withTitle: "Hide Others", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
        others.keyEquivalentModifierMask = [.command, .option]
        app.addItem(withTitle: "Show All", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Quit System Utilization", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        main.addItem(withTitle: "Nightrise · System Utilization", action: nil, keyEquivalent: "").submenu = app
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        window.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = window
        NSApp.windowsMenu = window
        return main
    }
}

/// Nightrise's side of the utilization window: opening it, knowing whether it is open, and
/// closing it when Nightrise quits.
@MainActor
enum UtilizationHelper {
    /// The helper app inside Nightrise.app, if this copy was built with one.
    static var helperURL: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/Nightrise · System Utilization.app")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static var isOpen: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: UtilizationApp.bundleID).isEmpty }

    /// Opens the window (or brings it forward). False when there is no helper to open.
    static func open() -> Bool {
        guard let url = helperURL else { return false }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
        return true
    }

    /// Calls `change` now and whenever the window's process starts or ends.
    static func watch(_ change: @escaping @MainActor (Bool) -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        for (name, open) in [(NSWorkspace.didLaunchApplicationNotification, true), (NSWorkspace.didTerminateApplicationNotification, false)] {
            center.addObserver(forName: name, object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard app?.bundleIdentifier == UtilizationApp.bundleID else { return }
                MainActor.assumeIsolated { change(open) }
            }
        }
        change(isOpen)
    }

    static func close() {
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: UtilizationApp.bundleID) { app.terminate() }
    }
}
