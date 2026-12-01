import Foundation

/// Lenient parsers for typed Custom values.
enum InputParsing {
    /// Minutes from text like "90", "45m", "2h", "1.5h", "1h30", "1h 30m", "1:30". Plain numbers are minutes.
    static func minutes(from text: String) -> Int? {
        let s = text.lowercased().replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "hours", with: "h").replacingOccurrences(of: "hour", with: "h")
            .replacingOccurrences(of: "hrs", with: "h").replacingOccurrences(of: "hr", with: "h")
            .replacingOccurrences(of: "minutes", with: "m").replacingOccurrences(of: "mins", with: "m")
            .replacingOccurrences(of: "min", with: "m")
        guard !s.isEmpty else { return nil }

        if s.contains(":") {
            let parts = s.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]), h >= 0, (0..<60).contains(m) else { return nil }
            return valid(h * 60 + m)
        }
        if let hIdx = s.firstIndex(of: "h") {
            // Double also reads "inf", "nan" and numbers too large to convert to an Int.
            guard let h = Double(s[..<hIdx]), h.isFinite, (0...24).contains(h) else { return nil }
            var rest = String(s[s.index(after: hIdx)...])
            if rest.hasSuffix("m") { rest.removeLast() }
            let m = rest.isEmpty ? 0 : (Int(rest) ?? -1)
            guard m >= 0 else { return nil }
            return valid(Int((h * 60).rounded()) + m)
        }
        var digits = s
        if digits.hasSuffix("m") { digits.removeLast() }
        guard let m = Int(digits) else { return nil }
        return valid(m)
    }

    private static func valid(_ m: Int) -> Int? { (1...(24 * 60)).contains(m) ? m : nil }

    /// The next moment (within 24 h) matching text like "11", "11am", "3pm", "11:30", "11:30 pm",
    /// "23:15", "1130". Without am/pm, the sooner of the AM and PM readings wins.
    static func time(from text: String, after now: Date = Date(), calendar: Calendar = .current) -> Date? {
        var s = text.lowercased().replacingOccurrences(of: " ", with: "").replacingOccurrences(of: ".", with: "")
        var meridiem: String? = nil
        for suffix in ["am", "pm", "a", "p"] where s.hasSuffix(suffix) {
            meridiem = suffix.hasPrefix("a") ? "am" : "pm"
            s.removeLast(suffix.count)
            break
        }
        let hour: Int, minute: Int
        if s.contains(":") {
            let p = s.split(separator: ":", omittingEmptySubsequences: false)
            guard p.count == 2, let h = Int(p[0]), let m = Int(p[1]) else { return nil }
            hour = h; minute = m
        } else {
            guard !s.isEmpty, s.allSatisfy(\.isNumber), let n = Int(s) else { return nil }
            if s.count <= 2 { hour = n; minute = 0 } else { hour = n / 100; minute = n % 100 }
        }
        guard (0...59).contains(minute) else { return nil }

        let hours: [Int]
        if let meridiem {
            guard (1...12).contains(hour) else { return nil }
            hours = [meridiem == "am" ? hour % 12 : hour % 12 + 12]
        } else {
            guard (0...23).contains(hour) else { return nil }
            hours = hour >= 1 && hour <= 12 ? [hour % 12, hour % 12 + 12] : [hour]
        }
        return hours
            .compactMap { calendar.nextDate(after: now, matching: DateComponents(hour: $0, minute: minute), matchingPolicy: .nextTime) }
            .min()
    }
}
