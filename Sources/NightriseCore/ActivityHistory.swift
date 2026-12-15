import Foundation

/// The physical interfaces' counters at one moment, either followed forward through the
/// `network` rows or taken whole from a snapshot.
struct InterfaceCounters {
    struct Counter {
        var received = 0.0, sent = 0.0
        /// Receive and send errors plus dropped packets, where the caller reads them.
        var errors = 0.0
        var start: Double?   // nil for legacy route counters
    }

    var boot: Data?
    var counters: [String: Counter] = [:]
    /// Whether every interface is accounted for, which takes a snapshot from this boot.
    var complete = false

    /// Applies the rows written at one moment. A new boot starts over, and a snapshot replaces
    /// the whole set.
    mutating func apply(boot: Data?, snapshot: Bool, rows: [(name: String, counter: Counter)]) {
        if self.boot != boot { counters = [:]; complete = false; self.boot = boot }
        if snapshot { counters = [:]; complete = true }
        for row in rows { counters[row.name] = row.counter }
    }

    /// What each interface counted since `before`, and the sum over all of them. Nil when that
    /// can't be known. Skip interfaces that appeared, reset or changed counter sources.
    func change(since before: InterfaceCounters) -> (total: Counter, interfaces: [String: Counter])? {
        guard boot == before.boot, complete, before.complete else { return nil }
        var total = Counter(), interfaces: [String: Counter] = [:]
        for (name, now) in counters {
            guard let was = before.counters[name] else { continue }
            guard now.start == was.start, now.received >= was.received, now.sent >= was.sent else { continue }
            let change = Counter(received: now.received - was.received, sent: now.sent - was.sent, errors: max(0, now.errors - was.errors))
            interfaces[name] = change
            total.received += change.received; total.sent += change.sent; total.errors += change.errors
        }
        guard !interfaces.isEmpty else { return nil }
        return (total, interfaces)
    }
}

/// Reads the journal's raw readings back as `ActivityRow`s for the plot. Everything derived
/// (percentages, rates, bytes) is worked out here, at read time.
public enum ActivityHistory {
    /// Two readings further apart than this aren't treated as one interval: the app wasn't
    /// running in between, and the plot shows that as a gap.
    public static let maxInterval: Double = 150

    /// Snapshots of every interface are written about a minute apart, so reading the `network`
    /// rows from this much before a range finds one by the time the range starts.
    static let snapshotLead: Double = 90

    /// Bytes per page for the journal's memory readings, as its latest run recorded it.
    static func pageSize(_ journal: Journal) -> Double {
        journal.select("SELECT page_size FROM runs WHERE page_size IS NOT NULL ORDER BY id DESC LIMIT 1").first?.first?.double
            ?? Double(SystemInfo.pageSize)
    }

    private struct TickReading { var ts: Double; var boot: Data?; var ticks: [[UInt32]] }

    private static func delta(_ before: TickReading, _ after: TickReading) -> (busy: [UInt32], total: [UInt32])? {
        guard before.boot == after.boot, after.ts > before.ts else { return nil }
        return CPUTicks.delta(from: before.ticks, to: after.ticks)
    }

    private static let physicalTypes = NetworkInterface.physicalTypesSQL

    // MARK: Every row

    /// One `ActivityRow` per reading moment in `start..<end`, oldest first.
    public static func rows(journal: Journal, start: Double, end: Double) -> [ActivityRow] {
        let from = start - maxInterval       // far enough back to have something to difference against
        let range: [Journal.Value] = [.real(from), .real(end)]
        let page = pageSize(journal)

        var cpu: [Double: (busy: [UInt32], total: [UInt32])] = [:]
        var previous: TickReading?
        for r in journal.select("SELECT ts, boot_id, ticks FROM cpu WHERE ts >= ? AND ts < ? ORDER BY id", range) {
            guard let ts = r[0].double, let ticks = r[2].string.flatMap(CPUTicks.parse) else { continue }
            let reading = TickReading(ts: ts, boot: r[1].data, ticks: ticks)
            if let previous, ts - previous.ts <= maxInterval, let d = delta(previous, reading) { cpu[ts] = d }
            previous = reading
        }

        var memory: [Double: [Double]] = [:]
        for r in journal.select("SELECT ts, wire_count, active_count, compressor_page_count, inactive_count, free_count FROM memory WHERE ts >= ? AND ts < ?", range) {
            guard let ts = r[0].double else { continue }
            memory[ts] = r.dropFirst().map { ($0.double ?? 0) * page }
        }

        // Network rows grouped by the moment they were written.
        var network: [Double: (boot: Data?, snapshot: Bool, rows: [(name: String, counter: InterfaceCounters.Counter)])] = [:]
        let lead = from - snapshotLead
        for r in journal.select("SELECT ts, boot_id, snapshot, name, ibytes, obytes, \(journal.counterStartSQL) FROM network WHERE ts >= ? AND ts < ? AND type IN \(physicalTypes) ORDER BY id",
                                [.real(lead), .real(end)]) {
            guard let ts = r[0].double, let name = r[3].string else { continue }
            var group = network[ts] ?? (r[1].data, false, [])
            if r[2].int == 1 { group.snapshot = true }
            group.rows.append((name, .init(received: r[4].double ?? 0, sent: r[5].double ?? 0, start: r[6].double)))
            network[ts] = group
        }
        // Snapshots whose physical interfaces were all filtered out still count as snapshots.
        for r in journal.select("SELECT DISTINCT ts, boot_id FROM network WHERE ts >= ? AND ts < ? AND snapshot = 1", [.real(lead), .real(end)]) {
            guard let ts = r[0].double else { continue }
            var group = network[ts] ?? (r[1].data, true, [])
            group.snapshot = true
            network[ts] = group
        }

        func byTime(_ sql: String) -> [Double: [Journal.Value]] {
            var out: [Double: [Journal.Value]] = [:]
            for r in journal.select(sql, range) { if let ts = r[0].double { out[ts] = Array(r.dropFirst()) } }
            return out
        }
        let battery = byTime("SELECT ts, percent FROM battery WHERE ts >= ? AND ts < ?")
        let power = byTime("SELECT ts, system_load FROM power WHERE ts >= ? AND ts < ?")
        let system = byTime("SELECT ts, swap_used, mem_pressure FROM system WHERE ts >= ? AND ts < ?")

        var out: [ActivityRow] = []
        var interfaces = InterfaceCounters()
        var networkTimes = network.keys.sorted()[...]
        var lastTime: Double?
        let samples = journal.select("SELECT ts, boot_id, session IS NOT NULL, on_ac, lid_closed, power_mode, thermal FROM samples WHERE ts >= ? AND ts < ? ORDER BY id",
                                     [.real(lead), .real(end)])
        for r in samples {
            guard let ts = r[0].double else { continue }
            // Bring the interface state up to this moment. Rows written at this very moment
            // give the traffic since the previous one; none written means nothing changed.
            var traffic: InterfaceCounters.Counter? = interfaces.complete && interfaces.boot == r[1].data ? .init() : nil
            while let first = networkTimes.first, first <= ts {
                networkTimes = networkTimes.dropFirst()
                guard let group = network[first] else { continue }
                let before = interfaces
                interfaces.apply(boot: group.boot, snapshot: group.snapshot, rows: group.rows)
                traffic = interfaces.change(since: before)?.total
            }
            defer { lastTime = ts }
            guard ts >= start else { continue }
            var row = ActivityRow(ts: ts, thermal: r[6].int ?? 0, onAC: r[3].int.map { $0 != 0 },
                                  lidClosed: r[4].int.map { $0 != 0 }, session: (r[2].int ?? 0) != 0, powerMode: r[5].int)
            if let d = cpu[ts] { row.coreBusy = d.busy; row.coreTotal = d.total }
            if let m = memory[ts], m.count == 5 {
                row.memWired = m[0]; row.memActive = m[1]; row.memCompressed = m[2]; row.memInactive = m[3]; row.memFree = m[4]
            }
            if let traffic, let lastTime, ts > lastTime, ts - lastTime <= maxInterval {
                row.netIn = traffic.received; row.netOut = traffic.sent; row.netSeconds = ts - lastTime
            }
            row.battery = battery[ts]?.first?.double
            row.systemMilliwatts = power[ts]?.first?.double
            if let s = system[ts] { row.swapUsed = s[0].double; row.memPressure = s[1].int }
            out.append(row)
        }
        return out
    }

    // MARK: Buckets (wide views)

    /// One `ActivityRow` per `bucket` seconds over `start..<end`, on a grid of absolute time,
    /// for views too wide to read every row. Counters are differenced between the last
    /// reading of one bucket and the last of the one before, so the cost depends on the number
    /// of buckets and not on the number of rows. Meant for buckets of a minute or more, since
    /// network traffic is taken from the once-a-minute snapshots.
    public static func buckets(journal: Journal, start: Double, end: Double, bucket: Double) -> [ActivityRow] {
        let firstBucket = Int((start / bucket).rounded(.down))
        // Read from one bucket early, to have something to difference against.
        let args: [Journal.Value] = [.real(Double(firstBucket - 1) * bucket), .real(bucket), .real(end)]
        let page = pageSize(journal)
        var rows: [Int: ActivityRow] = [:]
        func row(_ b: Int) -> ActivityRow { rows[b] ?? ActivityRow(ts: (Double(b) + 0.5) * bucket) }

        for r in journal.select("""
            SELECT CAST(ts / ?2 AS INTEGER) AS b, MAX(session IS NOT NULL), MAX(on_ac), MAX(lid_closed), MAX(power_mode), MAX(thermal)
            FROM samples WHERE ts >= ?1 AND ts < ?3 GROUP BY b
            """, args) {
            guard let b = r[0].int, b >= firstBucket else { continue }
            var x = row(b)
            x.session = (r[1].int ?? 0) != 0; x.onAC = r[2].int.map { $0 != 0 }; x.lidClosed = r[3].int.map { $0 != 0 }
            x.powerMode = r[4].int; x.thermal = r[5].int ?? 0
            rows[b] = x
        }
        for r in journal.select("""
            SELECT CAST(ts / ?2 AS INTEGER) AS b, AVG(wire_count), AVG(active_count), AVG(compressor_page_count), AVG(inactive_count), AVG(free_count)
            FROM memory WHERE ts >= ?1 AND ts < ?3 GROUP BY b
            """, args) {
            guard let b = r[0].int, rows[b] != nil else { continue }
            let m = r.dropFirst().map { ($0.double ?? 0) * page }
            rows[b]!.memWired = m[0]; rows[b]!.memActive = m[1]; rows[b]!.memCompressed = m[2]; rows[b]!.memInactive = m[3]; rows[b]!.memFree = m[4]
        }
        for r in journal.select("SELECT CAST(ts / ?2 AS INTEGER) AS b, AVG(system_load) FROM power WHERE ts >= ?1 AND ts < ?3 GROUP BY b", args) {
            guard let b = r[0].int, rows[b] != nil else { continue }
            rows[b]!.systemMilliwatts = r[1].double
        }
        // The battery's charge is a level, so the bucket takes its latest reading.
        for r in journal.select("""
            SELECT CAST(ts / ?2 AS INTEGER) AS b, percent FROM battery
            WHERE id IN (SELECT MAX(id) FROM battery WHERE ts >= ?1 AND ts < ?3 GROUP BY CAST(ts / ?2 AS INTEGER))
            """, args) {
            guard let b = r[0].int, rows[b] != nil else { continue }
            rows[b]!.battery = r[1].double
        }
        for r in journal.select("SELECT CAST(ts / ?2 AS INTEGER) AS b, AVG(swap_used), MAX(mem_pressure) FROM system WHERE ts >= ?1 AND ts < ?3 GROUP BY b", args) {
            guard let b = r[0].int, rows[b] != nil else { continue }
            rows[b]!.swapUsed = r[1].double; rows[b]!.memPressure = r[2].int
        }

        // CPU: the first and last reading of each bucket.
        var ticks: [Int: (first: TickReading, last: TickReading)] = [:]
        for r in journal.select("""
            SELECT CAST(ts / ?2 AS INTEGER) AS b, ts, boot_id, ticks FROM cpu WHERE id IN (
                SELECT MIN(id) FROM cpu WHERE ts >= ?1 AND ts < ?3 GROUP BY CAST(ts / ?2 AS INTEGER)
                UNION SELECT MAX(id) FROM cpu WHERE ts >= ?1 AND ts < ?3 GROUP BY CAST(ts / ?2 AS INTEGER))
            ORDER BY id
            """, args) {
            guard let b = r[0].int, let ts = r[1].double, let parsed = r[3].string.flatMap(CPUTicks.parse) else { continue }
            let reading = TickReading(ts: ts, boot: r[2].data, ticks: parsed)
            if ticks[b] == nil { ticks[b] = (reading, reading) } else { ticks[b]!.last = reading }
        }
        for (b, pair) in ticks where rows[b] != nil {
            // From the end of the bucket before when it follows on directly; otherwise only
            // what was read inside this bucket.
            var d: (busy: [UInt32], total: [UInt32])?
            if let before = ticks[b - 1], pair.first.ts - before.last.ts <= maxInterval { d = delta(before.last, pair.last) }
            if d == nil { d = delta(pair.first, pair.last) }
            if let d { rows[b]!.coreBusy = d.busy; rows[b]!.coreTotal = d.total }
        }

        // Network: the first and last snapshot of each bucket, summed per interface.
        typealias Snapshot = (ts: Double, counters: InterfaceCounters)
        var snapshots: [Int: (first: Snapshot, last: Snapshot)] = [:]
        for r in journal.select("""
            SELECT CAST(ts / ?2 AS INTEGER) AS b, ts, boot_id, name, ibytes, obytes, \(journal.counterStartSQL) FROM network
            WHERE snapshot = 1 AND type IN \(physicalTypes) AND ts IN (
                SELECT MIN(ts) FROM network WHERE snapshot = 1 AND ts >= ?1 AND ts < ?3 GROUP BY CAST(ts / ?2 AS INTEGER)
                UNION SELECT MAX(ts) FROM network WHERE snapshot = 1 AND ts >= ?1 AND ts < ?3 GROUP BY CAST(ts / ?2 AS INTEGER))
            ORDER BY id
            """, args) {
            guard let b = r[0].int, let ts = r[1].double, let name = r[3].string else { continue }
            let counter = InterfaceCounters.Counter(received: r[4].double ?? 0, sent: r[5].double ?? 0, start: r[6].double)
            let alone: Snapshot = (ts, InterfaceCounters(boot: r[2].data, counters: [name: counter], complete: true))
            if snapshots[b] == nil {
                snapshots[b] = (alone, alone)
            } else if snapshots[b]!.first.ts == ts {
                snapshots[b]!.first.counters.counters[name] = counter
                snapshots[b]!.last.counters.counters[name] = counter
            } else if snapshots[b]!.last.ts == ts {
                snapshots[b]!.last.counters.counters[name] = counter
            } else {
                snapshots[b]!.last = alone
            }
        }
        func traffic(_ before: Snapshot, _ after: Snapshot) -> (received: Double, sent: Double, seconds: Double)? {
            guard after.ts > before.ts, let total = after.counters.change(since: before.counters)?.total else { return nil }
            return (total.received, total.sent, after.ts - before.ts)
        }
        for (b, pair) in snapshots where rows[b] != nil {
            var t: (received: Double, sent: Double, seconds: Double)?
            if let before = snapshots[b - 1], pair.first.ts - before.last.ts <= max(maxInterval, bucket) { t = traffic(before.last, pair.last) }
            if t == nil { t = traffic(pair.first, pair.last) }
            if let t { rows[b]!.netIn = t.received; rows[b]!.netOut = t.sent; rows[b]!.netSeconds = t.seconds }
        }
        return rows.keys.sorted().map { rows[$0]! }
    }
}
