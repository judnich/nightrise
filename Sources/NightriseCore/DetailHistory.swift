import Foundation

/// Everything the detail window draws for one time range, worked out from the journal's raw
/// readings: one value per column of the plot for each signal, plus the events in the range.
///
/// Columns sit on a fixed grid of absolute time (`bucket` seconds each), so a column's value
/// doesn't change as the view moves. A value is nil where nothing was recorded.
public struct DetailSeries {
    public var start: Double = 0
    public var end: Double = 1
    /// Seconds per column.
    public var bucket: Double = 5
    /// The grid index of the first column (`time / bucket`, rounded down).
    public var firstBucket = 0
    public var count = 0

    /// Whether Nightrise took any reading in the column.
    public var recorded: [Bool] = []

    // CPU, as percent of all cores' time. `cores` is each core's own percent busy.
    public var cpuUser: [Double?] = [], cpuSystem: [Double?] = []
    public var cores: [[Double]?] = []

    // Memory, in bytes.
    public var memWired: [Double?] = [], memApp: [Double?] = [], memCompressed: [Double?] = [], memCached: [Double?] = []
    public var swapUsed: [Double?] = []
    /// 1 normal, 2 warning, 4 critical.
    public var pressure: [Int?] = []
    // Memory activity, in bytes per second.
    public var pageIns: [Double?] = [], pageOuts: [Double?] = [], swapIns: [Double?] = [], swapOuts: [Double?] = []
    public var compressions: [Double?] = [], decompressions: [Double?] = []

    // Network, in bytes per second: the physical interfaces together, and each one by name.
    public var netIn: [Double?] = [], netOut: [Double?] = []
    /// The physical interfaces that carried traffic in the range, busiest first.
    public var interfaces: [String] = []
    public var interfaceIn: [String: [Double?]] = [:], interfaceOut: [String: [Double?]] = [:]
    /// Receive and send errors plus dropped packets, per second, on the physical interfaces.
    public var netErrors: [Double?] = []

    // Power, in watts; input in volts and amps.
    public var systemLoad: [Double?] = [], powerIn: [Double?] = []
    public var voltageIn: [Double?] = [], currentIn: [Double?] = []

    // Battery: the displayed percent, charge in mAh, volts, and amps (negative while discharging).
    public var batteryPercent: [Double?] = [], batteryCharge: [Double?] = [], batteryFull: [Double?] = []
    public var batteryVoltage: [Double?] = [], batteryCurrent: [Double?] = []
    /// When each column's battery reading was taken.
    public var batteryTime: [Double?] = []
    /// The latest design capacity in the range.
    public var batteryDesign: Double?

    // System.
    public var load1: [Double?] = [], load5: [Double?] = [], load15: [Double?] = []

    // State, copied from events onto each reading moment.
    public var onAC: [Bool?] = [], lidClosed: [Bool?] = [], session: [Bool?] = []
    public var powerMode: [Int?] = [], thermal: [Int?] = []

    /// When the Mac was asleep, clipped to the range.
    public var sleeps: [(start: Double, end: Double)] = []

    public struct Event {
        public var ts: Double
        public var kind: String
        public var detail: String?
    }
    /// The notable events in the range, oldest first.
    public var events: [Event] = []

    public init() {}

    public var span: Double { end - start }
    /// The middle of column `i`.
    public func time(_ i: Int) -> Double { (Double(firstBucket + i) + 0.5) * bucket }
    /// The column containing `t`, if it is in range.
    public func column(at t: Double) -> Int? {
        let i = Int((t / bucket).rounded(.down)) - firstBucket
        return i >= 0 && i < count ? i : nil
    }

    /// For each column, the column whose state it shows: its own if it has a reading, or the
    /// reading before it when the next one follows within `seconds`. Readings don't land in
    /// every column (a timer runs a little late, or rows are a minute apart in Low Power Mode),
    /// and a state holds until the next reading. A longer silence stays empty.
    public func heldColumns(within seconds: Double = ActivityHistory.maxInterval) -> [Int?] {
        var held = [Int?](repeating: nil, count: count)
        var last: Int?
        for i in 0..<count where recorded[i] {
            if let last, Double(i - last) * bucket <= seconds { for j in (last + 1)..<i { held[j] = last } }
            held[i] = i
            last = i
        }
        return held
    }

    /// CPU busy (user and system) in column `i`.
    public func cpu(_ i: Int) -> Double? {
        guard let user = cpuUser[i], let system = cpuSystem[i] else { return nil }
        return user + system
    }

    /// The part of this series between `start` and `end`, on the same grid. Columns outside
    /// what was loaded are empty. A wider series loaded once can then be shown at any position
    /// inside it without going back to the journal.
    public func slice(start: Double, end: Double) -> DetailSeries {
        var s = self
        s.start = start; s.end = end
        s.firstBucket = Int((start / bucket).rounded(.down))
        s.count = max(0, Int((end / bucket).rounded(.up)) - s.firstBucket)
        let shift = s.firstBucket - firstBucket, n = s.count
        func cut<T>(_ values: [T?]) -> [T?] {
            (0..<n).map { values.indices.contains($0 + shift) ? values[$0 + shift] : nil }
        }
        s.recorded = (0..<n).map { recorded.indices.contains($0 + shift) && recorded[$0 + shift] }
        s.cpuUser = cut(cpuUser); s.cpuSystem = cut(cpuSystem); s.cores = cut(cores)
        s.memWired = cut(memWired); s.memApp = cut(memApp); s.memCompressed = cut(memCompressed); s.memCached = cut(memCached)
        s.swapUsed = cut(swapUsed); s.pressure = cut(pressure)
        s.pageIns = cut(pageIns); s.pageOuts = cut(pageOuts); s.swapIns = cut(swapIns); s.swapOuts = cut(swapOuts)
        s.compressions = cut(compressions); s.decompressions = cut(decompressions)
        s.netIn = cut(netIn); s.netOut = cut(netOut); s.netErrors = cut(netErrors)
        s.interfaceIn = interfaceIn.mapValues(cut); s.interfaceOut = interfaceOut.mapValues(cut)
        s.systemLoad = cut(systemLoad); s.powerIn = cut(powerIn); s.voltageIn = cut(voltageIn); s.currentIn = cut(currentIn)
        s.batteryPercent = cut(batteryPercent); s.batteryCharge = cut(batteryCharge); s.batteryFull = cut(batteryFull)
        s.batteryVoltage = cut(batteryVoltage); s.batteryCurrent = cut(batteryCurrent); s.batteryTime = cut(batteryTime)
        s.load1 = cut(load1); s.load5 = cut(load5); s.load15 = cut(load15)
        s.onAC = cut(onAC); s.lidClosed = cut(lidClosed); s.session = cut(session)
        s.powerMode = cut(powerMode); s.thermal = cut(thermal)
        s.sleeps = sleeps.compactMap { $0.end > start && $0.start < end ? (max($0.start, start), min($0.end, end)) : nil }
        s.events = events.filter { $0.ts >= start && $0.ts < end }
        return s
    }

    /// The system's draw in column `i`, in watts, split by where it came from. The two parts
    /// always add up to the system's own reading: the adapter's and the battery's readings come
    /// from other sensors and never agree with it exactly, so they only set the proportions.
    public func powerSources(_ i: Int) -> (adapter: Double, battery: Double)? {
        guard let total = systemLoad[i] else { return nil }
        let adapter = max(0, powerIn[i] ?? 0)
        var battery = max(0, -(batteryWatts(i) ?? 0))
        // A trickle out of the battery beside a working adapter is sensor noise.
        if adapter > 0, battery < max(0.25, total * 0.02) { battery = 0 }
        if adapter == 0, battery == 0 { return onAC[i] == false ? (0, total) : (total, 0) }
        let share = battery / (adapter + battery)
        return (total * (1 - share), total * share)
    }

    /// Battery power in watts: positive while charging, negative while discharging.
    public func batteryWatts(_ i: Int) -> Double? {
        guard let volts = batteryVoltage[i], let amps = batteryCurrent[i] else { return nil }
        return volts * amps
    }
}

public enum DetailHistory {
    /// The event kinds worth marking on a timeline.
    public static let notableEvents = ["session-start", "session-stop", "session-extend", "sleep", "wake", "lid", "power-source",
                                       "power-adapter", "thermal-state", "relinquish", "restore-failed", "launch", "quit"]

    /// A column width for showing `span` seconds in about `columns` columns: never finer than
    /// the 5 seconds between readings, and a round number of seconds so the grid is stable.
    public static func bucket(forSpan span: Double, columns: Int) -> Double {
        let ideal = span / Double(max(columns, 1))
        for step in [5.0, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14400, 21600, 43200, 86400] where step >= ideal { return step }
        return 86400
    }

    /// The most events loaded for one range. A range with more keeps the newest.
    public static let maxEvents = 3000

    /// The last reading in one column: the column's index (-1 for the column before the first),
    /// when it was taken, the boot it belongs to, and the values asked for.
    private typealias Reading = (b: Int, ts: Double, boot: Data?, v: [Journal.Value])

    /// `bucket` fixes the column width; without it the width comes from the range and `columns`.
    public static func load(journal: Journal, start: Double, end: Double, columns: Int, bucket fixed: Double? = nil) -> DetailSeries {
        var s = DetailSeries()
        s.start = start; s.end = end
        s.bucket = fixed ?? bucket(forSpan: end - start, columns: columns)
        let bucket = s.bucket
        s.firstBucket = Int((start / bucket).rounded(.down))
        s.count = max(0, Int((end / bucket).rounded(.up)) - s.firstBucket)
        let n = s.count, first = s.firstBucket
        guard n > 0 else { return s }

        func empty<T>() -> [T?] { [T?](repeating: nil, count: n) }
        s.recorded = [Bool](repeating: false, count: n)
        s.cpuUser = empty(); s.cpuSystem = empty(); s.cores = [[Double]?](repeating: nil, count: n)
        s.memWired = empty(); s.memApp = empty(); s.memCompressed = empty(); s.memCached = empty()
        s.swapUsed = empty(); s.pressure = empty()
        s.pageIns = empty(); s.pageOuts = empty(); s.swapIns = empty(); s.swapOuts = empty()
        s.compressions = empty(); s.decompressions = empty()
        s.netIn = empty(); s.netOut = empty(); s.netErrors = empty()
        s.systemLoad = empty(); s.powerIn = empty(); s.voltageIn = empty(); s.currentIn = empty()
        s.batteryPercent = empty(); s.batteryCharge = empty(); s.batteryFull = empty()
        s.batteryVoltage = empty(); s.batteryCurrent = empty(); s.batteryTime = empty()
        s.load1 = empty(); s.load5 = empty(); s.load15 = empty()
        s.onAC = empty(); s.lidClosed = empty(); s.session = empty(); s.powerMode = empty(); s.thermal = empty()

        // One column early, so the first column in view has something to difference against.
        let from = Double(first - 1) * bucket
        let args: [Journal.Value] = [.real(from), .real(bucket), .real(end)]
        /// The last row of each column.
        func last(_ table: String, _ columns: String) -> [Reading] {
            journal.select("""
                SELECT CAST(ts / ?2 AS INTEGER), ts, boot_id, \(columns) FROM \(table) WHERE id IN (
                    SELECT MAX(id) FROM \(table) WHERE ts >= ?1 AND ts < ?3 GROUP BY CAST(ts / ?2 AS INTEGER))
                ORDER BY id
                """, args).compactMap { r in
                guard let b = r[0].int, let ts = r[1].double else { return nil }
                return (b - first, ts, r[2].data, Array(r.dropFirst(3)))
            }
        }
        /// Two readings are one interval when they come from the same boot and are no further
        /// apart than the longest gap between rows, or a column and a half.
        func consecutive(_ a: Reading, _ b: Reading) -> Bool {
            a.boot == b.boot && b.ts > a.ts && b.ts - a.ts <= maxGap(bucket)
        }
        let page = ActivityHistory.pageSize(journal)

        // State, and which columns have any reading at all.
        for r in journal.select("""
            SELECT CAST(ts / ?2 AS INTEGER), MAX(session IS NOT NULL), MAX(on_ac), MAX(lid_closed), MAX(power_mode), MAX(thermal)
            FROM samples WHERE ts >= ?1 AND ts < ?3 GROUP BY 1
            """, args) {
            guard let b = r[0].int, b - first >= 0, b - first < n else { continue }
            let i = b - first
            s.recorded[i] = true
            s.session[i] = (r[1].int ?? 0) != 0
            s.onAC[i] = r[2].int.map { $0 != 0 }; s.lidClosed[i] = r[3].int.map { $0 != 0 }
            s.powerMode[i] = r[4].int; s.thermal[i] = r[5].int
        }

        // CPU.
        var previousTicks: (row: Reading, ticks: [[UInt32]])?
        for row in last("cpu", "ticks") {
            guard let ticks = row.v[0].string.flatMap(CPUTicks.parse) else { continue }
            defer { previousTicks = (row, ticks) }
            guard row.b >= 0, row.b < n, let before = previousTicks, consecutive(before.row, row), before.ticks.count == ticks.count else { continue }
            var user: UInt64 = 0, system: UInt64 = 0, all: UInt64 = 0
            var cores: [Double] = []
            for (was, now) in zip(before.ticks, ticks) {
                let d = zip(now, was).map { UInt64($0 &- $1) }
                let total = d.reduce(0, +)
                user += d[0] + d[3]; system += d[1]; all += total
                cores.append(total > 0 ? Double(total - d[2]) / Double(total) * 100 : 0)
            }
            guard all > 0 else { continue }
            s.cpuUser[row.b] = Double(user) / Double(all) * 100
            s.cpuSystem[row.b] = Double(system) / Double(all) * 100
            s.cores[row.b] = cores
        }

        // Memory: levels from the column's last reading, activity from the counters' change.
        var previousMemory: Reading?
        for row in last("memory", "wire_count, active_count, inactive_count, compressor_page_count, purgeable_count, external_page_count, internal_page_count, pageins, pageouts, swapins, swapouts, compressions, decompressions") {
            defer { previousMemory = row }
            let v = row.v.map(\.double)
            if row.b >= 0, row.b < n {
                s.memWired[row.b] = v[0].map { $0 * page }
                s.memCompressed[row.b] = v[3].map { $0 * page }
                // App memory and cached files as Activity Monitor counts them, where the
                // readings for that exist; otherwise the kernel's active and inactive pages.
                if let purgeable = v[4], let external = v[5], let inside = v[6] {
                    s.memApp[row.b] = max(0, inside - purgeable) * page
                    s.memCached[row.b] = (external + purgeable) * page
                } else {
                    s.memApp[row.b] = v[1].map { $0 * page }
                    s.memCached[row.b] = v[2].map { $0 * page }
                }
            }
            guard row.b >= 0, row.b < n, let before = previousMemory, consecutive(before, row) else { continue }
            let seconds = row.ts - before.ts
            func rate(_ index: Int) -> Double? {
                guard let now = v[index], let was = before.v[index].double, now >= was else { return nil }
                return (now - was) * page / seconds
            }
            s.pageIns[row.b] = rate(7); s.pageOuts[row.b] = rate(8); s.swapIns[row.b] = rate(9); s.swapOuts[row.b] = rate(10)
            s.compressions[row.b] = rate(11); s.decompressions[row.b] = rate(12)
        }

        loadNetwork(journal: journal, into: &s, from: from, end: end)

        // Power: averaged over the column (instantaneous readings, about one a minute).
        for r in journal.select("""
            SELECT CAST(ts / ?2 AS INTEGER), AVG(system_load), AVG(system_power_in), AVG(system_voltage_in), AVG(system_current_in)
            FROM power WHERE ts >= ?1 AND ts < ?3 GROUP BY 1
            """, args) {
            guard let b = r[0].int, b - first >= 0, b - first < n else { continue }
            let i = b - first
            s.systemLoad[i] = r[1].double.map { $0 / 1000 }; s.powerIn[i] = r[2].double.map { $0 / 1000 }
            s.voltageIn[i] = r[3].double.map { $0 / 1000 }; s.currentIn[i] = r[4].double.map { $0 / 1000 }
        }
        for row in last("battery", "percent, raw_current_capacity, raw_max_capacity, voltage, amperage, design_capacity") where row.b >= 0 && row.b < n {
            let v = row.v.map(\.double)
            s.batteryPercent[row.b] = v[0]; s.batteryCharge[row.b] = v[1]; s.batteryFull[row.b] = v[2]
            s.batteryVoltage[row.b] = v[3].map { $0 / 1000 }; s.batteryCurrent[row.b] = v[4].map { $0 / 1000 }
            s.batteryTime[row.b] = row.ts
            if let design = v[5] { s.batteryDesign = design }
        }
        for row in last("system", "swap_used, mem_pressure, load1, load5, load15") where row.b >= 0 && row.b < n {
            s.swapUsed[row.b] = row.v[0].double; s.pressure[row.b] = row.v[1].int
            s.load1[row.b] = row.v[2].double; s.load5[row.b] = row.v[3].double; s.load15[row.b] = row.v[4].double
        }

        // Sleep, and the events worth marking.
        // A sleep ends at the wake recorded after it or, failing that, at the next reading
        // taken (readings stop while the Mac is asleep). A reading within a second of the sleep
        // was already under way when the Mac went down, so it doesn't count as the wake.
        // Of the sleeps that began before the range, only the last can reach into it.
        let earliest = journal.select("SELECT MAX(ts) FROM events WHERE kind = 'sleep' AND ts < ?", [.real(start)]).first?.first?.double ?? start
        for r in journal.select("SELECT ts FROM events WHERE kind = 'sleep' AND ts >= ? AND ts < ? ORDER BY id", [.real(earliest), .real(end)]) {
            guard let slept = r[0].double else { continue }
            let woke = journal.select("""
                SELECT MIN(t) FROM (SELECT MIN(ts) AS t FROM events WHERE kind = 'wake' AND ts > ?1
                                    UNION ALL SELECT MIN(ts) FROM samples WHERE ts > ?1 + 1)
                """, [.real(slept)]).first?.first?.double ?? Date().timeIntervalSince1970
            if woke > start, slept < end { s.sleeps.append((max(slept, start), min(woke, end))) }
        }
        let kinds = notableEvents.map { "'\($0)'" }.joined(separator: ",")
        let newest = journal.select("SELECT ts, kind, detail FROM events WHERE ts >= ? AND ts < ? AND kind IN (\(kinds)) ORDER BY id DESC LIMIT \(maxEvents)",
                                    [.real(start), .real(end)])
        for r in newest.reversed() {
            guard let ts = r[0].double, let kind = r[1].string else { continue }
            s.events.append(.init(ts: ts, kind: kind, detail: r[2].string))
        }
        return s
    }

    /// The longest two readings can be apart and still count as one interval, for columns of
    /// `bucket` seconds.
    private static func maxGap(_ bucket: Double) -> Double { max(ActivityHistory.maxInterval, bucket * 1.5) }

    /// Fills in the network rates from the rows in `from..<end`. In a narrow view the
    /// interfaces' counters are followed through every row written; in a wide one only the
    /// once-a-minute snapshots are read.
    private static func loadNetwork(journal: Journal, into s: inout DetailSeries, from: Double, end: Double) {
        let n = s.count, first = s.firstBucket, bucket = s.bucket
        let physical = NetworkInterface.physicalTypesSQL
        func counter(_ r: [Journal.Value]) -> InterfaceCounters.Counter {
            .init(received: r[4].double ?? 0, sent: r[5].double ?? 0, errors: r[6].double ?? 0, start: r[7].double)
        }
        /// The physical interfaces' counters as of some moment in a column.
        typealias Mark = (b: Int, ts: Double, counters: InterfaceCounters)
        var marks: [Mark] = []

        if bucket >= 60 {
            for r in journal.select("""
                SELECT CAST(ts / ?2 AS INTEGER), ts, boot_id, name, ibytes, obytes, ierrors + oerrors + iqdrops, \(journal.counterStartSQL) FROM network
                WHERE snapshot = 1 AND type IN \(physical) AND ts IN (
                    SELECT MAX(ts) FROM network WHERE snapshot = 1 AND ts >= ?1 AND ts < ?3 GROUP BY CAST(ts / ?2 AS INTEGER))
                ORDER BY id
                """, [.real(from), .real(bucket), .real(end)]) {
                guard let b = r[0].int, let ts = r[1].double, let name = r[3].string else { continue }
                if marks.last?.ts != ts { marks.append((b - first, ts, InterfaceCounters(boot: r[2].data, complete: true))) }
                marks[marks.count - 1].counters.counters[name] = counter(r)
            }
        } else {
            // Follow the counters forward; a column's mark is their state at its last reading.
            var state = InterfaceCounters()
            // The rows written at one moment, as a group.
            var groups: [(ts: Double, boot: Data?, snapshot: Bool, rows: [(name: String, counter: InterfaceCounters.Counter)])] = []
            let lead: [Journal.Value] = [.real(from - ActivityHistory.snapshotLead), .real(end)]
            for r in journal.select("""
                SELECT ts, boot_id, snapshot, CASE WHEN type IN \(physical) THEN name END, ibytes, obytes, ierrors + oerrors + iqdrops, \(journal.counterStartSQL)
                FROM network WHERE ts >= ? AND ts < ? AND (snapshot = 1 OR type IN \(physical)) ORDER BY id
                """, lead) {
                guard let ts = r[0].double else { continue }
                if groups.last?.ts != ts { groups.append((ts, r[1].data, false, [])) }
                if r[2].int == 1 { groups[groups.count - 1].snapshot = true }
                if let name = r[3].string { groups[groups.count - 1].rows.append((name, counter(r))) }
            }
            var index = 0
            for moment in journal.select("SELECT ts, boot_id FROM samples WHERE ts >= ? AND ts < ? ORDER BY id", lead) {
                guard let ts = moment[0].double else { continue }
                while index < groups.count, groups[index].ts <= ts {
                    let group = groups[index]; index += 1
                    state.apply(boot: group.boot, snapshot: group.snapshot, rows: group.rows)
                }
                guard state.complete, state.boot == moment[1].data else { continue }
                let b = Int((ts / bucket).rounded(.down)) - first
                if marks.last?.b == b { marks[marks.count - 1] = (b, ts, state) } else { marks.append((b, ts, state)) }
            }
        }

        var totals: [String: Double] = [:]
        var before: Mark?
        for mark in marks {
            defer { before = mark }
            guard mark.b >= 0, mark.b < n, let was = before, mark.ts > was.ts, mark.ts - was.ts <= maxGap(bucket),
                  let change = mark.counters.change(since: was.counters) else { continue }
            let seconds = mark.ts - was.ts
            s.netIn[mark.b] = change.total.received / seconds; s.netOut[mark.b] = change.total.sent / seconds
            s.netErrors[mark.b] = change.total.errors / seconds
            for (name, traffic) in change.interfaces {
                let down = traffic.received / seconds, up = traffic.sent / seconds
                if s.interfaceIn[name] == nil {
                    s.interfaceIn[name] = [Double?](repeating: nil, count: n); s.interfaceOut[name] = [Double?](repeating: nil, count: n)
                }
                s.interfaceIn[name]![mark.b] = down; s.interfaceOut[name]![mark.b] = up
                totals[name, default: 0] += (down + up) * seconds
            }
        }
        s.interfaces = totals.filter { $0.value > 0 }.sorted { $0.value > $1.value }.map(\.key)
    }
}
