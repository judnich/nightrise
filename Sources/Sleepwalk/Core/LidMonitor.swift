import Foundation
import IOKit
import CoreGraphics

/// Lid (clamshell) state and display helpers.
///
/// With `pmset disablesleep 1` (lid-closed mode), macOS no longer sleeps on lid close, and it
/// also leaves the built-in display powered. Sleepwalk never wants the built-in panel on with the
/// lid shut, so on close it asks the display to sleep (unless an external display is in use).
enum LidMonitor {
    /// True when the lid is closed (IOPMrootDomain's AppleClamshellState).
    static var isLidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }

    /// True when any non-built-in display is online (e.g. an external monitor in clamshell use).
    static var hasExternalDisplay: Bool {
        onlineDisplays.contains { CGDisplayIsBuiltin($0) == 0 }
    }

    /// True when a built-in display is online and not asleep.
    static var isBuiltInDisplayAwake: Bool {
        onlineDisplays.contains { CGDisplayIsBuiltin($0) != 0 && CGDisplayIsAsleep($0) == 0 }
    }

    private static var onlineDisplays: [CGDirectDisplayID] {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return [] }
        return Array(ids.prefix(Int(count)))
    }

    /// Put the display(s) to sleep now. Needs no privileges.
    static func sleepDisplayNow() {
        Shell.run("/usr/bin/pmset", ["displaysleepnow"])
    }

    /// Put the whole Mac to sleep now. Needs no privileges.
    static func sleepSystemNow() {
        Shell.run("/usr/bin/pmset", ["sleepnow"])
    }
}
