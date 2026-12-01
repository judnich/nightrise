import Foundation
import NightriseCore

/// The data behind one drawing of the activity plot: rows averaged into as many columns as the
/// plot has room for, over one time range.
struct PlotSeries {
    /// One column of the CPU, memory and network lanes and of the state strips.
    struct Point {
        var t: Double                 // center of the column
        /// Percent of all cores' time spent busy, and each core's own percent busy (in the
        /// kernel's core order). Nil where CPU time wasn't recorded.
        var cpu: Double?
        var cores: [Double]?
        /// Network traffic on the physical interfaces, in bytes per second.
        var netIn: Double?, netOut: Double?
        /// Memory in bytes, averaged over the column. Nil where it wasn't recorded.
        var wired: Double?, active: Double?, compressed: Double?, inactive: Double?
        var onAC = false, lidClosed = false, session = false
        /// The power mode in effect: 0 automatic, 1 low power, 2 high power; nil if not recorded.
        var mode: Int?
    }

    /// One column of the power lane. A column takes the hottest thermal state within it, so a
    /// short hot spell isn't averaged away when zoomed out.
    struct Power {
        var t0: Double, t1: Double
        var watts: Double?, battery: Double?
        /// Swap in use (bytes) and the highest memory pressure (1 normal, 2 warning, 4 critical).
        var swap: Double?, pressure: Int?
        var thermal = 0
    }

    var start: Double = 0
    var end: Double = 1
    /// Seconds per column of `points`, and per column of `power`.
    var bucket: Double = 5
    var powerBucket: Double = 60
    var points: [Point] = []
    var power: [Power] = []
    /// When the Mac was asleep, clipped to the range.
    var sleeps: [(start: Double, end: Double)] = []
    var maxWatts: Double = 0
    /// The highest network rate in view, in bytes per second (either direction).
    var maxNet: Double = 0

    var span: Double { end - start }
    static let empty = PlotSeries()

    /// The stored row length; columns are never narrower than this.
    static let rowSeconds: Double = 5

    static func bucket(forSpan span: Double, columns: Int) -> Double {
        max(rowSeconds, span / Double(max(columns, 1)))
    }

    static func powerBucket(forSpan span: Double) -> Double {
        // One column per minute at the default hour; never more than about 72 columns.
        max(60, (span / 72 / 60).rounded(.up) * 60)
    }

    /// Averages `rows` (oldest first; raw rows, already-averaged rows, or a mix) into columns.
    static func build(rows: [ActivityRow], sleeps: [(start: Double, end: Double?)], start: Double, end: Double,
                      columns: Int, now: Double) -> PlotSeries {
        var s = PlotSeries()
        s.start = start
        s.end = end
        s.bucket = bucket(forSpan: end - start, columns: columns)
        s.powerBucket = powerBucket(forSpan: end - start)

        struct Acc {
            var busy: [UInt64] = [], total: [UInt64] = []
            var netIn = 0.0, netOut = 0.0, netSeconds = 0.0
            var wired = 0.0, active = 0.0, compressed = 0.0, inactive = 0.0, memN = 0
            var onAC = false, lid = false, session = false
            var mode: Int?
        }
        struct PowerAcc { var watts = 0.0, wattsN = 0, thermal = 0; var battery: Double?; var swap: Double?; var pressure: Int? }
        var acc: [Int: Acc] = [:]
        var pacc: [Int: PowerAcc] = [:]
        // Columns sit on a fixed grid of absolute time. The view's edges move every time new data arrives; if the columns moved with
        // them, the same samples would be regrouped and re-averaged on every update and the
        // lines would jitter. On a fixed grid a column's value never changes once its time has
        // passed, and the plot simply slides.
        for row in rows where row.ts >= start - s.bucket && row.ts < end {
            let b = Int((row.ts / s.bucket).rounded(.down))
            var a = acc[b] ?? Acc()
            // Tick counts add up exactly, so a column's percentage is right however long each
            // of its rows was. A row with a different number of cores starts the column over.
            if let busy = row.coreBusy, let total = row.coreTotal, busy.count == total.count {
                if a.busy.count != busy.count { a.busy = busy.map(UInt64.init); a.total = total.map(UInt64.init) }
                else { for i in busy.indices { a.busy[i] += UInt64(busy[i]); a.total[i] += UInt64(total[i]) } }
            }
            if let received = row.netIn, let sent = row.netOut, let seconds = row.netSeconds, seconds > 0 {
                a.netIn += received; a.netOut += sent; a.netSeconds += seconds
            }
            if let w = row.memWired, let ac = row.memActive, let c = row.memCompressed {
                a.wired += w; a.active += ac; a.compressed += c
                a.inactive += row.memInactive ?? 0
                a.memN += 1
            }
            a.onAC = a.onAC || row.onAC == true
            a.lid = a.lid || row.lidClosed == true
            a.session = a.session || row.session
            if let mode = row.powerMode { a.mode = mode }      // the latest in the column
            acc[b] = a

            let pb = Int((row.ts / s.powerBucket).rounded(.down))
            var p = pacc[pb] ?? PowerAcc()
            if let w = row.systemMilliwatts { p.watts += w / 1000; p.wattsN += 1 }
            // The battery is a level, so the column shows the latest reading in it. An average
            // of two readings of 99 and 100 would round up to 100.
            if let v = row.battery { p.battery = v }
            p.thermal = max(p.thermal, row.thermal)
            if let v = row.swapUsed { p.swap = v }
            if let v = row.memPressure { p.pressure = max(p.pressure ?? 0, v) }
            pacc[pb] = p
        }
        s.points = acc.keys.sorted().map { b in
            let a = acc[b]!
            let all = a.total.reduce(0, +)
            return Point(t: (Double(b) + 0.5) * s.bucket,
                         cpu: all > 0 ? Double(a.busy.reduce(0, +)) / Double(all) * 100 : nil,
                         cores: all > 0 ? zip(a.busy, a.total).map { $1 > 0 ? Double($0) / Double($1) * 100 : 0 } : nil,
                         netIn: a.netSeconds > 0 ? a.netIn / a.netSeconds : nil,
                         netOut: a.netSeconds > 0 ? a.netOut / a.netSeconds : nil,
                         wired: a.memN > 0 ? a.wired / Double(a.memN) : nil,
                         active: a.memN > 0 ? a.active / Double(a.memN) : nil,
                         compressed: a.memN > 0 ? a.compressed / Double(a.memN) : nil,
                         inactive: a.memN > 0 ? a.inactive / Double(a.memN) : nil,
                         onAC: a.onAC, lidClosed: a.lid, session: a.session, mode: a.mode)
        }
        s.power = pacc.keys.sorted().map { b in
            let p = pacc[b]!
            return Power(t0: Double(b) * s.powerBucket, t1: min(end, Double(b + 1) * s.powerBucket),
                         watts: p.wattsN > 0 ? p.watts / Double(p.wattsN) : nil,
                         battery: p.battery, swap: p.swap, pressure: p.pressure, thermal: p.thermal)
        }
        s.maxWatts = s.power.compactMap(\.watts).max() ?? 0
        s.maxNet = s.points.reduce(0) { max($0, $1.netIn ?? 0, $1.netOut ?? 0) }
        s.sleeps = sleeps.compactMap { interval in
            let a = max(start, interval.start), b = min(end, interval.end ?? now)
            return b > a ? (a, b) : nil
        }
        return s
    }

    /// The column nearest `t`, if one is close enough to be "at" that time.
    func point(near t: Double) -> Point? {
        guard let best = points.min(by: { abs($0.t - t) < abs($1.t - t) }), abs(best.t - t) <= bucket * 1.5 else { return nil }
        return best
    }

    func power(at t: Double) -> Power? {
        power.first { t >= $0.t0 && t < $0.t1 }
    }
}
