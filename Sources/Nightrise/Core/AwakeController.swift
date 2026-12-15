import AppKit
import Combine
import ServiceManagement
import NightriseCore

/// The core state machine: decides what Nightrise should be holding right now.
///
/// While a session is active Nightrise always prevents idle *system* sleep, so running work isn't
/// paused. Optional extras: stay awake with the lid closed (`pmset disablesleep`), keep the display
/// on, and switch to High Power mode (separately for the charger and for battery).
///
/// The system settings are handled as *claims* (see `ClaimEngine`): Nightrise records what a
/// setting was before changing it and leaves pre-existing targets alone. A confirmed outside
/// power choice wins. An attempted sleep disable always requires restoration. Every step is
/// written to the journal first, so anything left behind by a crash is undone on the next launch.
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
    /// When the current session began (kept across extensions and relaunches), for progress.
    @Published private(set) var sessionStart: Date? = nil
    /// The running session's id, written with everything the journal records during it. A
    /// session resumed after a relaunch keeps its id.
    private var sessionID: UUID?
    @Published private(set) var now: Date = Date()
    @Published private(set) var lastEndReason: String? = nil

    // MARK: UI state

    @Published var page: Page = .main {
        didSet {
            // Resize the panel now, before the new page renders into the old window size.
            onPageChange?()
            if page == .settings {
                // Setup may have changed outside the app.
                refreshAuthorizationInBackground()
            }
        }
    }
    /// Set by the status item to resize the panel synchronously when the page changes.
    var onPageChange: (() -> Void)?
    /// Set by the status item: opens the detail window (a click on the popup's plot).
    var openDetail: (() -> Void)?
    @Published var showCustom = false
    @Published var customMinutes: Int { didSet { if persistSession { defaults.set(customMinutes, forKey: Keys.customMinutes) } } }
    /// Absolute end time chosen in Custom › Until, from one minute to 24 h ahead. The stepper
    /// moves it in quarter hours; a typed time is kept exactly.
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
    /// Two independent switches: High Power while on the charger, and while on battery.
    @Published var highPowerOnCharger: Bool { didSet { save(highPowerOnCharger, Keys.highPowerOnCharger) } }
    @Published var highPowerOnBattery: Bool { didSet { save(highPowerOnBattery, Keys.highPowerOnBattery) } }
    /// Ends the session when on battery below this percent. 0 disables the limit.
    @Published var batteryCutoffPercent: Int { didSet { save(batteryCutoffPercent, Keys.batteryCutoff) } }
    @Published var showCountdownInMenuBar: Bool { didSet { save(showCountdownInMenuBar, Keys.showCountdown) } }
    /// Show the activity plot in the popup. Activity is recorded either way.
    @Published var showActivityPlot: Bool { didSet { save(showActivityPlot, Keys.showActivityPlot); syncPlotVisibility() } }
    /// Set by the status item while the popup is on screen.
    var panelIsOpen = false { didSet { syncPlotVisibility() } }

    /// The plot is live (sampling every second, redrawing) only while it can actually be seen.
    private func syncPlotVisibility() {
        let visible = panelIsOpen && showActivityPlot && !plot.collapsed
        guard visible != activity.popupOpen else { return }
        activity.popupOpen = visible
        plot.setVisible(visible)
    }

    // MARK: Capabilities

    @Published private(set) var lidClosedAuthorized = false
    @Published private(set) var powerModeAuthorized = false
    /// Nightrise's own sudoers rule is present (so Settings can offer to remove it).
    @Published private(set) var setupInstalled = false
    let supportsPowerModes = SystemPower.powerModes() != nil
    let power = PowerMonitor()

    // MARK: Private

    private let defaults = UserDefaults.standard
    private var assertion: PowerAssertion?
    private var assertionFailed = false
    /// The user canceled the password prompt for restoring a setting; don't re-prompt.
    private var declinedPasswordRestore = false

    // Journal and claims (nil in debug runs, and if the journal can't be opened).
    private var journal: Journal?
    private var engine: ClaimEngine?
    private var restoreCheck: DispatchWorkItem?
    private var prefsWatcher: PrefsWatcher?
    private var lidWatcher: LidWatcher?
    private var memoryPressure: DispatchSourceMemoryPressure?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    /// Activity sampling and the recent history the popup's plot draws from.
    let activity = ActivityStore()
    /// The popup plot's view state (zoom, scroll, hover).
    private(set) lazy var plot = PlotModel(store: activity)
    /// Lid state, kept current by `LidWatcher` (re-read on every event, at wake and at session start).
    private var lidClosed = LidWatcher.isLidClosed
    private var lastOnAC: Bool?

    @Published private(set) var settings: [Slot: SettingStatus] = [:]
    private var settingMonitor = SettingMonitor()
    /// Set when the journal can't be opened or written. Nightrise then makes no system changes,
    /// because it couldn't promise to undo them.
    @Published private(set) var journalError: String? = nil
    /// Keeps App Nap from delaying the ticker (and so the end of a timed session) while active.
    private var sessionActivity: NSObjectProtocol?
    private var lidWasClosed = LidWatcher.isLidClosed
    private var lastLidDisplaySleep = Date.distantPast
    private var ticker: Timer?
    private var cancellables = Set<AnyCancellable>()

    private enum Keys {
        static let keepDisplayOn = "keepDisplayOn"
        static let lidClosedMode = "lidClosedMode"
        static let highPowerOnCharger = "highPowerOnCharger"
        static let highPowerOnBattery = "highPowerOnBattery"
        static let batteryCutoff = "batteryCutoff"
        static let showCountdown = "showCountdownInMenuBar"
        static let showActivityPlot = "showActivityPlot"
        static let utilizationCollapsed = "utilizationCollapsed"
        /// Set once Nightrise has turned "Open at login" on for the first time.
        static let loginItemSetUp = "loginItemSetUp"
        static let customMinutes = "customMinutes"
        // The end time of the last timed session, reused by the header switch while it is still
        // ahead. Absent (first install, or ∞ was picked last) or in the past = ∞.
        static let lastEnd = "lastEnd"                    // Date
        // The session that was running when the app last quit, so it can resume.
        static let savedSessionKind = "session.kind"      // a SessionKind raw value
        static let savedSessionEnd = "session.end"        // Date, for a timed session
        static let savedSessionStart = "session.start"    // Date
        static let savedSessionID = "session.id"          // UUID string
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
        highPowerOnCharger = defaults.bool(forKey: Keys.highPowerOnCharger)
        highPowerOnBattery = defaults.bool(forKey: Keys.highPowerOnBattery)
        batteryCutoffPercent = defaults.object(forKey: Keys.batteryCutoff) as? Int ?? 10
        showCountdownInMenuBar = defaults.object(forKey: Keys.showCountdown) as? Bool ?? true
        showActivityPlot = defaults.object(forKey: Keys.showActivityPlot) as? Bool ?? true
        customMinutes = defaults.object(forKey: Keys.customMinutes) as? Int ?? 90

        if persistSession {
            openJournal()
            ensureLoginItem()
        }
        plot.collapsed = persistSession && defaults.bool(forKey: Keys.utilizationCollapsed)
        plot.onOpenDetail = { [weak self] in self?.openDetail?() }
        plot.onCollapsedChanged = { [weak self] collapsed in
            self?.save(collapsed, Keys.utilizationCollapsed)
            self?.syncPlotVisibility()
            // The popup is resized when this object changes, and folding System Utilization changes only
            // the plot's model: without this it kept its old size until the next tick.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onPageChange?() } }
        }
        // Know what's authorized before deciding anything, but decide once, below: releasing the
        // claims of a session that is about to resume would restore and re-apply every setting.
        applyAuthorization(Self.probeAuthorization(powerModes: supportsPowerModes), reevaluate: false)

        lastOnAC = power.isOnACPower
        if persistSession, power.isOnACPower { logAdapter() }
        power.objectWillChange
            .sink { [weak self] _ in DispatchQueue.main.async { self?.powerSourceUpdated() } }
            .store(in: &cancellables)
        activity.$batteryOutlook.dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.objectWillChange.send() } }
            .store(in: &cancellables)
        if persistSession { startWatching() } else { activity.loadDemo() }

        // Always resume whatever was running when Nightrise last quit, crashed or lost power: the
        // session and the journal's claims on system settings belong together, so a relaunch
        // carries on with both. Nightrise never starts a session on its own otherwise; a stop,
        // timer end, or battery cutoff all saved "off".
        if persistSession, let saved = loadSavedSession() {
            sessionStart = defaults.object(forKey: Keys.savedSessionStart) as? Date
            sessionID = defaults.string(forKey: Keys.savedSessionID).flatMap(UUID.init)
            start(saved, keepingStart: true, trigger: "launch-resume")
        } else {
            if persistSession { saveSession(nil) }   // don't let a stale session resurface later
            reevaluate("launch")                     // also undoes anything a crashed run left behind
        }
    }

    // MARK: Actions

    func start(_ session: Session, keepingStart: Bool = false, trigger: String = "session-start") {
        // Re-check setup without blocking the click; the result re-applies via reevaluate().
        if persistSession { refreshAuthorizationInBackground() }
        lastEndReason = nil
        if !keepingStart || sessionStart == nil { sessionStart = Date() }
        if !keepingStart || sessionID == nil { sessionID = UUID() }
        self.session = session
        saveSession(session)
        rememberEnd(session)
        showCustom = false
        startTicker()
        refreshLid()
        var end: Date?
        if case .until(let date) = session { end = date }
        journal?.log(.init(trigger, trigger: trigger == "launch-resume" ? "launch" : "user", sessionStart: sessionStart, sessionEnd: end))
        reevaluate(trigger)
    }

    /// User picked a duration (preset or custom).
    func start(minutes: Int) {
        start(.until(Self.endDate(afterMinutes: minutes)))
    }

    /// User picked ∞.
    func startIndefinite() {
        start(.indefinite)
    }

    /// User picked an end time.
    func startUntilPickedTime() {
        clampUntilTarget()
        start(.until(untilTarget))
    }

    /// The header switch: carry on to the end time of the last timed session if it is still
    /// ahead, so switching off and on again changes nothing. With no such time (first install,
    /// ∞ picked last, or the time has passed) it starts an indefinite session.
    func startLastMode() {
        if let end = defaults.object(forKey: Keys.lastEnd) as? Date, end > Date().addingTimeInterval(1) {
            start(.until(end))
        } else {
            start(.indefinite)
        }
    }

    /// How a running session is saved for resuming.
    private enum SessionKind: String { case indefinite, until }

    static func endDate(afterMinutes minutes: Int, from start: Date = Date()) -> Date {
        start.addingTimeInterval(TimeInterval(minutes * 60))
    }

    /// The range the Custom duration steppers cover, in minutes (5 min to 24 h). A typed value
    /// can go as low as 1 minute.
    static let customMinutesRange = 5...(24 * 60)

    /// Remembers a timed session's end (every start, extension and resume passes through
    /// here); an indefinite session forgets it.
    private func rememberEnd(_ session: Session) {
        guard persistSession else { return }
        if case .until(let end) = session { defaults.set(end, forKey: Keys.lastEnd) } else { defaults.removeObject(forKey: Keys.lastEnd) }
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
        start(.until(Self.endDate(afterMinutes: minutes, from: max(end, Date()))), keepingStart: true, trigger: "session-extend")
    }

    /// Fraction of a timed session already elapsed (0...1), for the progress bar.
    var elapsedFraction: Double? {
        guard let end = endDate, let begin = sessionStart else { return nil }
        let total = end.timeIntervalSince(begin)
        guard total > 0 else { return nil }
        return min(max(now.timeIntervalSince(begin) / total, 0), 1)
    }

    func stop(reason: String? = nil) {
        // Logged before the session id is cleared, so the event belongs to the session it ends.
        if session != nil { journal?.log(.init("session-stop", trigger: reason == nil ? "user" : "automatic", detail: reason)) }
        session = nil
        saveSession(nil)
        lastEndReason = reason
        stopTicker()
        reevaluate("session-stop")   // releases claims; their events still carry the session id
        sessionStart = nil
        sessionID = nil
    }

    /// Release everything; called when the app quits. The saved session is kept so it resumes
    /// on next launch (only an explicit stop, or the session ending, clears it).
    func shutdown() {
        declinedPasswordRestore = false   // one last chance to restore settings on quit
        engine?.clearRetryDelays()
        session = nil
        reevaluate("quit")
        activity.stop()
        journal?.log(.init("quit"))
        journal?.endRun()
        // After deleting all data, leave no preferences behind (last, so nothing above rewrites them).
        if eraseSettingsOnQuit, let id = Bundle.main.bundleIdentifier {
            defaults.removePersistentDomain(forName: id)
            defaults.removePersistentDomain(forName: UtilizationApp.bundleID)
        }
    }

    /// Set once "Delete all data" has removed the journal; `shutdown()` then erases the preferences.
    private var eraseSettingsOnQuit = false

    /// Set by the status item: shows the quit dialog, with its choices of what else to remove.
    var requestShutdown: (() -> Void)?

    /// Set by the status item: System Settings was just opened for the user to switch the login
    /// item on, so the panel (which has the instructions) should stay or come back on screen.
    var didOpenSystemSettings: (() -> Void)?

    /// Hooks so the panel can stay open around the macOS password prompt.
    var willAuthorize: (() -> Void)?
    var didAuthorize: (() -> Void)?

    func authorizeSystemSettings() {
        willAuthorize?()
        setupError = PrivilegedPower.authorize()
        refreshAuthorization()
        didAuthorize?()
    }

    /// Carries out what was chosen in the quit dialog, short of quitting. Returns true when it
    /// is all done and the app should quit. Returns false if the admin prompt was canceled or a
    /// setting couldn't be restored; then nothing was removed and Nightrise (and any session)
    /// keeps running.
    func prepareToQuit(_ options: QuitOptions) -> Bool {
        if options.deleteApp || options.deleteData {
            // The journal holds what is needed to restore each setting, and the admin permission
            // is what restores two of them, so every setting goes back before either is removed.
            // Nothing may re-apply one while the admin prompt is up.
            uninstalling = true
            engine?.clearRetryDelays()
            reevaluate("uninstall")   // releases every claim
            guard !(engine?.holdsAnything ?? false) else {
                setupError = "Couldn't restore your settings. Try again."
                return cancelUninstall()
            }
        }
        if options.deleteApp {
            willAuthorize?()
            setupError = PrivilegedPower.isNightriseRuleInstalled ? PrivilegedPower.deauthorize() : nil
            didAuthorize?()
            guard setupError == nil else { return cancelUninstall() }
            journal?.log(.init("uninstall"))
        }
        if options.deleteData {
            stopWatching()
            journal?.endRun()
            journal?.close()
            journal = nil
            engine = nil
            try? FileManager.default.removeItem(at: Self.supportDir)
            eraseSettingsOnQuit = true
        }
        // Otherwise macOS would relaunch Nightrise at the next login.
        if options.removeLoginItem || options.deleteApp { try? SMAppService.mainApp.unregister() }
        // A running app can be moved to the Trash; it goes on running until it quits.
        if options.deleteApp {
            // A later install sets up "Open at login" afresh.
            defaults.removeObject(forKey: Keys.loginItemSetUp)
            if Bundle.main.bundleURL.pathExtension == "app" {
                try? FileManager.default.trashItem(at: Bundle.main.bundleURL, resultingItemURL: nil)
            }
        }
        refreshAuthorization()
        return true
    }

    /// The session picks its settings back up.
    private func cancelUninstall() -> Bool {
        uninstalling = false
        refreshAuthorization()
        return false
    }

    /// True from the moment the app or its data is being deleted until that is canceled (or
    /// the app quits).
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
            return AuthorizationState(installed: PrivilegedPower.isNightriseRuleInstalled, lid: false, power: false)
        }
        let grants = PrivilegedPower.permissions()
        return AuthorizationState(installed: PrivilegedPower.isNightriseRuleInstalled,
                                  lid: grants.sleep, power: powerModes && grants.power)
    }

    /// Publish only what changed, so an unchanged re-check never re-renders the panel.
    private func applyAuthorization(_ s: AuthorizationState, reevaluate shouldReevaluate: Bool = true) {
        let changed = setupInstalled != s.installed || lidClosedAuthorized != s.lid || powerModeAuthorized != s.power
        if setupInstalled != s.installed { setupInstalled = s.installed }
        if lidClosedAuthorized != s.lid { lidClosedAuthorized = s.lid }
        if powerModeAuthorized != s.power { powerModeAuthorized = s.power }
        if changed {
            journal?.log(.init("authorization", detail: "rule=\(s.installed) lid=\(s.lid) power=\(s.power)"))
            engine?.clearRetryDelays()   // a newly approved rule should take effect now, not in 30 s
        }
        if shouldReevaluate {
            if panelIsOpen { engine?.refresh(trigger: "panel") }
            reevaluate(changed ? "authorization" : "tick")
        }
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

    /// How long the battery is expected to keep a session going, in seconds: down to the cutoff,
    /// or to where the Mac hibernates, at the rate `BatteryForecast` expects.
    var batteryLasts: TimeInterval? {
        guard isActive, !power.isOnACPower, let pct = power.batteryPercent, let outlook = activity.batteryOutlook else { return nil }
        let floor = max(Double(batteryCutoffPercent), BatteryForecast.floor)
        return max(0, (outlook.level ?? Double(pct)) - floor) / outlook.drain * 3600
    }

    /// How long the battery is expected to last, when that is less than the timer has left.
    var batteryEndsFirst: TimeInterval? {
        guard let remaining, let lasts = batteryLasts, lasts < remaining else { return nil }
        return lasts
    }

    /// Nightrise only changes a system setting when it can record the change first. Debug
    /// renders have no journal and never touch the system, so they show settings as usable.
    private var canClaim: Bool { engine != nil || !persistSession }
    /// Lid-closed mode is on and actually usable.
    var lidClosedEffective: Bool { lidClosedMode && lidClosedAuthorized && canClaim }
    /// Either High Power switch is on (for a source this Mac has).
    var highPowerWanted: Bool { supportsPowerModes && (highPowerOnCharger || (highPowerOnBattery && power.hasBattery)) }
    var highPowerChargerEffective: Bool { highPowerOnCharger && supportsPowerModes && powerModeAuthorized && canClaim }
    var highPowerBatteryEffective: Bool { highPowerOnBattery && power.hasBattery && supportsPowerModes && powerModeAuthorized && canClaim }

    var settingWarning: Bool { journalError != nil || settings.values.contains(where: \.warning) }

    func acknowledgeChange(_ slot: Slot) {
        settingMonitor.acknowledge(slot)
        updateSettings()
    }

    private func updateSettings(relinquished: Set<Slot> = []) {
        guard let engine else { return }
        let next = settingMonitor.update(engine: engine, wanted: wantedSlots, relinquished: relinquished)
        if settings != next { settings = next }
    }

    /// Simulate ownership without touching the journal or power settings.
    func previewSettings(conflict: Bool) {
        guard !persistSession else { return }
        settings = Dictionary(uniqueKeysWithValues: Slot.allCases.map { slot in
            let wanted = wantedSlots.contains(slot)
            let claim: ClaimEngine.State? = conflict && slot == .chargerPowerMode ? .relinquished : wanted ? .held : nil
            let value = conflict ? (slot == .chargerPowerMode ? 1 : 0) : wanted ? slot.target : 0
            return (slot, SettingStatus(slot: slot, claim: claim, wanted: wanted, value: value, changed: claim == .relinquished,
                                        discrepancy: conflict && slot == .sleepDisabled))
        })
    }

    // MARK: Login item

    /// Nightrise is not set to open at login. The whole panel is replaced by a warning until it
    /// is turned back on (see `LoginItemPage`).
    @Published private(set) var loginItemOff = false
    /// Turning it back on from the app didn't take: macOS wants it switched on in System
    /// Settings › General › Login Items.
    @Published private(set) var loginItemNeedsSystemSettings = false

    /// A misconfiguration that blocks Nightrise until the user deals with it. The panel shows only
    /// the explanation, the menu bar icon turns into a warning, and Nightrise holds no system
    /// settings in the meantime.
    var needsAttention: Bool { loginItemOff }

    /// Debug/preview: show the "Open at login is off" warning.
    nonisolated(unsafe) static var debugPretendLoginItemOff = false

    /// True when this is a real app bundle (not a bare binary from `swift run`).
    private static var isAppBundle: Bool { Bundle.main.bundleURL.pathExtension == "app" }

    /// Nightrise always opens at login; there is no switch for it. Lid-closed mode and High Power
    /// are system settings that stay on while Nightrise isn't running, so after a power loss or a
    /// restart the next launch is what puts them back, and that launch has to happen by itself.
    ///
    /// The first time Nightrise runs it turns the login item on without asking. After that, if
    /// it is ever found off (the user switched it off in System Settings), Nightrise doesn't
    /// quietly turn it back on: it shows the warning and waits for the user to agree.
    ///
    /// macOS quits an app when its login item is switched off in System Settings (a normal quit,
    /// so settings are restored on the way out). The warning is therefore usually first seen at
    /// the next launch, where the panel opens by itself.
    private func ensureLoginItem() {
        guard Self.isAppBundle else { return }
        if SMAppService.mainApp.status != .enabled, !defaults.bool(forKey: Keys.loginItemSetUp) {
            do {
                try SMAppService.mainApp.register()
                journal?.log(.init("login-item", trigger: "first-run", detail: "registered"))
            } catch {
                journal?.log(.init("error", detail: "login item registration failed: \(error)"))
            }
        }
        defaults.set(true, forKey: Keys.loginItemSetUp)
        refreshLoginItem()
    }

    /// Re-checks whether Nightrise opens at login (at launch, at wake, and while the panel is open).
    func refreshLoginItem() {
        let off: Bool
        if persistSession && Self.isAppBundle {
            off = SMAppService.mainApp.status != .enabled
        } else {
            off = Self.debugPretendLoginItemOff
        }
        guard off != loginItemOff else { return }
        loginItemOff = off
        if !off { loginItemNeedsSystemSettings = false }
        journal?.log(.init("login-item", detail: off ? "found off" : "on"))
        onPageChange?()   // the panel swaps between the warning and its normal pages
        reevaluate("login-item")   // lets go of system settings while off, takes them back once on
    }

    /// Debug/preview: the warning page after macOS refused to turn it back on.
    func turnOnLoginItemPreview() { loginItemNeedsSystemSettings = true }

    /// The user agreed, on the warning page, to turn "Open at login" back on.
    func turnOnLoginItem() {
        do {
            try SMAppService.mainApp.register()
        } catch {
            journal?.log(.init("error", detail: "login item registration failed: \(error)"))
        }
        refreshLoginItem()
        if loginItemOff {
            // macOS won't let an app re-enable an item the user switched off there: send them to it.
            loginItemNeedsSystemSettings = true
            onPageChange?()
            SMAppService.openSystemSettingsLoginItems()
            didOpenSystemSettings?()
        } else {
            journal?.log(.init("login-item", trigger: "user", detail: "turned back on"))
        }
    }

    // MARK: Core logic

    /// Persist a setting (never in debug runs) and apply it.
    private func save(_ value: Any, _ key: String) {
        if persistSession { defaults.set(value, forKey: key) }
        journal?.log(.init("setting", trigger: "user", detail: "\(key)=\(value)"))
        reevaluate("setting")
    }

    private func reevaluate(_ trigger: String = "tick") {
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
        // Without the lid event, fall back to reading the lid on every pass.
        if lidWatcher?.isSubscribed != true { lidClosed = LidWatcher.isLidClosed }
        // Never hold a display assertion with the lid shut: "keep display on" is for an open lid.
        let holdDisplay = BuildOptions.keepDisplayOnAvailable && keepDisplayOn && !lidClosed
        setAssertion(active ? (holdDisplay ? .display : .system) : nil)
        // Lid just closed while we're keeping the Mac awake: macOS leaves the built-in display on
        // when sleep is disabled, so turn it off ourselves (but not if an external display is in use).
        // Also re-sleep it if something wakes it while still shut (checked at most every 10 s).
        if persistSession && active && lidClosed && !DisplaySleep.hasExternalDisplay {
            let justClosed = !lidWasClosed
            if justClosed || (now.timeIntervalSince(lastLidDisplaySleep) >= 10 && DisplaySleep.isBuiltInDisplayAwake) {
                DisplaySleep.sleepDisplayNow()
                lastLidDisplaySleep = now
            }
        }
        lidWasClosed = lidClosed
        reconcileClaims(trigger: trigger)
    }

    private func setAssertion(_ kind: PowerAssertion.Kind?) {
        guard let kind else { assertion = nil; return }
        if assertion?.kind == kind { return }
        assertion = PowerAssertion(kind: kind, reason: "Nightrise is keeping this Mac awake")
        // Without the assertion the Mac can sleep. It is tried again every second; the journal
        // records the first failure of a run of them.
        if assertion == nil, !assertionFailed { journal?.log(.init("assertion-failed")) }
        assertionFailed = assertion == nil
    }

    // MARK: Claims on system settings

    static var supportDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Nightrise")
    }

    /// The settings the current session calls for. Empty when no session is active.
    private var wantedSlots: Set<Slot> {
        // While "Open at login" is off nothing would restore these after a power loss, so
        // Nightrise doesn't hold them at all.
        guard session != nil, !uninstalling, !needsAttention else { return [] }
        var wanted = Set<Slot>()
        if lidClosedEffective { wanted.insert(.sleepDisabled) }
        if highPowerChargerEffective { wanted.insert(.chargerPowerMode) }
        if highPowerBatteryEffective { wanted.insert(.batteryPowerMode) }
        return wanted
    }

    /// Claims, leaves alone or restores each system setting to match the session and settings.
    /// Runs on every re-evaluation; it only touches the system when something has to change.
    private func reconcileClaims(trigger: String) {
        guard let engine else { return }
        var outcome = engine.reconcile(wanted: wantedSlots, trigger: trigger)
        // If the sudo rule vanished (e.g. removed outside the app), the passwordless restore
        // fails. Never leave a setting changed: ask for an admin password instead, but only once
        // per failure (not on every pass if the user cancels); quitting tries once more.
        if !outcome.failedRelease.isEmpty && !declinedPasswordRestore {
            if PrivilegedPower.restoreWithPassword(outcome.failedRelease) {
                let restored = Set(outcome.failedRelease.map(\.slot))
                engine.restoredWithPassword(restored)
                engine.refresh(trigger: "password-restore")
                let verified = engine.reconcile(wanted: wantedSlots, trigger: "password-restore")
                outcome.released.formUnion(verified.released)
                outcome.changed.formUnion(verified.changed)
                outcome.relinquished.formUnion(verified.relinquished)
            } else {
                declinedPasswordRestore = true
            }
        }
        // The session ticker stops at release. A late registry update need not send
        // another notification, so keep checking until the restore is verified.
        if engine.claims.contains(where: { $0.value.owned && !wantedSlots.contains($0.key) }) {
            if restoreCheck == nil {
                let check = DispatchWorkItem { [weak self] in
                    self?.restoreCheck = nil
                    self?.reconcileClaims(trigger: "restore-check")
                }
                restoreCheck = check
                let delay = trigger == "restore-check" ? ClaimEngine.retryDelay : 1
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: check)
            }
        } else {
            restoreCheck?.cancel()
            restoreCheck = nil
        }
        // Sleep is allowed again, but macOS only re-checks the lid on the next lid event. If the
        // session ended with the lid already shut, sleep now rather than stay awake in a bag.
        if outcome.released.contains(.sleepDisabled), LidWatcher.isLidClosed, !DisplaySleep.hasExternalDisplay {
            DisplaySleep.sleepSystemNow()
        }
        updateSettings(relinquished: outcome.relinquished)
        if !outcome.changed.isEmpty { prefsWatcher?.kick() }
    }

    /// Opens the journal and sets up the claim engine, which picks up anything a crashed run
    /// left recorded.
    private func openJournal() {
        do {
            let journal = try Journal.open(at: Self.supportDir.appendingPathComponent("journal.db"))
            journal.context = { [weak self] in
                MainActor.assumeIsolated { self?.journalContext ?? Journal.Context() }
            }
            journal.onEvent = {
                DistributedNotificationCenter.default().postNotificationName(UtilizationApp.eventNotification, object: nil, userInfo: nil, deliverImmediately: true)
            }
            journal.onError = { [weak self] message in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.journalError = message } }
            }
            let info = Bundle.main.infoDictionary
            let unclean = journal.beginRun(.init(appVersion: info?["CFBundleShortVersionString"] as? String,
                                                 appBuild: info?["CFBundleVersion"] as? String))
            journal.log(.init("launch", detail: unclean.isEmpty ? nil : "previous run did not exit cleanly"))
            journal.prune(retention: activity.retention)
            let engine = try ClaimEngine(journal: journal, backend: SystemPower.shared)
            self.journal = journal
            self.engine = engine
        } catch {
            journalError = "\(error)"
            NSLog("Nightrise: %@", "\(error)")
        }
    }

    private var journalContext: Journal.Context {
        Journal.Context(session: sessionID.map { id in withUnsafeBytes(of: id.uuid) { Data($0) } },
                        onAC: power.isOnACPower, battery: power.batteryPercent, lidClosed: lidClosed,
                        // The mode in effect is the one for the power source in use.
                        powerMode: engine?.values[power.isOnACPower ? .chargerPowerMode : .batteryPowerMode])
    }

    // MARK: Watching for changes

    /// Subscribes to everything that can change under Nightrise. Nothing here polls: each is an
    /// event from macOS. (`PrefsWatcher` polls with a backoff only if its notification is missing.)
    private func startWatching() {
        let prefs = PrefsWatcher { [weak self] trigger in
            MainActor.assumeIsolated { self?.systemSettingsMayHaveChanged(trigger) }
        }
        prefs.pollingNeeded = { [weak self] in
            MainActor.assumeIsolated { !(self?.engine?.isEmpty ?? true) }
        }
        prefsWatcher = prefs
        if !prefs.isSubscribed { journal?.log(.init("error", detail: "power settings notification unavailable; polling instead")) }

        lidWatcher = LidWatcher { [weak self] in MainActor.assumeIsolated { self?.lidEvent() } }

        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.journal?.log(.init("sleep")); self?.activity.noteSleep() }
        }))
        observers.append((workspace, workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        }))
        let center = NotificationCenter.default
        observers.append((center, center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.journal?.log(.init("thermal-state", observed: ProcessInfo.processInfo.thermalState.rawValue))
            }
        }))
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        pressure.setEventHandler { [weak self] in
            let level = pressure.data
            MainActor.assumeIsolated {
                self?.journal?.log(.init("memory-pressure", detail: level.contains(.critical) ? "critical" : level.contains(.warning) ? "warning" : "normal"))
            }
        }
        pressure.resume()
        memoryPressure = pressure

        if let journal {
            activity.start(journal: journal) { [weak self] in
                MainActor.assumeIsolated { self?.journalContext ?? Journal.Context() }
            }
        }
    }

    private func stopWatching() {
        prefsWatcher = nil
        lidWatcher = nil
        memoryPressure?.cancel()
        memoryPressure = nil
        activity.stop()
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    /// A power setting changed somewhere (System Settings, `pmset`, another app, or Nightrise
    /// itself): read the settings once and let the claim rule decide.
    private func systemSettingsMayHaveChanged(_ trigger: String) {
        guard let engine else { return }
        if engine.refresh(trigger: trigger) { prefsWatcher?.kick() }
        reevaluate(trigger)
    }

    /// The lid event fires for more than lid movement (every plug and unplug, for one), so this
    /// re-reads the lid and only acts on a real change.
    private func lidEvent() {
        if refreshLid() { reevaluate("lid") }
    }

    /// Reads the lid again and records a change. Returns whether it changed.
    @discardableResult
    private func refreshLid() -> Bool {
        let closed = LidWatcher.isLidClosed
        guard closed != lidClosed else { return false }
        lidClosed = closed
        journal?.log(.init("lid", detail: closed ? "closed" : "open"))
        return true
    }

    private func didWake() {
        journal?.log(.init("wake"))
        activity.noteWake()
        refreshLid()
        refreshLoginItem()
        engine?.refresh(trigger: "wake")
        prefsWatcher?.kick()
        reevaluate("wake")
        activity.tick()
    }

    /// The power-source event also fires with nothing changed (battery level updates); only a
    /// real switch between charger and battery is journaled.
    private func powerSourceUpdated() {
        if power.isOnACPower != lastOnAC {
            lastOnAC = power.isOnACPower
            journal?.log(.init("power-source", detail: power.isOnACPower ? "charger" : "battery"))
            if power.isOnACPower { logAdapter() }
            activity.powerSourceChanged(onAC: power.isOnACPower)
            reevaluate("power-source")
        } else {
            reevaluate()
        }
    }

    /// Records the connected power adapter (name, rated watts, negotiated voltage and current).
    /// Its details can take a moment to appear after plugging in, so this looks again shortly.
    private func logAdapter(retry: Bool = true) {
        if let details = ActivitySampler.adapterDetails() {
            journal?.log(.init("power-adapter", detail: details))
        } else if retry {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                MainActor.assumeIsolated { if self?.power.isOnACPower == true { self?.logAdapter(retry: false) } }
            }
        }
    }

    private func saveSession(_ session: Session?) {
        guard persistSession else { return }
        switch session {
        case .none:
            defaults.removeObject(forKey: Keys.savedSessionKind)
            defaults.removeObject(forKey: Keys.savedSessionEnd)
            defaults.removeObject(forKey: Keys.savedSessionStart)
            defaults.removeObject(forKey: Keys.savedSessionID)
            return
        case .indefinite:
            defaults.set(SessionKind.indefinite.rawValue, forKey: Keys.savedSessionKind)
            defaults.removeObject(forKey: Keys.savedSessionEnd)
        case .until(let end):
            defaults.set(SessionKind.until.rawValue, forKey: Keys.savedSessionKind)
            defaults.set(end, forKey: Keys.savedSessionEnd)
        }
        if let sessionStart { defaults.set(sessionStart, forKey: Keys.savedSessionStart) }
        if let sessionID { defaults.set(sessionID.uuidString, forKey: Keys.savedSessionID) }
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

    private func startTicker() {
        if sessionActivity == nil {
            sessionActivity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep], reason: "Nightrise session timer")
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
        if let token = sessionActivity { ProcessInfo.processInfo.endActivity(token); sessionActivity = nil }
    }
}
