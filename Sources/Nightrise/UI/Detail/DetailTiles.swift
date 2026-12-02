import SwiftUI
import NightriseCore

/// The range in view at a glance: one tile per subject, each with a headline figure. The
/// arithmetic behind the figures is in `DetailSummary.swift`.
struct DetailTiles: View {
    let series: DetailSeries
    /// The battery outlook as of the end of the range.
    let forecast: BatteryForecast.Outlook?
    /// Whether the Mac is on the charger right now, when the range runs up to the present.
    let liveOnAC: Bool?

    /// Whether the range ends on the charger: as of this moment when it ends now, which the
    /// readings in the journal are a few seconds behind.
    private var onAC: Bool? { liveOnAC ?? series.endsOnAC }

    var body: some View {
        let s = series
        let cpu = (0..<s.count).map { s.cpu($0) }
        HStack(spacing: 10) {
            tile("CPU average", "cpu", PlotColor.cpu, DetailFormat.percent(s.average(of: cpu)), [
                ("Peak", DetailFormat.percent(cpu.compactMap { $0 }.max())),
                ("System", share(s.cpuSystem, of: cpu)),
            ])
            tile("Memory in use", "memorychip", PlotColor.memApp, DetailFormat.memory(latestUsed), [
                ("Swap", DetailFormat.memory(s.swapUsed.compactMap { $0 }.last)),
                ("Pressure", pressureText),
            ])
            tile("Downloaded", "arrow.up.arrow.down", PlotColor.netDown, DetailFormat.bytes(s.bytes(at: s.netIn)), [
                ("Uploaded", DetailFormat.bytes(s.bytes(at: s.netOut))),
                ("Peak", DetailFormat.rate(s.netIn.compactMap { $0 }.max())),
            ])
            tile("Power average", "bolt", PlotColor.thermal[1], DetailFormat.watts(s.average(of: s.systemLoad)), [
                ("Peak", DetailFormat.watts(s.systemLoad.compactMap { $0 }.max())),
                ("Energy", energy),
            ])
            tile("Battery", "battery.75percent", PlotColor.charger, batteryLevels, [
                ("Health", health),
                (onAC == true ? "Charged ETA" : "Dead ETA", timeLeft),
            ])
            .help(batteryHelp)
            tile("Kept awake", "cup.and.saucer", PlotColor.session, DetailFormat.duration(s.seconds(on: s.session)), [
                ("Asleep", DetailFormat.duration(s.sleeps.reduce(0) { $0 + $1.end - $1.start })),
                ("Lid closed", DetailFormat.duration(s.seconds(on: s.lidClosed))),
            ])
        }
    }

    private func tile(_ title: String, _ symbol: String, _ color: Color, _ figure: String, note: String? = nil, _ rows: [(String, String)]) -> some View {
        HStack(alignment: .center, spacing: 0) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Image(systemName: symbol).font(.system(size: 8.5, weight: .semibold)).foregroundStyle(color)
                    Text(title.uppercased()).font(.system(size: 8, weight: .semibold)).tracking(0.3).foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.75)
                }
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(figure).font(.system(size: 18, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                    if let note { Text(note).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 3) {
                ForEach(rows, id: \.0) { row in
                    HStack(spacing: 5) {
                        Text(row.0).font(.system(size: 10.5)).foregroundStyle(.secondary)
                        Text(row.1).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    }
                    .lineLimit(1)
                    .fixedSize()
                }
            }
        }
        .padding(.leading, 13)
        .padding(.trailing, 11)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 46, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.045)))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(color.opacity(0.9)).frame(width: 3).padding(.vertical, 8)
        }
    }

    private func share(_ part: [Double?], of whole: [Double?]) -> String {
        guard let p = series.average(of: part), let w = series.average(of: whole), w > 0 else { return "–" }
        return DetailFormat.percent(p / w * 100)
    }
    private func wholePercent(_ value: Double?) -> String { value.map { String(format: "%.0f%%", $0) } ?? "–" }
    private var latestUsed: Double? {
        guard let i = series.memWired.lastIndex(where: { $0 != nil }) else { return nil }
        return (series.memWired[i] ?? 0) + (series.memApp[i] ?? 0) + (series.memCompressed[i] ?? 0)
    }
    private var pressureText: String {
        switch series.pressure.compactMap({ $0 }).max() {
        case nil: return "–"
        case 4: return "Critical"
        case 2: return "Warning"
        default: return "Normal"
        }
    }
    private var energy: String {
        guard let wh = series.energy else { return "–" }
        return wh >= 9.95 ? String(format: "≈ %.0f Wh", wh) : String(format: "≈ %.1f Wh", wh)
    }
    /// The charge at the start and end of the range, or just the one when it didn't move.
    private var batteryLevels: String {
        let v = series.batteryPercent.compactMap { $0 }
        guard let first = v.first, let last = v.last else { return "–" }
        return first.rounded() == last.rounded() ? wholePercent(last) : "\(wholePercent(first)) → \(wholePercent(last))"
    }
    /// How long until the battery is full, at the rate it charged in this range, or until the
    /// Mac hibernates, at the rate the forecast expects.
    private var timeLeft: String {
        let seconds: Double?
        if onAC == true {
            seconds = series.chargeRemaining
        } else if let forecast, let level = series.batteryLevel ?? forecast.level {
            seconds = max(0, level - BatteryForecast.floor) / forecast.drain * 3600
        } else {
            seconds = nil
        }
        return seconds.map { "≈ \(DetailFormat.duration($0))" } ?? "–"
    }
    private var batteryHelp: String {
        if onAC == true {
            guard let rate = series.batteryRate(charging: true) else { return "" }
            return String(format: "Charging %.1f%% an hour on the charger in this range. The estimate is the time until the battery is full at that rate.", rate)
        }
        guard let forecast else { return "" }
        var text = String(format: "Expecting about %@ (%.1f%% an hour), based on recent use. The estimate is the time until the Mac hibernates at that rate.",
                          DetailFormat.watts(forecast.watts), forecast.drain)
        if let measured = series.batteryRate(charging: false) { text += String(format: " On battery in this range it drained %.1f%% an hour.", measured) }
        return text
    }
    private var health: String {
        guard let full = series.batteryFull.compactMap({ $0 }).last, let design = series.batteryDesign, design > 0 else { return "–" }
        return wholePercent(full / design * 100)
    }
}
