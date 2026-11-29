import Foundation
import Combine
import ServiceManagement

/// The core state machine: decides what Sleepwalk should be holding right now.
///
/// While a session is active Sleepwalk always prevents idle *system* sleep, so running work isn't
/// paused. Optional extras: stay awake with the lid closed (`pmset disablesleep`), keep the display
/// on, and switch to High Power mode. Everything is undone when the session ends or the app quits,
/// and anything left behind by a crash is undone on the next launch.
///
/// UI state lives here too, because SwiftUI's `@State` needs Xcode's macro plugin and this
/// project builds with just the command line tools.
@MainActor
final class AwakeController: ObservableObject {
    enum Session: Equatable {
        case indefinite
        case until(Date)
    }

    enum Page { case main, settings }

    // MARK: Session state

    @Published private(set) var session: Session? = nil
    /// When the current session began (kept across extends/limits and relaunches), for progress.
    @Published private(set) var sessionStart: Date? = nil
    @Published private(set) var now: Date = Date()
    @Published private(set) var lastEndReason: String? = nil

    // MARK: UI state

    @Published var page: Page = .main {
        didSet {
            // Resize the panel now, before the new page renders into the old window size.
            onPageChange?()
            if page == .settings {
                // Setup and the login item may have changed outside the app.
                refreshAuthorizationInBackground()
                let login = SMAppService.mainApp.status == .enabled
                if launchAtLoginEnabled != login { launchAtLoginEnabled = login }
            }
        }
    }
    /// Set by the status item to resize the panel synchronously when the page changes.
    var onPageChange: (() -> Void)?
    @Published var showCustom = false
    @Published var customMinutes: Int { didSet { if persistSession { defaults.set(customMinutes, forKey: Keys.customMinutes) } } }
    /// Absolute end time chosen in Custom › Until. Always on a quarter hour, 15 min to 24 h ahead.
    @Published var untilTarget: Date = AwakeController.defaultUntilTarget()
    @Published var setupError: String? = nil

    /// Briefly true after clicking the locked "Keep display on" row in a --no-keep-display-on build.
    @Published private(set) var showDisplayLockedNotice = false
    private var noticeGeneration = 0

    func flashDisplayLockedNotice() {
        noticeGeneration += 1
        let generation = noticeGeneration
        showDisplayLockedNotice = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.noticeGeneration == generation else { return }
            self.showDisplayLockedNotice = false
        }
    }

    enum EditField { case duration, until }
    /// Which Custom value is being typed into, if any.
    @Published var editing: EditField? = nil
    @Published var editText: String = ""

    // MARK: Settings (persisted)

    @Published var keepDisplayOn: Bool { didSet { save(keepDisplayOn, Keys.keepDisplayOn) } }
    @Published var lidClosedMode: Bool { didSet { save(lidClosedMode, Keys.lidClosedMode) } }
    @Published var highPowerMode: Bool { didSet { save(highPowerMode, Keys.highPowerMode) } }
    /// Ends the session when on battery below this percent. 0 disables the limit.
    @Published var batteryCutoffPercent: Int { didSet { save(batteryCutoffPercent, Keys.batteryCutoff) } }
    @Published var showCountdownInMenuBar: Bool { didSet { save(showCountdownInMenuBar, Keys.showCountdown) } }
    /// On launch, resume the session that was running when Sleepwalk last quit (if still valid).
    @Published var restoreSessionOnLaunch: Bool { didSet { save(restoreSessionOnLaunch, Keys.restoreSessionOnLaunch) } }

    // MARK: Capabilities

    @Published private(set) var lidClosedAuthorized = false
    @Published private(set) var powerModeAuthorized = false
    /// Sleepwalk's own sudoers rule is present (so Settings can offer to remove it).
    @Published private(set) var setupInstalled = false
    let supportsPowerModes = PrivilegedPower.supportsPowerModes
    let power = PowerMonitor()

    // MARK: Private

    private let defaults = UserDefaults.standard
    private var assertion: PowerAssertion?
    private var appliedSleepDisabled = false
    private var appliedHighPower = false
    /// The user cancelled the password prompt for re-enabling lid-close sleep; don't re-prompt.
    private var declinedPasswordRestore = false
    private var lastFailedSleepDisable = Date.distantPast
    /// Keeps App Nap from delaying the ticker (and so the end of a timed session) while active.
    private var sessionActivity: NSObjectProtocol?
    private var lidWasClosed = LidMonitor.isLidClosed
    private var lastLidDisplaySleep = Date.distantPast
    private var ticker: Timer?
    private var cancellables = Set<AnyCancellable>()

    private enum Keys {
        static let keepDisplayOn = "keepDisplayOn"
        static let lidClosedMode = "lidClosedMode"
        static let highPowerMode = "highPowerMode"
        static let batteryCutoff = "batteryCutoff"
        static let showCountdown = "showCountdownInMenuBar"
        static let restoreSessionOnLaunch = "restoreSessionOnLaunch"
        static let customMinutes = "customMinutes"
        // The last mode the user picked, reused by the header switch. Absent = ∞ (first install).
        static let lastModeKind = "lastMode.kind"         // a ModeKind raw value
        static let lastModeMinutes = "lastMode.minutes"   // duration, or the until-session's length
        static let lastModeHour = "lastMode.hour"         // until: clock time
        static let lastModeMinute = "lastMode.minute"
        // The session that was running when the app last quit, so it can resume.
        static let savedSessionKind = "session.kind"      // a SessionKind raw value
        static let savedSessionEnd = "session.end"        // Date, for a timed session
        static let savedSessionStart = "session.start"    // Date
        // Crash recovery: what we changed system-wide and must undo.
        static let didDisableSleep = "recovery.didDisableSleep"
        static let savedBatteryMode = "recovery.savedBatteryPowerMode"
        static let savedChargerMode = "recovery.savedChargerPowerMode"
    }

    /// Debug/preview: behave as if the one-time setup hasn't been done.
    nonisolated(unsafe) static var debugPretendUnauthorized = false
    /// Debug screenshots: show the approved state even when the admin rule isn't installed.
    nonisolated(unsafe) static var debugPretendAuthorized = false

    /// False for debug render/snapshot runs so they never touch the user's saved session.
    private let persistSession: Bool

    init(persistSession: Bool = true) {
        self.persistSession = persistSession
        // Always off in builds without the feature, whatever an earlier install stored.
        keepDisplayOn = BuildOptions.keepDisplayOnAvailable && defaults.bool(forKey: Keys.keepDisplayOn)
        lidClosedMode = defaults.object(forKey: Keys.lidClosedMode) as? Bool ?? true
        highPowerMode = defaults.bool(forKey: Keys.highPowerMode)
        batteryCutoffPercent = defaults.object(forKey: Keys.batteryCutoff) as? Int ?? 20
        showCountdownInMenuBar = defaults.object(forKey: Keys.showCountdown) as? Bool ?? true
        restoreSessionOnLaunch = defaults.object(forKey: Keys.restoreSessionOnLaunch) as? Bool ?? true
        customMinutes = defaults.object(forKey: Keys.customMinutes) as? Int ?? 90

        if persistSession {
            Watchdog.install()
            recoverFromPreviousRun()
        }
        refreshAuthorization()

        power.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.reevaluate() } }
            .store(in: &cancellables)

        // Resume whatever was running when Sleepwalk last quit. Sleepwalk never starts a session
        // on its own otherwise; a stop, timer end, or battery cutoff all saved "off".
        if persistSession {
            if restoreSessionOnLaunch, let saved = loadSavedSession() {
                sessionStart = defaults.object(forKey: Keys.savedSessionStart) as? Date
                start(saved, keepingStart: true)
            } else {
                saveSession(nil)   // don't let a stale session resurface later
            }
        }
    }

    // MARK: Actions

    func start(_ session: Session, keepingStart: Bool = false) {
        // Re-check setup without blocking the click; the result re-applies via reevaluate().
        if persistSession { refreshAuthorizationInBackground() }
        lastEndReason = nil
        if !keepingStart || sessionStart == nil { sessionStart = Date() }
        self.session = session
        saveSession(session)
        showCustom = false
        startTicker()
        reevaluate()
    }

    /// User picked a duration (preset or custom).
    func start(minutes: Int) {
        rememberMode(.duration, minutes: minutes)
        start(.until(Self.endDate(afterMinutes: minutes)))
    }

    /// User picked ∞.
    func startIndefinite() {
        rememberMode(.indefinite)
        start(.indefinite)
    }

    /// User picked an end time.
    func startUntilPickedTime() {
        clampUntilTarget()
        let comps = Calendar.current.dateComponents([.hour, .minute], from: untilTarget)
        let length = max(1, Int((untilTarget.timeIntervalSinceNow / 60).rounded()))
        rememberMode(.until, minutes: length, hour: comps.hour, minute: comps.minute)
        start(.until(untilTarget))
    }

    /// The header switch: start whatever mode was used last (∞ on first install).
    /// - duration: a fresh session of the same length.
    /// - until: the same clock time if it's still ahead today, otherwise the same length as before.
    func startLastMode() {
        switch defaults.string(forKey: Keys.lastModeKind).flatMap(ModeKind.init) {
        case .duration:
            let m = defaults.integer(forKey: Keys.lastModeMinutes)
            if m > 0 { start(.until(Self.endDate(afterMinutes: m))); return }
        case .until:
            let cal = Calendar.current
            if let h = defaults.object(forKey: Keys.lastModeHour) as? Int,
               let mm = defaults.object(forKey: Keys.lastModeMinute) as? Int,
               let today = cal.date(bySettingHour: h, minute: mm, second: 0, of: Date()),
               today > Date().addingTimeInterval(60) {
                start(.until(today)); return
            }
            let m = defaults.integer(forKey: Keys.lastModeMinutes)
            if m > 0 { start(.until(Self.endDate(afterMinutes: m))); return }
        case .indefinite, nil:
            break
        }
        start(.indefinite)
    }

    /// How a session was last started, for the header switch.
    private enum ModeKind: String { case indefinite, duration, until }
    /// How a running session is saved for resuming.
    private enum SessionKind: String { case indefinite, until }

    static func endDate(afterMinutes minutes: Int, from start: Date = Date()) -> Date {
        start.addingTimeInterval(TimeInterval(minutes * 60))
    }

    /// The range the Custom duration steppers cover, in minutes (5 min to 24 h). A typed value
    /// can go as low as 1 minute.
    static let customMinutesRange = 5...(24 * 60)

    private func rememberMode(_ kind: ModeKind, minutes: Int? = nil, hour: Int? = nil, minute: Int? = nil) {
        guard persistSession else { return }
        defaults.set(kind.rawValue, forKey: Keys.lastModeKind)
        for (key, value) in [(Keys.lastModeMinutes, minutes), (Keys.lastModeHour, hour), (Keys.lastModeMinute, minute)] {
            if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
        }
    }

    // MARK: Custom pickers

    /// Duration steps get coarser as the value grows: 5 min under 1 h, 15 min under 4 h, then 30 min.
    func adjustCustomMinutes(up: Bool) {
        let m = customMinutes
        let step = up ? (m < 60 ? 5 : m < 240 ? 15 : 30) : (m <= 60 ? 5 : m <= 240 ? 15 : 30)
        var next = up ? m + step : m - step
        next = (next / step) * step              // snap to the step grid
        customMinutes = min(max(next, Self.customMinutesRange.lowerBound), Self.customMinutesRange.upperBound)
    }

    func beginEditing(_ field: EditField) {
        editText = ""
        editing = field
    }

    /// Apply typed text; invalid input just leaves the previous value.
    func commitEditing() {
        guard let field = editing else { return }
        switch field {
        case .duration:
            if let m = InputParsing.minutes(from: editText) { customMinutes = m }
        case .until:
            if let d = InputParsing.time(from: editText) { untilTarget = d }
        }
        editing = nil
    }

    func cancelEditing() { editing = nil }

    func adjustUntilTarget(up: Bool) {
        untilTarget = untilTarget.addingTimeInterval(up ? Self.quarterHour : -Self.quarterHour)
        clampUntilTarget()
    }

    /// Keep the target in range (e.g. after the panel sat open while time passed).
    /// Only out-of-range values move (to the nearest valid quarter hour); a typed time like 14:05
    /// that's still ahead is kept exactly.
    func clampUntilTarget() {
        let now = Date()
        if untilTarget < now.addingTimeInterval(60) { untilTarget = Self.roundUpToQuarter(now.addingTimeInterval(60)) }
        let latest = now.addingTimeInterval(24 * 3600)
        if untilTarget > latest { untilTarget = Self.roundUpToQuarter(latest.addingTimeInterval(-Self.quarterHour)) }
    }

    static let quarterHour: TimeInterval = 15 * 60

    /// Whether the Until pill's − / + can step another quarter hour within range.
    var canDecrementUntil: Bool { untilTarget.timeIntervalSinceNow > Self.quarterHour + 60 }
    var canIncrementUntil: Bool { untilTarget.timeIntervalSinceNow < 24 * 3600 - Self.quarterHour }

    static func defaultUntilTarget() -> Date {
        roundUpToQuarter(Date().addingTimeInterval(3600))
    }

    static func roundUpToQuarter(_ d: Date) -> Date {
        let t = d.timeIntervalSinceReferenceDate
        return Date(timeIntervalSinceReferenceDate: (t / quarterHour).rounded(.up) * quarterHour)
    }

    func extend(minutes: Int) {
        guard case .until(let end) = session else { return }
        start(.until(Self.endDate(afterMinutes: minutes, from: max(end, Date()))), keepingStart: true)
    }

    /// Fraction of a timed session already elapsed (0...1), for the progress bar.
    var elapsedFraction: Double? {
        guard let end = endDate, let begin = sessionStart else { return nil }
        let total = end.timeIntervalSince(begin)
        guard total > 0 else { return nil }
        return min(max(now.timeIntervalSince(begin) / total, 0), 1)
    }

    func stop(reason: String? = nil) {
        session = nil
        sessionStart = nil
        saveSession(nil)
        lastEndReason = reason
        stopTicker()
        reevaluate()
    }

    /// Release everything; called when the app quits. The saved session is kept so it resumes
    /// on next launch (only an explicit stop, or the session ending, clears it).
    func shutdown() {
        declinedPasswordRestore = false   // one last chance to restore lid-close sleep on quit
        session = nil
        reevaluate()
        // After an Uninstall, leave no preferences behind (last, so nothing above rewrites them).
        if eraseSettingsOnQuit, let id = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: id)
        }
    }

    /// Set once Uninstall has removed everything else; `shutdown()` then erases the preferences.
    private var eraseSettingsOnQuit = false

    /// Set by the status item: shows the "Close or uninstall" dialog (Close / Uninstall / Cancel).
    var requestShutdown: (() -> Void)?

    /// Hooks so the panel can stay open around the macOS password prompt.
    var willAuthorize: (() -> Void)?
    var didAuthorize: (() -> Void)?

    func authorizeSystemSettings() {
        willAuthorize?()
        setupError = PrivilegedPower.authorize()
        refreshAuthorization()
        didAuthorize?()
    }

    /// Uninstall: undo any system changes we're holding, then remove everything Sleepwalk installed
    /// outside its app bundle: the sudoers rule, the Sleep Guard, the login item and (on quit) the
    /// preferences. Returns true when all of it is gone and the app should quit. Returns false if
    /// the admin prompt was cancelled or a setting couldn't be restored; then nothing else is
    /// removed and Sleepwalk (and any session) keeps running.
    func uninstall() -> Bool {
        // Nothing may re-apply lid-closed or High Power mode while the admin prompt is up: once the
        // rule is gone they couldn't be undone without another password.
        uninstalling = true
        if appliedSleepDisabled, defaults.bool(forKey: Keys.didDisableSleep), PrivilegedPower.setSleepDisabled(false) {
            appliedSleepDisabled = false
            defaults.set(false, forKey: Keys.didDisableSleep)
            syncWatchdog()
        }
        if appliedHighPower { restorePowerModes(); appliedHighPower = defaults.object(forKey: Keys.savedBatteryMode) != nil || defaults.object(forKey: Keys.savedChargerMode) != nil }
        willAuthorize?()
        // Remove the sudoers rule if it's ours and present (admin prompt); nothing to do otherwise.
        setupError = PrivilegedPower.isSleepwalkRuleInstalled ? PrivilegedPower.deauthorize() : nil
        // The rest goes too, once nothing is left for the Sleep Guard to restore.
        let done = setupError == nil && !defaults.bool(forKey: Keys.didDisableSleep) && !appliedHighPower
        if done {
            Watchdog.uninstall()
            // Otherwise macOS would relaunch Sleepwalk at the next login, reinstalling the Sleep Guard.
            if SMAppService.mainApp.status == .enabled { setLaunchAtLogin(false) }
            eraseSettingsOnQuit = true
        }
        if !done { uninstalling = false }   // cancelled: the session picks its settings back up
        refreshAuthorization()
        didAuthorize?()
        return done
    }

    /// True from the start of an Uninstall until it's cancelled (or the app quits).
    private var uninstalling = false

    /// Re-check the admin setup now. The probes spawn `sudo -n`, so this blocks briefly; use the
    /// background variant anywhere the UI is on screen.
    func refreshAuthorization() {
        applyAuthorization(Self.probeAuthorization(powerModes: supportsPowerModes))
    }

    /// Same check without blocking the main thread (used when the panel opens or polls).
    func refreshAuthorizationInBackground() {
        let powerModes = supportsPowerModes
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Self.probeAuthorization(powerModes: powerModes)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.applyAuthorization(result) }
            }
        }
    }

    private struct AuthorizationState: Equatable { var installed, lid, power: Bool }

    private nonisolated static func probeAuthorization(powerModes: Bool) -> AuthorizationState {
        if debugPretendAuthorized { return AuthorizationState(installed: true, lid: true, power: powerModes) }
        if debugPretendUnauthorized {
            return AuthorizationState(installed: PrivilegedPower.isSleepwalkRuleInstalled, lid: false, power: false)
        }
        return AuthorizationState(installed: PrivilegedPower.isSleepwalkRuleInstalled,
                                  lid: PrivilegedPower.canSetSleepDisabled,
                                  power: powerModes && PrivilegedPower.canSetPowerMode)
    }

    /// Publish only what changed, so an unchanged re-check never re-renders the panel.
    private func applyAuthorization(_ s: AuthorizationState) {
        if setupInstalled != s.installed { setupInstalled = s.installed }
        if lidClosedAuthorized != s.lid { lidClosedAuthorized = s.lid }
        if powerModeAuthorized != s.power { powerModeAuthorized = s.power }
        reevaluate()
    }

    // MARK: Derived

    var isActive: Bool { session != nil }

    var remaining: TimeInterval? {
        guard case .until(let end) = session else { return nil }
        return max(0, end.timeIntervalSince(now))
    }

    var endDate: Date? {
        guard case .until(let end) = session else { return nil }
        return end
    }

    /// How close (in percentage points) the battery must be to the cutoff before we warn.
    static let batteryWarningMargin = 5

    /// Active, unplugged, and within `batteryWarningMargin` points of the cutoff.
    var nearBatteryCutoff: Bool {
        guard isActive, batteryCutoffPercent > 0, !power.isOnACPower,
              let pct = power.batteryPercent else { return false }
        return pct < batteryCutoffPercent + Self.batteryWarningMargin
    }

    /// Lid-closed mode is on and actually usable.
    var lidClosedEffective: Bool { lidClosedMode && lidClosedAuthorized }
    var highPowerModeEffective: Bool { highPowerMode && supportsPowerModes && powerModeAuthorized }
    /// Cached, because reading `SMAppService.status` is an IPC call and SwiftUI re-reads the
    /// binding on every render. Refreshed whenever Settings opens.
    @Published private(set) var launchAtLoginEnabled = SMAppService.mainApp.status == .enabled

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            NSLog("Sleepwalk: launch-at-login change failed: \(error)")
        }
        launchAtLoginEnabled = SMAppService.mainApp.status == .enabled
    }

    // MARK: Core logic

    /// Persist a setting (never in debug runs) and apply it.
    private func save(_ value: Any, _ key: String) {
        if persistSession { defaults.set(value, forKey: key) }
        reevaluate()
    }

    private func reevaluate() {
        now = Date()

        if let session {
            if case .until(let end) = session, end <= now {
                stop(reason: "Finished at \(Self.timeFormatter.string(from: end))")
                return
            }
            if !power.isOnACPower, batteryCutoffPercent > 0,
               let pct = power.batteryPercent, pct < batteryCutoffPercent {
                stop(reason: "Stopped at \(pct)% battery")
                return
            }
        }

        let active = session != nil
        let lidClosed = LidMonitor.isLidClosed
        // Never hold a display assertion with the lid shut: "keep display on" is for an open lid.
        let holdDisplay = BuildOptions.keepDisplayOnAvailable && keepDisplayOn && !lidClosed
        setAssertion(active ? (holdDisplay ? .display : .system) : nil)
        // Lid just closed while we're keeping the Mac awake: macOS leaves the built-in display on
        // when sleep is disabled, so turn it off ourselves (but not if an external display is in use).
        // Also re-sleep it if something wakes it while still shut (checked at most every 10 s).
        if persistSession && active && lidClosed && !LidMonitor.hasExternalDisplay {
            let justClosed = !lidWasClosed
            if justClosed || (now.timeIntervalSince(lastLidDisplaySleep) >= 10 && LidMonitor.isBuiltInDisplayAwake) {
                LidMonitor.sleepDisplayNow()
                lastLidDisplaySleep = now
            }
        }
        lidWasClosed = lidClosed
        applySleepDisabled(active && lidClosedEffective && !uninstalling)
        applyHighPower(active && highPowerModeEffective && !uninstalling)
    }

    private func setAssertion(_ kind: PowerAssertion.Kind?) {
        guard let kind else { assertion = nil; return }
        if assertion?.kind == kind { return }
        assertion = PowerAssertion(kind: kind, reason: "Sleepwalk is keeping this Mac awake")
    }

    private func applySleepDisabled(_ want: Bool) {
        guard persistSession else { return }   // debug renders never touch system settings
        guard want != appliedSleepDisabled else { return }
        if want {
            // After a failure, don't respawn sudo every tick; retry at most every 30 s.
            guard Date().timeIntervalSince(lastFailedSleepDisable) > 30 else { return }
            // Another app (e.g. Amphetamine) already disabled lid-close sleep: rely on it, and
            // don't claim it, so ending our session never undoes that app's setting.
            if PrivilegedPower.isSleepDisabled && !defaults.bool(forKey: Keys.didDisableSleep) {
                appliedSleepDisabled = true
                return
            }
            // Record the intent *before* changing it, so a crash right after can't leave it
            // disabled without the recovery flag.
            defaults.set(true, forKey: Keys.didDisableSleep)
            syncWatchdog()
            if PrivilegedPower.setSleepDisabled(true) {
                appliedSleepDisabled = true
            } else {
                defaults.set(false, forKey: Keys.didDisableSleep)
                syncWatchdog()
                lastFailedSleepDisable = Date()
            }
            return
        }
        // Turning it back off: only if we're the ones who disabled it.
        guard defaults.bool(forKey: Keys.didDisableSleep) else {
            appliedSleepDisabled = false
            return
        }
        var ok = PrivilegedPower.setSleepDisabled(false)
        // If the sudo rule vanished mid-session (e.g. removed outside the app), the passwordless
        // reset fails. Never leave lid-close sleep disabled: ask for an admin password instead,
        // but only once per failure (not on every re-evaluation if the user cancels); quitting
        // tries once more.
        if !ok && !want && !declinedPasswordRestore {
            ok = PrivilegedPower.reenableSleepWithPassword()
            declinedPasswordRestore = !ok
        }
        guard ok else { return }
        appliedSleepDisabled = false
        defaults.set(false, forKey: Keys.didDisableSleep)
        syncWatchdog()
        // Sleep is allowed again, but macOS only re-checks the lid on the next lid event. If the
        // session ended with the lid already shut, sleep now rather than stay awake in a bag.
        if LidMonitor.isLidClosed && !LidMonitor.hasExternalDisplay {
            LidMonitor.sleepSystemNow()
        }
    }

    private func applyHighPower(_ want: Bool) {
        guard persistSession else { return }
        guard want != appliedHighPower else { return }
        if want {
            guard let modes = PrivilegedPower.powerModes() else { return }
            // Don't overwrite modes still waiting to be restored with the High Power value.
            if let b = modes.battery, defaults.object(forKey: Keys.savedBatteryMode) == nil { defaults.set(b, forKey: Keys.savedBatteryMode) }
            if let c = modes.charger, defaults.object(forKey: Keys.savedChargerMode) == nil { defaults.set(c, forKey: Keys.savedChargerMode) }
            syncWatchdog()   // before switching, so the watchdog can always undo it
            let battery = PrivilegedPower.setPowerMode(PrivilegedPower.PowerMode.high, for: .battery)
            let charger = PrivilegedPower.setPowerMode(PrivilegedPower.PowerMode.high, for: .charger)
            // Mark it applied if either took, so it's restored later; otherwise retry next time.
            appliedHighPower = battery || charger
        } else {
            restorePowerModes(allowPassword: true)
            appliedHighPower = false
        }
    }

    /// Mirror the recovery records into the watchdog's marker (written before any change is made,
    /// cleared once everything is restored).
    private func syncWatchdog() {
        guard persistSession else { return }
        Watchdog.update(sleepDisabled: defaults.bool(forKey: Keys.didDisableSleep),
                        battery: defaults.object(forKey: Keys.savedBatteryMode) as? Int,
                        charger: defaults.object(forKey: Keys.savedChargerMode) as? Int)
    }

    /// Put back the power modes saved before High Power was applied. A saved mode is forgotten
    /// only once it's actually restored, so a failure can be retried later (e.g. next launch).
    private func restorePowerModes(allowPassword: Bool = false) {
        defer { syncWatchdog() }
        var unrestored: [(PrivilegedPower.Source, Int)] = []
        for (key, source) in [(Keys.savedBatteryMode, PrivilegedPower.Source.battery), (Keys.savedChargerMode, .charger)] {
            guard let mode = defaults.object(forKey: key) as? Int else { continue }
            if PrivilegedPower.setPowerMode(mode, for: source) {
                defaults.removeObject(forKey: key)
            } else {
                unrestored.append((source, mode))
            }
        }
        // As with lid-close sleep: if the sudo rule is gone, ask for a password once rather than
        // leave the Mac stuck in High Power mode.
        guard allowPassword, !unrestored.isEmpty, !declinedPasswordRestore else { return }
        if PrivilegedPower.restorePowerModesWithPassword(unrestored) {
            defaults.removeObject(forKey: Keys.savedBatteryMode)
            defaults.removeObject(forKey: Keys.savedChargerMode)
        } else {
            declinedPasswordRestore = true
        }
    }

    private func saveSession(_ session: Session?) {
        guard persistSession else { return }
        switch session {
        case .none:
            defaults.removeObject(forKey: Keys.savedSessionKind)
            defaults.removeObject(forKey: Keys.savedSessionEnd)
            defaults.removeObject(forKey: Keys.savedSessionStart)
            return
        case .indefinite:
            defaults.set(SessionKind.indefinite.rawValue, forKey: Keys.savedSessionKind)
            defaults.removeObject(forKey: Keys.savedSessionEnd)
        case .until(let end):
            defaults.set(SessionKind.until.rawValue, forKey: Keys.savedSessionKind)
            defaults.set(end, forKey: Keys.savedSessionEnd)
        }
        if let sessionStart { defaults.set(sessionStart, forKey: Keys.savedSessionStart) }
    }

    /// The saved session, if it's still valid (a timed one whose end has passed is dropped).
    private func loadSavedSession() -> Session? {
        switch defaults.string(forKey: Keys.savedSessionKind).flatMap(SessionKind.init) {
        case .indefinite:
            return .indefinite
        case .until:
            if let end = defaults.object(forKey: Keys.savedSessionEnd) as? Date, end > Date() {
                return .until(end)
            }
            saveSession(nil)
            return nil
        default:
            return nil
        }
    }

    /// If a previous run crashed while holding system-wide changes, undo them.
    private func recoverFromPreviousRun() {
        if defaults.bool(forKey: Keys.didDisableSleep) {
            if PrivilegedPower.setSleepDisabled(false) || PrivilegedPower.reenableSleepWithPassword() {
                defaults.set(false, forKey: Keys.didDisableSleep)
            }
        }
        restorePowerModes(allowPassword: true)   // also re-points the watchdog marker at this process
    }

    private func startTicker() {
        if sessionActivity == nil {
            sessionActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep], reason: "Sleepwalk session timer")
        }
        guard ticker == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.reevaluate() }
        }
        t.tolerance = 0.2   // lets macOS coalesce wakeups; invisible at one-second resolution
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
        if let activity = sessionActivity { ProcessInfo.processInfo.endActivity(activity); sessionActivity = nil }
    }
}
