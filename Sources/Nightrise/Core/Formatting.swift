import Foundation

extension AwakeController {
    /// Short clock time in the user's locale, e.g. "6:15 PM" or "18:15".
    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return f
    }()
}

extension TimeInterval {
    /// Countdown with seconds for the panel: "1:05:09" or "4:09".
    var countdownString: String {
        let total = Int(rounded(.up))
        let h = total / 3600, m = (total % 3600) / 60, s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    /// Compact form for the menu bar: "2h 05m", "42m", "<1m". Minutes round *up*, so the number
    /// shown is never less than what's left (4m 10s reads "5m"), matching the color thresholds.
    var compactString: String {
        guard self >= 60 else { return "<1m" }
        let minutes = Int((self / 60).rounded(.up))
        let h = minutes / 60, m = minutes % 60
        return h > 0 ? String(format: "%dh %02dm", h, m) : "\(m)m"
    }
}

extension Int {
    /// A minute count as "45m", "2h" or "1h 30m".
    var minutesString: String {
        let h = self / 60, m = self % 60
        if h == 0 { return "\(m)m" }
        return m == 0 ? "\(h)h" : "\(h)h \(m)m"
    }
}
