import AppKit
import Combine
import NightriseCore

/// Records what the Mac is doing and keeps the recent history in memory for the popup's plot.
///
/// Sampling runs whenever the app does, session or not:
///  - every 5 seconds: CPU time, memory and the network interfaces;
///  - once a minute: battery, power telemetry and a few system figures, and one write of that
///    minute's readings, exactly as they were read (every row is written as it is taken while
///    the System Utilization window is open);
///  - every second while the popup is open, for a live readout (readings are still 5 seconds apart);
///  - once a minute for everything in Low Power Mode.
/// Every reading is an in-process call and the timer has leeway, so macOS can fold it into
/// wake-ups it was making anyway.
@MainActor
final class ActivityStore: ObservableObject {
    /// Goes up by one each time a new row arrives.
    @Published private(set) var revision = 0
    /// The latest instantaneous readings; only kept current while the popup is open.
    @Published private(set) var reading = ActivitySampler.Reading()

    /// How long activity history (and the journal's event history) is kept.
    @Published private(set) var retentionDays: Int {
        didSet {
            guard retentionDays != oldValue else { return }
            defaults.set(retentionDays, forKey: Self.retentionKey)
            prune()
        }
    }
    static let retentionChoices = [7, 30, 90]

    /// Set by the status item: asks the user to confirm deleting history older than the given
    /// number of days. Returns true to go ahead.
    var confirmDeletingHistory: ((_ days: Int) -> Bool)?

    /// Changes how long history is kept. Shortening it deletes whatever is older than the new
    /// limit, which can't be undone, so that is confirmed first if there is anything to delete.
    func setRetention(days: Int) {
        guard days != retentionDays, Self.retentionChoices.contains(days) else { return }
        if days < retentionDays, hasHistory(olderThanDays: days), confirmDeletingHistory?(days) != true { return }
        retentionDays = days
    }

    private func hasHistory(olderThanDays days: Int) -> Bool {
        guard let journal else { return false }
        let cutoff = Date().timeIntervalSince1970 - TimeInterval(days) * 24 * 3600
        return journal.count("samples", where: "ts < \(cutoff)") + journal.count("events", where: "ts < \(cutoff)") > 0
    }
    private static let retentionKey = "historyDays"
    /// Where the setting lives. The utilization app is a separate process with its own
    /// preferences, so it uses Nightrise's.
    private let defaults: UserDefaults = UtilizationApp.isCurrentProcess
        ? UserDefaults(suiteName: UtilizationApp.mainBundleID) ?? .standard : .standard
    var retention: TimeInterval { TimeInterval(retentionDays) * 24 * 3600 }

    /// The last two hours of rows, oldest first. The default plot (the last hour) is drawn from
    /// this alone, with no database query.
    private(set) var recent: [ActivityRow] = []
    static let recentWindow: TimeInterval = 2 * 3600
    /// When the Mac was asleep: (fell asleep, woke). An open interval has no wake yet.
    private(set) var sleeps: [(start: Double, end: Double?)] = []

    private var journal: Journal?
    private var context: () -> Journal.Context = { Journal.Context() }
    private let sampler = ActivitySampler()
    private var timer: Timer?
    private var lastPrune = Date()
    private let queue = DispatchQueue(label: "com.judnich.nightrise.activity", qos: .utility)
    private var lowPowerObserver: NSObjectProtocol?

    /// Set by the status item while the popup is on screen.
    var popupOpen = false {
        didSet {
            guard popupOpen != oldValue, timer != nil else { return }
            schedule()
            if popupOpen { tick() }
        }
    }

    init() {
        let stored = defaults.integer(forKey: Self.retentionKey)
        retentionDays = Self.retentionChoices.contains(stored) ? stored : 30
    }

    // MARK: Running

    /// Starts sampling into `journal`. `context` supplies the session, power source and lid state.
    func start(journal: Journal, context: @escaping () -> Journal.Context) {
        self.journal = journal
        self.context = context
        loadHistory(from: journal)
        lowPowerObserver = NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.schedule() }
        }
        schedule()
        tick()   // starts the first row now, not one interval from now
    }

    /// Stops sampling and writes whatever is still in memory.
    func stop() {
        timer?.invalidate()
        timer = nil
        if let lowPowerObserver { NotificationCenter.default.removeObserver(lowPowerObserver) }
        lowPowerObserver = nil
        let rows = sampler.takePending()
        let journal = self.journal
        queue.sync { journal?.addRows(rows) }
        self.journal = nil
    }

    private func schedule() {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        sampler.rowInterval = lowPower ? 60 : 5
        let interval: TimeInterval = lowPower ? 60 : popupOpen ? 1 : 5
        timer?.invalidate()
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        t.tolerance = interval * 0.1
        // Keep to the rows' own rhythm: a timer restarted partway through a row (the popup
        // closing, say) fires when that row is due, not a whole interval from now.
        let now = Date().timeIntervalSince1970
        if let due = sampler.nextRowDue, due < now + interval { t.fireDate = Date(timeIntervalSince1970: max(due, now)) }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Takes a reading now (also called at wake, so a row lands right away).
    func tick() {
        guard journal != nil else { return }
        let now = Date()
        let ctx = context()
        let result = sampler.tick(now: now, context: ctx)
        if popupOpen { reading = result.reading }
        guard let row = result.row else { return }
        append(row)
        // While the detail window is open readings are written as they are taken, so that what
        // it reads from the journal is never a minute behind.
        if result.minute || detailOpen { flush() }
        if result.minute, ctx.onAC == false { refreshBatteryOutlook() }
    }

    /// The charger was connected or taken off. On the charger there is nothing to project; on
    /// battery the outlook is worked out at once, and then again each minute.
    func powerSourceChanged(onAC: Bool) {
        if onAC {
            if batteryOutlook != nil { batteryOutlook = nil }
        } else {
            refreshBatteryOutlook()
        }
    }

    /// How fast the battery is expected to run down (see `BatteryForecast`). Nil on the
    /// charger, and when the journal has too little to go by.
    @Published private(set) var batteryOutlook: BatteryForecast.Outlook?

    private func refreshBatteryOutlook() {
        loadForecast(asOf: Date().timeIntervalSince1970) { [weak self] outlook in
            // The charger may have gone back on while the journal was being read.
            guard let self, self.context().onAC == false else { return }
            if self.batteryOutlook != outlook { self.batteryOutlook = outlook }
        }
    }

    /// The battery outlook as of a moment, worked out from the journal off the main thread.
    /// Delivered on the main thread.
    func loadForecast(asOf time: Double, completion: @escaping (BatteryForecast.Outlook?) -> Void) {
        guard let journal else { completion(nil); return }
        queue.async {
            let outlook = BatteryForecast.outlook(journal: journal, now: time)
            DispatchQueue.main.async { completion(outlook) }
        }
    }

    private func append(_ row: ActivityRow) {
        recent.append(row)
        let cutoff = row.ts - Self.recentWindow
        if let first = recent.first, first.ts < cutoff - 300 { recent.removeAll { $0.ts < cutoff } }
        revision += 1
    }

    /// Writes the rows taken since the last write, off the main thread.
    private func flush() {
        guard let journal, timer != nil else { return }
        let rows = sampler.takePending()
        queue.async { journal.addRows(rows) }
        if Date().timeIntervalSince(lastPrune) > 24 * 3600 { prune() }
    }

    /// Deletes history older than the retention, off the main thread: shortening the
    /// retention can remove most of a large journal.
    private func prune() {
        lastPrune = Date()
        guard let journal else { return }
        let retention = self.retention
        queue.async { journal.prune(retention: retention) }
    }

    // MARK: Sleep and wake (drawn as bands on the plot)

    func noteSleep() { sleeps.append((Date().timeIntervalSince1970, nil)) }

    func noteWake() {
        let now = Date().timeIntervalSince1970
        if let last = sleeps.indices.last, sleeps[last].end == nil { sleeps[last].end = now }
    }

    // MARK: History

    private func loadHistory(from journal: Journal) {
        let since = Date().timeIntervalSince1970 - Self.recentWindow
        recent = ActivityHistory.rows(journal: journal, start: since, end: Date().timeIntervalSince1970 + 1)
        var open: Double?
        sleeps = []
        for r in journal.select("SELECT ts, kind FROM events WHERE kind IN ('sleep','wake') ORDER BY id") {
            guard let ts = r[0].double, let kind = r[1].string else { continue }
            if kind == "sleep" {
                open = ts
            } else if let start = open {
                sleeps.append((start, ts))
                open = nil
            }
        }
        revision += 1
    }

    /// Rows covering `start..<end`, worked out from the journal's raw readings (history beyond
    /// the last two hours is never held in memory). A view narrow enough to show individual
    /// readings gets every row; a wider one gets one row per `bucket` seconds, on the same fixed
    /// grid as `PlotSeries`. Delivered on the main thread.
    func loadRows(start: Double, end: Double, bucket: Double, completion: @escaping ([ActivityRow]) -> Void) {
        guard let journal else { completion([]); return }
        queue.async {
            let rows = bucket < 60
                ? ActivityHistory.rows(journal: journal, start: start, end: end)
                : ActivityHistory.buckets(journal: journal, start: start, end: end, bucket: bucket)
            DispatchQueue.main.async { completion(rows) }
        }
    }

    // MARK: Detail window

    /// Set while the detail window is open.
    var detailOpen = false {
        didSet { if detailOpen, !oldValue { flush() } }
    }

    /// Everything the detail window draws for `start..<end`, in about `columns` columns, worked
    /// out from the journal off the main thread. Delivered on the main thread.
    func loadDetail(start: Double, end: Double, columns: Int, bucket: Double? = nil, completion: @escaping (DetailSeries) -> Void) {
        guard let journal else { completion(DetailSeries()); return }
        queue.async {
            let series = DetailHistory.load(journal: journal, start: start, end: end, columns: columns, bucket: bucket)
            DispatchQueue.main.async { completion(series) }
        }
    }

    /// Reads from `journal` without sampling into it. This is how the utilization app, which
    /// only shows what Nightrise records, gets its data.
    func attach(_ journal: Journal) { self.journal = journal }

    /// Debug screenshots: show this journal's history in the popup's plot, without sampling.
    func showHistory(of journal: Journal) {
        self.journal = journal
        loadHistory(from: journal)
    }

    // MARK: Demo data (debug renders have no journal)

    /// Fills the store with a plausible last hour, for previews and screenshots.
    func loadDemo(now: Date = Date()) {
        let end = now.timeIntervalSince1970
        var rows: [ActivityRow] = []
        var seed: UInt64 = 42
        func noise() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double((seed >> 33) % 1000) / 1000
        }
        var battery = 62.0
        for i in stride(from: 3780.0, through: 0, by: -5) {
            let t = end - i
            let phase = (3780 - i) / 3780
            if i > 1500 && i < 1900 { continue }           // asleep for a while
            let busy = phase > 0.55 && phase < 0.8
            let cpu = (busy ? 55 : 9) + noise() * (busy ? 30 : 10) + 6 * sin(phase * 40)
            let gb = 1_073_741_824.0
            let plugged = phase > 0.35
            // This Mac's own cores: the fastest kind takes most of the work, the rest a little.
            let fast = Set(SystemInfo.coreGroups.first?.cores ?? [])
            let coreCount = SystemInfo.coreGroups.reduce(0) { $0 + $1.cores.count }
            let cores = (0..<coreCount).map { core -> Double in
                let share = fast.contains(core) && fast.count < coreCount ? 2.1 : 0.45
                return min(100, max(0, cpu * share * (0.75 + noise() * 0.5)))
            }
            let downloading = phase > 0.62 && phase < 0.74
            var row = ActivityRow(ts: t, coreBusy: cores.map { UInt32($0 * 5) }, coreTotal: cores.map { _ in 500 },
                                  memWired: (4.2 + noise() * 0.1) * gb, memActive: (busy ? 19 : 13 + phase * 2) * gb,
                                  memCompressed: (busy ? 4.5 : 1.6) * gb, memInactive: (busy ? 12 : 17) * gb, memFree: (busy ? 6 : 10) * gb,
                                  thermal: busy ? (phase > 0.7 ? 2 : 1) : 0, onAC: plugged, lidClosed: phase < 0.2, session: phase > 0.1,
                                  powerMode: busy ? 2 : phase < 0.25 ? 1 : 0,
                                  netIn: (downloading ? 38e6 + noise() * 22e6 : 0.15e6 + noise() * noise() * 2.5e6),
                                  netOut: (busy ? 1.2e6 + noise() * 3e6 : 0.05e6 + noise() * noise() * 0.6e6), netSeconds: 5)
            if Int(i) % 60 == 0 {
                battery += plugged ? 0.45 : -0.3
                row.systemMilliwatts = ((busy ? 34 : 9) + noise() * (busy ? 12 : 4)) * 1000
                row.battery = min(100, battery)
                row.swapUsed = (busy ? 1.4 : 0.8) * gb
                row.memPressure = busy && phase > 0.7 ? 2 : 1
            }
            rows.append(row)
        }
        recent = rows
        sleeps = [(end - 1900, end - 1500)]
        reading = ActivitySampler.Reading(cpu: rows.last?.cpu)
        revision += 1
    }
}
