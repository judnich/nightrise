import Foundation
import IOKit

/// A system setting Nightrise can hold at a target value while a session is active.
public enum Slot: String, CaseIterable {
    /// `pmset disablesleep`: the Mac stays awake with the lid closed.
    case sleepDisabled = "sleep-disabled"
    /// `pmset -c powermode`: the energy mode used on the power adapter.
    case chargerPowerMode = "power-mode-charger"
    /// `pmset -b powermode`: the energy mode used on battery.
    case batteryPowerMode = "power-mode-battery"

    /// The value Nightrise sets while it holds the slot.
    public var target: Int {
        switch self {
        case .sleepDisabled: return 1
        case .chargerPowerMode, .batteryPowerMode: return PowerMode.high
        }
    }

    /// The `pmset` arguments that set this slot to `value`.
    public func pmsetArguments(_ value: Int) -> [String] {
        switch self {
        case .sleepDisabled: return ["-a", "disablesleep", String(value)]
        case .chargerPowerMode: return ["-c", "powermode", String(value)]
        case .batteryPowerMode: return ["-b", "powermode", String(value)]
        }
    }
}

/// `pmset powermode` values.
public enum PowerMode {
    public static let all = 0...2   // 0 Automatic, 1 Low Power, 2 High Power
    public static let high = 2
}

public struct WriteResult {
    public var ok: Bool, status: Int32, output: String, durationMs: Double
    public init(ok: Bool, status: Int32 = 0, output: String = "", durationMs: Double = 0) {
        self.ok = ok; self.status = status; self.output = output; self.durationMs = durationMs
    }
}

/// Reads and writes slots. The real one talks to macOS; tests use a fake.
public protocol SlotBackend: AnyObject {
    /// The current value of every slot this Mac has. A slot that can't be read is left out.
    func read() -> [Slot: Int]
    func write(_ slot: Slot, _ value: Int) -> WriteResult
}

/// The real backend: reads from the IO registry and `pmset -g`, writes with the passwordless
/// `sudo pmset` rule Nightrise installs.
public final class SystemPower: SlotBackend {
    public static let shared = SystemPower()
    public static let pmset = "/usr/bin/pmset"

    /// Serializes every privileged pmset call: `sudoPmset` holds it while it runs. Code that
    /// reads a value and writes it back, as the app's access probes do, also holds it around
    /// both steps, so that a real change can't land in between and be undone.
    public static let lock = NSRecursiveLock()

    public func read() -> [Slot: Int] {
        var out: [Slot: Int] = [:]
        if let disabled = Self.sleepDisabledReading { out[.sleepDisabled] = disabled ? 1 : 0 }
        if let modes = Self.powerModes() {
            if let b = modes.battery { out[.batteryPowerMode] = b }
            if let c = modes.charger { out[.chargerPowerMode] = c }
        }
        return out
    }

    public func write(_ slot: Slot, _ value: Int) -> WriteResult {
        Self.sudoPmset(slot.pmsetArguments(value))
    }

    /// Whether the system-wide SleepDisabled flag is set. Read from the IO registry (no process
    /// spawn), falling back to `pmset -g` if the property is missing.
    public static var sleepDisabledReading: Bool? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        if root != 0 {
            defer { IOObjectRelease(root) }
            if let v = IORegistryEntryCreateCFProperty(root, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? Bool { return v }
        }
        let result = run(pmset, ["-g"])
        guard result.status == 0, !result.output.isEmpty else { return nil }
        return result.output.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: \.isWhitespace)
            return parts.first == "SleepDisabled" && parts.last == "1"
        }
    }

    public static var isSleepDisabled: Bool { sleepDisabledReading ?? false }

    /// Current power mode per source, or nil if this Mac doesn't support power modes.
    public static func powerModes() -> (battery: Int?, charger: Int?)? {
        parsePowerModes(run(pmset, ["-g", "custom"]).output)
    }

    /// Reads the power modes out of what `pmset -g custom` prints.
    public static func parsePowerModes(_ out: String) -> (battery: Int?, charger: Int?)? {
        enum Section { case battery, charger }
        var current: Section?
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

    /// Runs `sudo -n pmset <args>`: succeeds only while Nightrise's sudoers rule allows it.
    public static func sudoPmset(_ args: [String]) -> WriteResult {
        lock.lock(); defer { lock.unlock() }
        let start = Date()
        let r = run("/usr/bin/sudo", ["-n", pmset] + args)
        return WriteResult(ok: r.status == 0, status: r.status, output: r.output,
                           durationMs: Date().timeIntervalSince(start) * 1000)
    }

    /// Runs an executable (absolute path, no shell) and returns its exit status and combined output.
    ///
    /// Blocks without running the run loop. `Process.waitUntilExit()` spins it, which on the main
    /// thread lets timers and notifications fire in the middle of a settings change.
    @discardableResult
    public static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let exited = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in exited.signal() }
        do { try p.run() } catch { return (-1, "\(error)") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        exited.wait()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
