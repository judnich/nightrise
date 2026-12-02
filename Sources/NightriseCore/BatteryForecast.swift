import Foundation

/// A guess at how fast the battery will run down, from how much power the Mac has been drawing.
///
/// What a Mac draws depends far more on what it is doing than on what it is running on, so the
/// forecast is an average of every power reading in the journal, each weighted by how well it
/// stands for the time ahead: readings from a Stay Awake session count most, since that is the
/// work a session does, and on battery more than on the charger; and the newer a reading, the
/// more it counts. Readings exist only while the Mac was awake and Nightrise was recording, so
/// sleep and gaps add nothing.
public enum BatteryForecast {
    public struct Reading {
        /// Seconds before now.
        public var age: Double
        public var watts: Double
        /// Whether a Stay Awake session was running.
        public var session: Bool
        public var onAC: Bool?

        public init(age: Double, watts: Double, session: Bool, onAC: Bool?) {
            self.age = age; self.watts = watts; self.session = session; self.onAC = onAC
        }
    }

    /// The age at which a reading counts a quarter as much as a new one. The falloff is gentle
    /// after that: a sixteenth at three times this age, where a halving every so often would
    /// have all but forgotten it. Of the shapes tried against a real journal, this one best
    /// predicted the hours that followed.
    public static let recencyScale: Double = 2 * 3600

    public static func weight(of reading: Reading) -> Double {
        let battery = reading.onAC == false
        let tier = reading.session ? (battery ? 1 : 0.5) : (battery ? 0.25 : 0.1)
        let recency = 1 / (1 + max(0, reading.age) / recencyScale)
        return tier * recency * recency
    }

    /// Fewer readings than this (they are a minute apart) is nothing to go by.
    public static let minimumReadings = 5

    /// The weighted average draw in watts.
    public static func watts(from readings: [Reading]) -> Double? {
        // The telemetry reports a negative draw for a moment when the charger comes off.
        let readings = readings.filter { $0.watts > 0 }
        guard readings.count >= minimumReadings else { return nil }
        var sum = 0.0, total = 0.0
        for reading in readings {
            let w = weight(of: reading)
            sum += w * reading.watts; total += w
        }
        return total > 0 ? sum / total : nil
    }

    /// A battery's average voltage over a discharge, which is what turns its charge into
    /// energy. It is below what a well-charged battery reads: about 11.5 V for the three cells
    /// in series that Mac notebooks use.
    public static let nominalVolts = 11.5

    public struct Outlook: Equatable {
        /// The draw expected, in watts.
        public var watts: Double
        /// The same as percent of a full charge per hour.
        public var drain: Double
        /// The charge now, in percent of a full charge.
        public var level: Double?
    }

    /// The most readings looked at: about two days awake. Older ones would hardly count.
    static let maxReadings = 3000

    /// The charge at which macOS puts a Mac on battery into hibernation, in displayed percent.
    public static let floor = 0.0

    /// The outlook as of `now`, from everything the journal held by then. Nil on a Mac with no
    /// battery, or with too few readings.
    public static func outlook(journal: Journal, now: Double) -> Outlook? {
        let readings = journal.select("""
            SELECT p.ts, p.system_load, s.session IS NOT NULL, s.on_ac FROM power p LEFT JOIN samples s ON s.ts = p.ts
            WHERE p.system_load > 0 AND p.ts <= ?1 ORDER BY p.id DESC LIMIT \(maxReadings)
            """, [.real(now)]).compactMap { r -> Reading? in
            guard let ts = r[0].double, let milliwatts = r[1].double else { return nil }
            return Reading(age: now - ts, watts: milliwatts / 1000, session: (r[2].int ?? 0) != 0, onAC: r[3].int.map { $0 != 0 })
        }
        guard let watts = watts(from: readings),
              let battery = journal.select("SELECT raw_current_capacity, raw_max_capacity, voltage, percent FROM battery WHERE ts <= ?1 ORDER BY id DESC LIMIT 1", [.real(now)]).first,
              let full = battery[1].double, let millivolts = battery[2].double, full > 0, millivolts > 0 else { return nil }
        let wattHours = full / 1000 * min(millivolts / 1000, nominalVolts)
        return Outlook(watts: watts, drain: watts / wattHours * 100, level: battery[0].double.map { $0 / full * 100 } ?? battery[3].double)
    }
}
