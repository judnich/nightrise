import Foundation
import NightriseCore

/// The admin side of changing system power settings: lid-closed ("clamshell") sleep prevention
/// and the energy mode need root. Nightrise uses a one-time, narrowly scoped sudoers rule that
/// only allows the exact `pmset` invocations below, installed after the user authenticates in a
/// macOS prompt. The reads and writes themselves live in `NightriseCore.SystemPower`.
enum PrivilegedPower {
    static let sudoersPath = "/etc/sudoers.d/nightrise"
    private static let pmset = SystemPower.pmset

    /// Every command the sudoers rule permits.
    private static var allowedCommands: [String] {
        var cmds = ["\(pmset) -a disablesleep 0", "\(pmset) -a disablesleep 1"]
        for slot in [Slot.batteryPowerMode, .chargerPowerMode] {
            for v in PowerMode.all { cmds.append("\(pmset) " + slot.pmsetArguments(v).joined(separator: " ")) }
        }
        return cmds
    }

    // MARK: Setup

    /// Never issue an unjournaled disable. When already disabled, check the policy
    /// without writing: a stale one could otherwise reverse a concurrent restore.
    /// Only the actual sudo -n write proves passwordless access.
    static var canSetSleepDisabled: Bool {
        SystemPower.lock.withLock {
            guard let disabled = SystemPower.sleepDisabledReading else { return false }
            if disabled {
                return SystemPower.run("/usr/bin/sudo", ["-n", "-l", pmset] + Slot.sleepDisabled.pmsetArguments(0)).status == 0
            }
            return SystemPower.sudoPmset(Slot.sleepDisabled.pmsetArguments(0)).ok
        }
    }

    /// True when sudo will run `pmset powermode` without a password (same no-op technique).
    static var canSetPowerMode: Bool {
        SystemPower.lock.withLock {
            guard let modes = SystemPower.powerModes() else { return false }
            if let b = modes.battery { return SystemPower.sudoPmset(Slot.batteryPowerMode.pmsetArguments(b)).ok }
            if let c = modes.charger { return SystemPower.sudoPmset(Slot.chargerPowerMode.pmsetArguments(c)).ok }
            return false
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
        tmp=$(/usr/bin/mktemp /tmp/nightrise-sudoers.XXXXXX) || exit 1
        printf '%s\\n' '# Installed by Nightrise (lid-closed mode / power mode)' '\(rule)' > "$tmp" \
          && /usr/sbin/visudo -cf "$tmp" \
          && /usr/bin/install -S -m 0440 -o root -g wheel "$tmp" \(sudoersPath)
        status=$?; rm -f "$tmp"; exit $status
        """
        return runAsAdmin(script, prompt: "Nightrise needs permission to keep your Mac awake with the lid closed.",
                          failure: "Authorization failed")
    }

    /// Removes Nightrise's sudoers rule (prompts for an admin password). Returns an error message on failure.
    @discardableResult
    static func deauthorize() -> String? {
        runAsAdmin("/bin/rm -f \(sudoersPath)", prompt: "Nightrise will remove its permission to change sleep settings.",
                   failure: "Couldn't remove the setup")
    }

    /// Last resort when the passwordless rule is gone but Nightrise still has settings to put
    /// back: ask for an admin password once and restore them. Returns true on success.
    static func restoreWithPassword(_ values: [(slot: Slot, original: Int)]) -> Bool {
        guard !values.isEmpty else { return true }
        let script = values.map { "\(pmset) " + $0.slot.pmsetArguments($0.original).joined(separator: " ") }.joined(separator: " && ")
        let prompt = values.contains { $0.slot == .sleepDisabled }
            ? "Nightrise needs your password to let your Mac sleep with the lid closed again."
            : "Nightrise needs your password to restore your previous power mode."
        return runAsAdmin(script, prompt: prompt, failure: "") == nil
    }

    /// Whether Nightrise's own rule is installed (not some other app's).
    static var isNightriseRuleInstalled: Bool {
        FileManager.default.fileExists(atPath: sudoersPath)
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
}
