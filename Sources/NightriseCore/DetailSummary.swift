import Foundation

/// Figures summed up over a series, for the detail window's summary tiles and readouts.
///
/// Readings can be sparser than columns: power is read once a minute whatever the column width,
/// and in Low Power Mode every reading is a minute apart. Each figure here therefore counts the
/// time a reading stands for, which is often more than its own column.
extension DetailSeries {
    /// The columns that cover `start` to `end`, kept within the series.
    public func columns(from start: Double, to end: Double) -> Range<Int> {
        let first = min(max(Int((start / bucket).rounded(.down)) - firstBucket, 0), count)
        let last = min(max(Int((end / bucket).rounded(.up)) - firstBucket, first), count)
        return first..<last
    }

    /// How many columns apart two readings can be and still count as following one another.
    public var reach: Int { max(1, Int((ActivityHistory.maxInterval / bucket).rounded(.up))) }

    /// How many columns a minute takes up, and so how many a once-a-minute reading stands for.
    public var columnsPerMinute: Int { max(1, Int((60 / bucket).rounded())) }

    /// The column of the latest reading at or before column `i`, looking back no further than
    /// `reach`. Values read once a minute are found this way from the columns between them.
    public func lastReading<T>(in values: [T?], at i: Int) -> Int? {
        guard values.indices.contains(i) else { return nil }
        return (max(0, i - reach)...i).last { values[$0] != nil }
    }

    /// The mean of the readings. Columns without one don't count.
    public func average(of values: [Double?]) -> Double? {
        let readings = values.compactMap { $0 }
        return readings.isEmpty ? nil : readings.reduce(0, +) / Double(readings.count)
    }

    /// The bytes carried over the series, from a rate per column. A rate is the traffic since
    /// the reading before it, so it counts for every column back to that reading. The first
    /// reading in the series was measured from one that came before the series began, and
    /// counts for the columns from the start.
    public func bytes(at rate: [Double?]) -> Double? {
        let limit = reach
        var total = 0.0, any = false, previous: Int?
        for i in 0..<count {
            if let value = rate[i] {
                let columns = previous.map { i - $0 } ?? i + 1
                total += value * Double(columns <= limit ? columns : 1) * bucket
                any = true
            }
            if recorded[i] || rate[i] != nil { previous = i }
        }
        return any ? total : nil
    }

    /// Each power reading with the columns it stands for: back to the reading before it or,
    /// after a gap in the readings, the minute that usually separates them.
    public func powerSpans() -> [(reading: Int, watts: Double, columns: ClosedRange<Int>)] {
        let minute = columnsPerMinute, gap = max(minute, reach)
        var spans: [(reading: Int, watts: Double, columns: ClosedRange<Int>)] = []
        var previous: Int?
        for i in 0..<count {
            guard let watts = systemLoad[i] else { continue }
            let first = previous.flatMap { i - $0 <= gap ? $0 + 1 : nil } ?? i - minute + 1
            spans.append((i, watts, max(0, first)...i))
            previous = i
        }
        return spans
    }

    /// The energy the Mac used over the series, in watt-hours: each power reading times the
    /// time it stands for.
    public var energy: Double? {
        let spans = powerSpans()
        guard !spans.isEmpty else { return nil }
        return spans.reduce(0) { $0 + $1.watts * Double($1.columns.count) * bucket } / 3600
    }

    /// How long a state was on, in seconds. A state holds from its reading until the next one,
    /// as `heldColumns` has it.
    public func seconds(on state: [Bool?]) -> Double {
        Double(heldColumns().filter { $0.flatMap { state[$0] } == true }.count) * bucket
    }

    /// How fast the charge moved while the Mac stayed on one power source, in percent of a full
    /// charge per hour: the fall on battery, or the rise on the charger when `charging`. It is
    /// the change between readings that follow one another with the source the same throughout,
    /// over the time those readings span. Time on the other source, and silences such as sleep,
    /// don't count. Nil without at least `minimum` seconds on the source, or when the charge
    /// didn't move that way.
    public func batteryRate(charging: Bool, minimum: Double = 300) -> Double? {
        let gap = max(columnsPerMinute, reach)
        var change = 0.0, seconds = 0.0, previous: Int?
        for i in 0..<count where batteryPercent[i] != nil {
            defer { previous = i }
            guard let p = previous, i - p <= gap, onAC[p] == charging, onAC[i] == charging,
                  (p...i).allSatisfy({ onAC[$0] != !charging }) else { continue }
            // The battery's own current has the last word: a reading taken while charge was
            // flowing in is no evidence of how fast the battery drains, nor one taken while it
            // was flowing out of how fast it charges.
            let wrongWay = { (amps: Double?) in charging ? (amps ?? 0) < 0 : (amps ?? 0) > 0 }
            if wrongWay(batteryCurrent[p]) || wrongWay(batteryCurrent[i]) { continue }
            // The charge in mAh is finer than the whole percent the menu bar shows.
            if let a = batteryCharge[p], let b = batteryCharge[i], let full = batteryFull[i], full > 0 {
                change += (b - a) / full * 100
            } else if let a = batteryPercent[p], let b = batteryPercent[i] {
                change += b - a
            }
            // The readings' own times where known: columns are too coarse a clock for a short run.
            if batteryTime.indices.contains(i), let from = batteryTime[p], let to = batteryTime[i] {
                seconds += to - from
            } else {
                seconds += Double(i - p) * bucket
            }
        }
        if !charging { change = -change }
        guard seconds >= minimum, change > 0 else { return nil }
        return change / seconds * 3600
    }

    /// The latest charge in the series, in percent of a full charge: from the charge in mAh
    /// where there is one, which is what the rates are measured in, or else the displayed percent.
    public var batteryLevel: Double? {
        if let i = batteryCharge.lastIndex(where: { $0 != nil }), let charge = batteryCharge[i], let full = batteryFull[i], full > 0 {
            return charge / full * 100
        }
        return batteryPercent.compactMap { $0 }.last
    }

    /// Whether the Mac was on the charger at the last reading in the series.
    public var endsOnAC: Bool? { onAC.last { $0 != nil } ?? nil }

    /// How long from the latest charge in the series, in seconds, until the battery is full at
    /// the rate it charged in the series. (How long a charge lasts is `BatteryForecast`'s to say.)
    public var chargeRemaining: Double? {
        guard let rate = batteryRate(charging: true), let percent = batteryLevel else { return nil }
        return max(0, 100 - percent) / rate * 3600
    }
}
