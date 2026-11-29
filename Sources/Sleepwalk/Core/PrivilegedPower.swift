import Foundation
import AppKit

/// System power settings that need root: lid-closed ("clamshell") sleep prevention and the
/// Low/High Power mode. Uses a one-time, narrowly scoped sudoers rule that only allows the
/// exact `pmset` invocations below, installed after the user authenticates in a macOS prompt.
enum PrivilegedPower {
    static let sudoersPath = "/etc/sudoers.d/sleepwalk"
    private static let pmset = "/usr/bin/pmset"

    enum Source: String, CaseIterable { case battery = "-b", charger = "-c" }

    /// `pmset powermode` values.
    enum PowerMode {
        static let all = 0...2   // 0 Automatic, 1 Low Power, 2 High Power
        static let high = 2
    }

    /// Every command the sudoers rule permits.
    private static var allowedCommands: [String] {
        var cmds = ["\(pmset) -a disablesleep 0", "\(pmset) -a disablesleep 1"]
        for src in Source.allCases {
            for v in PowerMode.all { cmds.append("\(pmset) \(src.rawValue) powermode \(v)") }
        }
        return cmds
    }

    /// Serializes every privileged pmset call. The access probes below read a value and write it
    /// back; without this, a background probe could interleave with a real change on the main
    /// thread and undo it (e.g. re-disable lid-close sleep right after a session ended).
    private static let lock = NSRecursiveLock()

    // MARK: Setup

    /// True when sudo will run `pmset disablesleep` without a password. Checked by re-applying the
    /// current value (a no-op); `sudo -l` isn't reliable because it ignores NOPASSWD.
    static var canSetSleepDisabled: Bool {
        lock.withLock { sudoPmset(["-a", "disablesleep", isSleepDisabled ? "1" : "0"], log: false) }
    }

    /// True when sudo will run `pmset powermode` without a password (same no-op technique).
    static var canSetPowerMode: Bool {
        lock.withLock {
            guard let modes = powerModes(), let b = modes.battery ?? modes.charger else { return false }
            let src: Source = modes.battery != nil ? .battery : .charger
            return sudoPmset([src.rawValue, "powermode", String(b)], log: false)
        }
    }

    /// Prompts for an admin password and installs the sudoers rule. Returns an error message on failure.
    /// The rule is validated with `visudo` before it's installed, so a bad file can never break sudo.
    @discardableResult
    static func authorize() -> String? {
        // The numeric uid ("#501") can't contain characters that would need escaping in the shell
        // script or that sudoers would misread, unlike a username.
        let rule = "#\(getuid()) ALL=(root) NOPASSWD: " + allowedCommands.joined(separator: ", ")
        let script = """
        tmp=$(/usr/bin/mktemp /tmp/sleepwalk-sudoers.XXXXXX) || exit 1
        printf '%s\\n' '# Installed by Sleepwalk (lid-closed mode / power mode)' '\(rule)' > "$tmp" \
          && /usr/sbin/visudo -cf "$tmp" \
          && /usr/bin/install -S -m 0440 -o root -g wheel "$tmp" \(sudoersPath)
        status=$?; rm -f "$tmp"; exit $status
        """
        return runAsAdmin(script, prompt: "Sleepwalk needs permission to keep your Mac awake with the lid closed.",
                          failure: "Authorization failed")
    }

    /// Removes Sleepwalk's sudoers rule (prompts for an admin password). Returns an error message on failure.
    @discardableResult
    static func deauthorize() -> String? {
        runAsAdmin("/bin/rm -f \(sudoersPath)", prompt: "Sleepwalk will remove its permission to change sleep settings.",
                   failure: "Couldn't remove the setup")
    }

    /// Last resort when the passwordless rule is gone but lid-close sleep is still disabled:
    /// ask for an admin password once to turn sleep back on. Returns true on success.
    static func reenableSleepWithPassword() -> Bool {
        runAsAdmin("\(pmset) -a disablesleep 0", prompt: "Sleepwalk needs your password to let your Mac sleep with the lid closed again.",
                   failure: "") == nil
    }

    /// Whether Sleepwalk's own rule is installed (not some other app's).
    static var isSleepwalkRuleInstalled: Bool {
        FileManager.default.fileExists(atPath: sudoersPath)
    }

    // MARK: Lid-closed sleep

    /// Whether the system-wide SleepDisabled flag is currently set.
    static var isSleepDisabled: Bool {
        Shell.run(pmset, ["-g"]).output.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.first == "SleepDisabled" && parts.last == "1"
        }
    }

    @discardableResult
    static func setSleepDisabled(_ disabled: Bool) -> Bool {
        lock.withLock { sudoPmset(["-a", "disablesleep", disabled ? "1" : "0"]) }
    }

    // MARK: Power mode (0 = Automatic, 1 = Low Power, 2 = High Power)

    /// Current power mode per source, or nil if this Mac doesn't support power modes.
    static func powerModes() -> (battery: Int?, charger: Int?)? {
        let out = Shell.run(pmset, ["-g", "custom"]).output
        var current: Source? = nil
        var battery: Int?, charger: Int?
        for line in out.split(separator: "\n") {
            if line.hasPrefix("Battery Power") { current = .battery; continue }
            if line.hasPrefix("AC Power") { current = .charger; continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2, parts[0] == "powermode", let v = Int(parts[1]) else { continue }
            if current == .battery { battery = v } else if current == .charger { charger = v }
        }
        if battery == nil && charger == nil { return nil }
        return (battery, charger)
    }

    /// Whether this Mac exposes power modes at all (`powermode` appears in pmset).
    static var supportsPowerModes: Bool { powerModes() != nil }

    @discardableResult
    static func setPowerMode(_ mode: Int, for source: Source) -> Bool {
        lock.withLock { sudoPmset([source.rawValue, "powermode", String(mode)]) }
    }

    /// Password fallback for restoring power modes when the passwordless rule is gone.
    static func restorePowerModesWithPassword(_ modes: [(Source, Int)]) -> Bool {
        let script = modes.map { "\(pmset) \($0.0.rawValue) powermode \($0.1)" }.joined(separator: " && ")
        return runAsAdmin(script, prompt: "Sleepwalk needs your password to restore your previous power mode.", failure: "") == nil
    }

    // MARK: Plumbing

    /// Runs a shell script as root via the standard macOS admin prompt. Returns nil on success,
    /// or an error message (including when the user cancels the prompt).
    private static func runAsAdmin(_ script: String, prompt: String, failure: String) -> String? {
        func quoted(_ s: String) -> String {
            "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        let source = "do shell script \(quoted(script)) with administrator privileges with prompt \(quoted(prompt))"
        var error: NSDictionary?
        NSAppleScript(source: source)?.executeAndReturnError(&error)
        if let error { return (error[NSAppleScript.errorMessage] as? String) ?? failure }
        return nil
    }

    private static func sudoPmset(_ args: [String], log: Bool = true) -> Bool {
        let r = Shell.run("/usr/bin/sudo", ["-n", pmset] + args)
        if r.status != 0 && log { NSLog("Sleepwalk: sudo pmset \(args) failed (\(r.status)): \(r.output)") }
        return r.status == 0
    }
}
