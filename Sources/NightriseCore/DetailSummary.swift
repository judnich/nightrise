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
}
