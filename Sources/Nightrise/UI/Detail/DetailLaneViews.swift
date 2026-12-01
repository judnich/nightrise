import SwiftUI
import NightriseCore

struct DetailLaneRow: View {
    let lane: DetailLane
    @ObservedObject var model: DetailModel
    let pointer: DetailPointer
    let height: CGFloat

    var body: some View {
        let folded = model.collapsed.contains(lane)
        HStack(alignment: .top, spacing: 0) {
            DetailLaneHeader(lane: lane, model: model, shown: pointer.readout, folded: folded)
                .frame(width: DetailMetrics.headerWidth, height: height, alignment: .topLeading)
            if folded {
                RoundedRectangle(cornerRadius: 5).fill(PlotColor.laneBackground).frame(height: height)
            } else {
                DetailLanePlot(lane: lane, model: model, motion: model.motion, height: height)
            }
        }
    }
}

/// A lane's plot. It is drawn once into an image for everything that is loaded, wider than the
/// lane, and then only slid sideways (and stretched, during a zoom) to show the part in view.
/// Sliding an image costs almost nothing per frame, where a SwiftUI Canvas draws itself again
/// whenever it is moved. The scale labels are drawn apart so they stay put.
struct DetailLanePlot: View {
    let lane: DetailLane
    let model: DetailModel
    @ObservedObject var motion: DetailMotion
    let height: CGFloat

    var body: some View {
        GeometryReader { geo in
            let place = model.placement(width: geo.size.width)
            ZStack(alignment: .topLeading) {
                if let drawn = model.images[lane] {
                    Image(decorative: drawn.image, scale: drawn.scale)
                        .resizable()
                        .frame(width: place.natural, height: height)
                        .scaleEffect(x: place.scale, y: 1, anchor: .topLeading)
                        .offset(x: place.offset)
                }
                DetailLaneLabels(lane: lane, read: model.current, revision: model.revision)
                    .equatable()
                    .frame(width: geo.size.width, height: height)
            }
            .frame(width: geo.size.width, height: height, alignment: .topLeading)
            .background(lane == .state ? Color.clear : PlotColor.laneBackground)
            .clipShape(RoundedRectangle(cornerRadius: 5))
        }
        .frame(height: height)
    }
}

/// A lane's scale labels and notes. Equal while the drawing is the same one.
struct DetailLaneLabels: View, Equatable {
    let lane: DetailLane
    let read: DetailRead
    let revision: Int

    nonisolated static func == (a: DetailLaneLabels, b: DetailLaneLabels) -> Bool {
        a.lane == b.lane && a.revision == b.revision
    }

    var body: some View {
        Canvas { context, size in
            DetailPainter(series: read.series, size: size, focus: read.focus).drawLabels(lane, in: context)
        }
    }
}

/// A lane's title and its readout: the values at the moment under the pointer, or the latest.
struct DetailLaneHeader: View {
    let lane: DetailLane
    @ObservedObject var model: DetailModel
    @ObservedObject var shown: DetailReadout
    let folded: Bool

    /// The moment under the pointer.
    private var time: Double? { shown.fraction.map(model.time(at:)) }
    /// Under the pointer the values come straight from what is loaded; otherwise the latest
    /// in view.
    private var source: DetailSeries { time != nil ? model.loaded : model.series }
    private var column: Int? {
        if let time { return model.loaded.column(at: time) }
        return model.series.recorded.lastIndex(of: true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: lane == .state ? 0 : 4) {
            Button { model.toggle(lane) } label: {
                Hovering { hovering in
                    HStack(spacing: 6) {
                        Image(systemName: lane.symbol)
                            .font(.system(size: 11, weight: .medium))
                            .rotationEffect(.degrees(lane == .battery || lane == .memory ? -90 : 0))
                            .frame(width: 16)
                            .foregroundStyle(.secondary)
                        Text(lane.title).font(.system(size: 13, weight: .semibold))
                        Image(systemName: folded ? "chevron.right" : "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                            .opacity(hovering || folded ? 1 : 0)
                        if folded { Spacer(minLength: 4); Text(headline).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1) }
                        Spacer(minLength: 0)
                    }
                    .frame(height: lane == .state && !folded ? DetailMetrics.stateRowPitch : 18)
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .help(folded ? "Show \(lane.title)" : "Hide \(lane.title)")
            if !folded {
                if lane == .state {
                    // One label per strip, level with it; the strips start a row below the title.
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(stateReadout, id: \.row) { row in
                            HStack(spacing: 6) {
                                Text(row.row.title).foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                Text(row.value).foregroundStyle(row.color)
                            }
                            .font(.system(size: 10.5))
                            .frame(height: DetailMetrics.stateRowPitch)
                        }
                    }
                    .padding(.leading, 22)
                } else {
                    let rows = readout
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(spacing: 6) {
                                swatch(row.color, dotted: row.dotted)
                                Text(row.name).foregroundStyle(.secondary).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(row.value).monospacedDigit().lineLimit(1)
                            }
                            .font(.system(size: 11))
                        }
                    }
                    .padding(.leading, 22)
                }
            }
        }
        .padding(.trailing, 14)
    }

    private func swatch(_ color: Color?, dotted: Bool) -> some View {
        Group {
            if let color {
                if dotted {
                    HStack(spacing: 2) { ForEach(0..<3, id: \.self) { _ in Circle().fill(color).frame(width: 2, height: 2) } }
                } else {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 7)
                }
            } else {
                Color.clear
            }
        }
        .frame(width: 10, height: 8)
    }

    private struct Row { var color: Color?; var name: String; var value: String; var dotted = false }

    /// One line for a folded lane.
    private var headline: String {
        let s = source
        guard let i = column else { return "" }
        switch lane {
        case .cpu: return DetailFormat.percent(s.cpu(i))
        case .cores: return s.cores[i].flatMap { $0.max() }.map { "busiest \(DetailFormat.percent($0))" } ?? ""
        case .memory: return DetailFormat.memory(s.memWired[i].map { $0 + (s.memApp[i] ?? 0) + (s.memCompressed[i] ?? 0) })
        case .memoryActivity: return "in \(DetailFormat.rate(s.pageIns[i]))"
        case .network: return "↓ \(DetailFormat.rate(s.netIn[i]))  ↑ \(DetailFormat.rate(s.netOut[i]))"
        case .power: return DetailFormat.watts(slow(s.systemLoad, i))
        case .battery: return DetailFormat.percent(slow(s.batteryPercent, i))
        case .load: return slow(s.load1, i).map { String(format: "%.2f", $0) } ?? ""
        case .state: return stateReadout.map(\.value).joined(separator: " · ")
        case .events: return "\(model.series.events.count) in view"
        }
    }

    /// The value at column `i` or the nearest reading before it, for values read only once a
    /// minute.
    private func slow(_ values: [Double?], _ i: Int) -> Double? {
        source.lastReading(in: values, at: i).flatMap { values[$0] }
    }

    private var readout: [Row] {
        let s = source
        guard let i = column else { return [] }
        func slow(_ values: [Double?]) -> Double? { self.slow(values, i) }
        switch lane {
        case .cpu:
            return [Row(color: Color.primary.opacity(0.8), name: "Total", value: DetailFormat.percent(s.cpu(i))),
                    Row(color: DetailColor.cpuUser, name: "User", value: DetailFormat.percent(s.cpuUser[i])),
                    Row(color: DetailColor.cpuSystem, name: "System", value: DetailFormat.percent(s.cpuSystem[i]))]
        case .cores:
            let cores = s.cores[i]
            var rows = SystemInfo.coreGroups.enumerated().map { index, group -> Row in
                let values = group.cores.compactMap { core in cores.flatMap { $0.indices.contains(core) ? $0[core] : nil } }
                return Row(color: PlotColor.cpuKind(index), name: "\(group.name) × \(group.cores.count)",
                           value: values.isEmpty ? "–" : DetailFormat.percent(values.reduce(0, +) / Double(values.count)))
            }
            if let cores, let top = cores.indices.max(by: { cores[$0] < cores[$1] }) {
                rows.append(Row(color: nil, name: "Busiest: core \(top)", value: DetailFormat.percent(cores[top])))
            }
            return rows
        case .memory:
            return [Row(color: PlotColor.memWired, name: "Wired", value: DetailFormat.memory(s.memWired[i])),
                    Row(color: PlotColor.memApp, name: "Apps", value: DetailFormat.memory(s.memApp[i])),
                    Row(color: PlotColor.memCompressed, name: "Compressed", value: DetailFormat.memory(s.memCompressed[i])),
                    Row(color: PlotColor.memCached, name: "Cached files", value: DetailFormat.memory(s.memCached[i])),
                    Row(color: PlotColor.swap, name: "Swap", value: DetailFormat.memory(slow(s.swapUsed)), dotted: true)]
        case .memoryActivity:
            func one(_ v: Double?) -> String { v == 0 ? "0" : DetailFormat.rate(v) }
            func pair(_ a: Double?, _ b: Double?) -> String { "\(one(a)) / \(one(b))" }
            return [Row(color: DetailColor.pagedIn, name: "Paged in / out", value: pair(s.pageIns[i], s.pageOuts[i])),
                    Row(color: DetailColor.compressed, name: "Expanded / compressed", value: pair(s.decompressions[i], s.compressions[i])),
                    Row(color: DetailColor.swapped, name: "Swap in / out", value: pair(s.swapIns[i], s.swapOuts[i]))]
        case .network:
            var rows = [Row(color: PlotColor.netDown, name: "Download", value: DetailFormat.rate(s.netIn[i])),
                        Row(color: PlotColor.netUp, name: "Upload", value: DetailFormat.rate(s.netOut[i]))]
            for name in s.interfaces.prefix(2) {
                let down = s.interfaceIn[name]?[i] ?? nil, up = s.interfaceOut[name]?[i] ?? nil
                rows.append(Row(color: nil, name: name, value: "↓ \(DetailFormat.rate(down))  ↑ \(DetailFormat.rate(up))"))
            }
            if let errors = s.netErrors[i], errors > 0 { rows.append(Row(color: PlotColor.swap, name: "Errors and drops", value: String(format: "%.1f/s", errors))) }
            return rows
        case .power:
            // Power is read once a minute; show the nearest earlier reading between them.
            let at = s.lastReading(in: s.systemLoad, at: i)
            let parts = at.flatMap { s.powerSources($0) }
            var rows = [Row(color: nil, name: "System draw", value: DetailFormat.watts(at.flatMap { s.systemLoad[$0] })),
                        Row(color: PlotColor.charger, name: "From adapter", value: DetailFormat.watts(parts?.adapter)),
                        Row(color: PlotColor.onBattery, name: "From battery", value: DetailFormat.watts(parts?.battery))]
            if let volts = slow(s.voltageIn), let amps = slow(s.currentIn), volts > 0 {
                rows.append(Row(color: nil, name: "Adapter input", value: String(format: "%.1f V · %.2f A", volts, amps)))
            }
            return rows
        case .battery:
            var rows = [Row(color: (s.onAC[i] ?? false) ? PlotColor.charger : PlotColor.onBattery, name: "Level", value: DetailFormat.percent(slow(s.batteryPercent)))]
            if let charge = slow(s.batteryCharge), let full = slow(s.batteryFull) {
                rows.append(Row(color: nil, name: "Charge", value: String(format: "%.0f of %.0f mAh", charge, full)))
            }
            if let volts = slow(s.batteryVoltage) {
                // The battery reports current as negative while it drains and positive while it
                // charges. Amps come first so that the sign leads the whole figure.
                let amps = slow(s.batteryCurrent).map { String(format: abs($0) < 0.005 ? "%.2f A · " : "%+.2f A · ", abs($0) < 0.005 ? 0 : $0) } ?? ""
                rows.append(Row(color: DetailColor.voltage(charging: (slow(s.batteryCurrent) ?? 0) > 0.05), name: "Amps · Volts", value: amps + String(format: "%.2f V", volts), dotted: true))
            }
            return rows
        case .load:
            func text(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "–" }
            return [Row(color: DetailColor.load, name: "1 / 5 / 15 min", value: "\(text(slow(s.load1))) / \(text(slow(s.load5))) / \(text(slow(s.load15)))")]
        case .events:
            guard let t = time else { return [Row(color: nil, name: "\(s.events.count) in view", value: "")] }
            // One row fits: the event nearest the pointer, and how many more are beside it.
            let reach = model.span / 120
            let near = s.events.filter { abs($0.ts - t) <= reach }
            guard let event = near.min(by: { abs($0.ts - t) < abs($1.ts - t) }) else { return [] }
            let detail = (event.kind == "lid" || event.kind == "power-source" || event.kind == "session-stop") ? (event.detail ?? "") : ""
            return [Row(color: DetailColor.event(event.kind), name: "\(DetailFormat.clock(event.ts)) \(DetailColor.eventName(event.kind))",
                        value: near.count > 1 ? [detail, "+\(near.count - 1)"].filter { !$0.isEmpty }.joined(separator: " · ") : detail)]
        case .state:
            return []
        }
    }

    /// What each strip shows, in the order they are drawn. A strip with nothing recorded shows
    /// a dash, as its hatching does in the plot.
    private var stateReadout: [(row: DetailStateRow, value: String, color: Color)] {
        let s = source
        let quiet = Color.primary.opacity(0.45)
        let held = column.flatMap { s.recorded.indices.contains($0) ? s.heldColumns()[$0] : nil }
        let asleep = time.map { t in s.sleeps.contains { t >= $0.start && t <= $0.end } } ?? false
        return DetailStateRow.allCases.map { row in
            var shown: (String, Color)?
            switch row {
            case .powerSource:
                shown = held.flatMap { s.onAC[$0] }.map { $0 ? ("Charger", PlotColor.charger) : ("Battery", PlotColor.onBattery) }
            case .lid:
                shown = held.flatMap { s.lidClosed[$0] }.map { $0 ? ("Closed", quiet) : ("Open", PlotColor.lid) }
            case .stayAwake:
                shown = held.flatMap { s.session[$0] }.map { $0 ? ("On", PlotColor.session) : ("Off", quiet) }
            case .powerMode:
                if held != nil, asleep {
                    shown = ("Asleep", PlotColor.asleep)
                } else {
                    shown = held.flatMap { s.powerMode[$0] }.flatMap { mode in
                        mode == 0 ? ("Automatic", PlotColor.autoPower) : mode == 1 ? ("Low Power", PlotColor.lowPower)
                            : mode == 2 ? ("High Power", PlotColor.highPower) : nil
                    }
                }
            case .heat:
                shown = held.flatMap { s.thermal[$0] }.map { level in
                    let heat = min(max(level, 0), 3)
                    return (PlotColor.thermalNames[heat], PlotColor.thermal[heat])
                }
            }
            return (row, shown?.0 ?? "–", shown?.1 ?? quiet)
        }
    }
}
