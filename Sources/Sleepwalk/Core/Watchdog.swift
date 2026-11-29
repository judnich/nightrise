import Foundation

/// A tiny dead-man's switch for the system settings Sleepwalk changes.
///
/// While Sleepwalk holds a persistent change (lid-close sleep disabled, or High Power mode), it keeps
/// a one-line marker file. A per-user launchd agent runs the "Sleepwalk Sleep Guard" helper only
/// while that file exists, at most every 10 seconds: if the app that wrote it is gone (crash,
/// `kill -9`, deleted), the helper puts the settings back with the passwordless `sudo pmset` rule
/// and removes the marker. The helper is copied out of the app bundle, so it keeps working even if
/// the app is deleted. It never prompts and never relaunches anything.
enum Watchdog {
    static let label = "com.judnich.sleepwalk.sleepguard"
    static let helperName = "Sleepwalk Sleep Guard"

    private static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Sleepwalk")
    }
    private static var markerURL: URL { supportDir.appendingPathComponent("held") }
    private static var installedHelperURL: URL { supportDir.appendingPathComponent(helperName) }
    private static var bundledHelperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(helperName)")
    }
    private static func plistURL(_ label: String) -> URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    // MARK: Marker (what to undo if this process disappears)

    /// Write or clear the marker. `battery`/`charger` are the power modes to restore, if any.
    static func update(sleepDisabled: Bool, battery: Int?, charger: Int?) {
        guard sleepDisabled || battery != nil || charger != nil else {
            try? FileManager.default.removeItem(at: markerURL)
            return
        }
        // "pid sleep battery charger": numbers only, "-" for nothing to restore.
        let line = [String(ProcessInfo.processInfo.processIdentifier), sleepDisabled ? "1" : "0",
                    battery.map(String.init) ?? "-", charger.map(String.init) ?? "-"].joined(separator: " ")
        try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
        try? (line + "\n").write(to: markerURL, atomically: true, encoding: .utf8)
    }

    // MARK: Agent

    private static var plist: [String: Any] {
        [
            "Label": label,
            "ProgramArguments": [installedHelperURL.path],
            // Shown under Sleepwalk in System Settings › Login Items.
            "AssociatedBundleIdentifiers": [Bundle.main.bundleIdentifier ?? "com.judnich.sleepwalk"],
            // Run only while the marker exists (including at login); launchd re-runs it after
            // each exit, no more often than ThrottleInterval.
            "KeepAlive": ["PathState": [markerURL.path: true]],
            "ThrottleInterval": 10,
            "ProcessType": "Background",
        ]
    }

    /// Install (or update) the helper and agent, and load it. Cheap and idempotent; safe to call
    /// on every launch. Does nothing when run outside an app bundle that contains the helper.
    static func install() {
        let fm = FileManager.default
        guard let bundled = try? Data(contentsOf: bundledHelperURL) else { return }

        var changed = false
        if (try? Data(contentsOf: installedHelperURL)) != bundled {
            try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: installedHelperURL)
            try? fm.copyItem(at: bundledHelperURL, to: installedHelperURL)
            changed = true
        }
        guard let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) else { return }
        if (try? Data(contentsOf: plistURL(label))) != data {
            try? fm.createDirectory(at: plistURL(label).deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: plistURL(label), options: .atomic)
            changed = true
        }
        if changed { Shell.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"]) }   // reload new contents
        if Shell.run("/bin/launchctl", ["print", "gui/\(getuid())/\(label)"]).status != 0 {
            Shell.run("/bin/launchctl", ["bootstrap", "gui/\(getuid())", plistURL(label).path])
        }
    }

    /// The agent is installed (its plist is present).
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: plistURL(label).path) }

    /// Remove the agent, helper and marker (Uninstall). Call after the settings have been restored.
    static func uninstall() {
        Shell.run("/bin/launchctl", ["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plistURL(label))
        try? FileManager.default.removeItem(at: supportDir)
    }
}
