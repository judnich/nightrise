import Foundation
import IOKit
import notify

/// Poll intervals for a signal that can't be subscribed to: start short, double after every
/// quiet check up to a ceiling, and drop back to the start when something changes.
public struct Backoff {
    public let minimum: TimeInterval, maximum: TimeInterval
    private var upcoming: TimeInterval

    public init(minimum: TimeInterval = 10, maximum: TimeInterval = 300) {
        self.minimum = minimum; self.maximum = maximum; upcoming = minimum
    }

    /// The delay before the next check; each call doubles the one after it.
    public mutating func next() -> TimeInterval {
        let d = upcoming
        upcoming = min(upcoming * 2, maximum)
        return d
    }

    public mutating func reset() { upcoming = minimum }
}

/// Tells the app when power settings (energy modes, sleep-disabled) may have changed.
///
/// macOS posts a notification whenever any `pmset` setting changes, whoever changed it, so
/// normally nothing is polled. The notification name is undocumented; if it ever can't be
/// registered, this falls back to polling with `Backoff`, and only while `pollingNeeded` says a
/// claim is held.
public final class PrefsWatcher {
    public static let notificationName = "com.apple.system.powermanagement.prefschange"

    public private(set) var isSubscribed = false
    private var token: Int32 = 0
    private let onChange: (_ trigger: String) -> Void
    private var debounce: DispatchWorkItem?
    private var backoff: Backoff
    private var pollTimer: DispatchSourceTimer?
    /// Polling only runs while this returns true.
    public var pollingNeeded: () -> Bool = { false }

    /// `onChange` is called on the main queue. `forcePolling` skips the subscription, which lets
    /// the checks exercise the fallback with a short `backoff`.
    public init(forcePolling: Bool = false, backoff: Backoff = Backoff(), onChange: @escaping (_ trigger: String) -> Void) {
        self.onChange = onChange
        self.backoff = backoff
        guard !forcePolling else { return }
        let status = notify_register_dispatch(Self.notificationName, &token, .main) { [weak self] _ in
            self?.notified()
        }
        isSubscribed = status == NOTIFY_STATUS_OK
    }

    deinit {
        if isSubscribed { notify_cancel(token) }
        pollTimer?.cancel()
    }

    /// Several notifications can arrive for one change; act once they settle.
    private func notified() {
        debounce?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.onChange("prefs-notification") }
        debounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: work)
    }

    /// Call at every decision point and whenever a change is seen: restarts fallback polling at
    /// its shortest interval. Does nothing while the notification is working.
    public func kick() {
        guard !isSubscribed else { return }
        backoff.reset()
        schedulePoll()
    }

    private func schedulePoll() {
        pollTimer?.cancel()
        pollTimer = nil
        guard pollingNeeded() else { return }
        let delay = backoff.next()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + delay, leeway: .milliseconds(Int(delay * 100)))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.onChange("poll")      // the handler calls kick() if it saw a change
            if self.pollTimer === timer { self.schedulePoll() }
        }
        pollTimer = timer
        timer.resume()
    }
}

/// Tells the app when the lid may have opened or closed.
///
/// The event also fires when nothing about the lid changed (for example on every plug and
/// unplug), so the handler has to re-read the lid state to learn whether it moved.
public final class LidWatcher {
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private let onEvent: () -> Void
    public private(set) var isSubscribed = false

    /// kIOPMMessageClamshellStateChange
    private static let clamshellMessage: UInt32 = 0xE003_4100

    /// `onEvent` is called on the main queue.
    public init(onEvent: @escaping () -> Void) {
        self.onEvent = onEvent
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return }
        defer { IOObjectRelease(root) }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        IONotificationPortSetDispatchQueue(port, .main)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let kr = IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { refcon, _, type, _ in
            guard type == LidWatcher.clamshellMessage, let refcon else { return }
            Unmanaged<LidWatcher>.fromOpaque(refcon).takeUnretainedValue().onEvent()
        }, refcon, &notifier)
        isSubscribed = kr == KERN_SUCCESS
    }

    deinit {
        if notifier != 0 { IOObjectRelease(notifier) }
        if let port { IONotificationPortDestroy(port) }
    }

    /// True when the lid is closed (IOPMrootDomain's AppleClamshellState).
    public static var isLidClosed: Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        return (value as? Bool) ?? false
    }
}

/// Makes sure only one copy of Nightrise manages system settings: an exclusive lock on a file,
/// held for the life of the process and released by the kernel however the process ends.
public final class InstanceLock {
    private let fd: Int32

    /// Returns nil if another process holds the lock.
    public init?(at url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        self.fd = fd
    }

    deinit { flock(fd, LOCK_UN); close(fd) }
}
