import SwiftUI

enum DetailFormat {
    static func percent(_ v: Double?) -> String { v.map { String(format: $0 < 9.95 && $0 > 0 ? "%.1f%%" : "%.0f%%", $0) } ?? "–" }

    /// Bytes in binary units, as memory is counted: "21.4 GB".
    static func memory(_ bytes: Double?) -> String {
        guard let bytes else { return "–" }
        let gb = bytes / 1_073_741_824
        if gb >= 0.995 { return String(format: gb >= 99.5 ? "%.0f GB" : "%.1f GB", gb) }
        return String(format: "%.0f MB", bytes / 1_048_576)
    }

    /// Bytes in decimal units, as traffic is counted: "1.2 GB".
    static func bytes(_ v: Double?) -> String {
        guard let v else { return "–" }
        for (unit, size) in [("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3)] where v >= size {
            let scaled = v / size
            return String(format: scaled >= 99.5 ? "%.0f %@" : "%.1f %@", scaled, unit)
        }
        return String(format: "%.0f B", v)
    }

    static func rate(_ v: Double?) -> String { v == nil ? "–" : bytes(v) + "/s" }
    static func watts(_ v: Double?) -> String { v.map { String(format: abs($0) >= 9.95 ? "%.0f W" : "%.1f W", $0) } ?? "–" }

    static func duration(_ seconds: Double) -> String {
        let minutes = Int((seconds / 60).rounded())
        if minutes < 1 { return "\(Int(seconds.rounded()))s" }
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 48 { return minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m" }
        return String(format: "%.1f days", seconds / 86400)
    }

    private static let time: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f }()
    private static let timeSeconds: DateFormatter = { let f = DateFormatter(); f.timeStyle = .medium; f.dateStyle = .none; return f }()
    private static let day: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEE MMM d"); return f }()
    private static let shortDay: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMM d"); return f }()

    static func clock(_ t: Double, seconds: Bool = false) -> String {
        (seconds ? timeSeconds : time).string(from: Date(timeIntervalSince1970: t))
    }
    static func date(_ t: Double) -> String { shortDay.string(from: Date(timeIntervalSince1970: t)) }

    /// A moment, with the day unless it is today.
    static func moment(_ t: Double, seconds: Bool) -> String {
        let date = Date(timeIntervalSince1970: t)
        return Calendar.current.isDateInToday(date) ? clock(t, seconds: seconds) : "\(day.string(from: date)), \(clock(t, seconds: seconds))"
    }

    static func range(_ a: Double, _ b: Double) -> String {
        let da = Date(timeIntervalSince1970: a), db = Date(timeIntervalSince1970: b)
        let calendar = Calendar.current
        if calendar.isDate(da, inSameDayAs: db) {
            return (calendar.isDateInToday(da) ? "Today" : day.string(from: da)) + ", \(clock(a)) – \(clock(b))"
        }
        return "\(day.string(from: da)), \(clock(a)) – \(day.string(from: db)), \(clock(b))"
    }
}

enum DetailColor {
    /// The window behind the lanes: the system's window color in light mode, and a darker
    /// gray than the system's in dark mode, where the plots read better against near-black.
    static let background = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(white: 0.07, alpha: 1) : .windowBackgroundColor
    })
    static let cpuUser = PlotColor.cpu
    static let cpuSystem = Color(red: 0.95, green: 0.52, blue: 0.38)
    static let pagedIn = Color(red: 0.30, green: 0.74, blue: 0.72)
    static let compressed = Color(red: 0.62, green: 0.50, blue: 0.92)
    static let swapped = PlotColor.swap
    static let adapter = Color(red: 0.42, green: 0.80, blue: 0.48)
    static let voltage = Color(red: 0.56, green: 0.80, blue: 1.0)
    /// The voltage line while the battery is taking charge: a light version of the charger's green.
    static let voltageCharging = Color(red: 0.66, green: 0.96, blue: 0.70)
    static func voltage(charging: Bool) -> Color { charging ? voltageCharging : voltage }
    static let load = Color(red: 0.72, green: 0.62, blue: 0.95)
    static let grid = Color.primary.opacity(0.07)
    static let label = Color.primary.opacity(0.42)

    static func event(_ kind: String) -> Color {
        switch kind {
        case "session-start", "session-stop", "session-extend": return Color(red: 0.74, green: 0.50, blue: 0.80)
        case "sleep", "wake": return Color.primary.opacity(0.55)
        case "lid": return Color.primary.opacity(0.8)
        case "power-source", "power-adapter": return adapter
        case "thermal-state": return PlotColor.thermal[2]
        case "relinquish", "restore-failed": return PlotColor.swap
        default: return Color.primary.opacity(0.35)
        }
    }

    static func eventName(_ kind: String) -> String {
        switch kind {
        case "session-start": return "Stay Awake on"
        case "session-stop": return "Stay Awake off"
        case "session-extend": return "Session extended"
        case "sleep": return "Went to sleep"
        case "wake": return "Woke"
        case "lid": return "Lid"
        case "power-source": return "Power source"
        case "power-adapter": return "Adapter connected"
        case "thermal-state": return "Heat level changed"
        case "relinquish": return "Setting changed elsewhere"
        case "restore-failed": return "Couldn't restore a setting"
        case "launch": return "Nightrise opened"
        case "quit": return "Nightrise quit"
        default: return kind
        }
    }
}
