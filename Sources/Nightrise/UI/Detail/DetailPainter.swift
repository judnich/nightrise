import AppKit
import SwiftUI
import NightriseCore

/// Draws one lane in two parts: the plot, which goes into an image that slides with the view,
/// and the legend over it (scale labels and notes), which stays put. Both take the lane's
/// vertical scale from `legend(for:)`. Every lane shares the same mapping from time to x.
struct DetailPainter {
    let series: DetailSeries
    let size: CGSize
    /// The columns the vertical scales are taken from: the ones in view when this was read,
    /// so that a spike outside the view doesn't flatten what is in it.
    var focus: Range<Int>

    /// The text over a lane's plot, and the vertical scale that the text and the plot share.
    private struct Legend {
        /// The value at the top of the plot, for the lanes that fit their scale to the data.
        var scale = 0.0
        /// Horizontal guides: the plot draws the lines and the legend their values.
        var guides: [(y: CGFloat, label: String)] = []
        var marks: [Mark] = []
        /// Shown in place of a plot that has nothing to draw.
        var note: String?
    }

    private struct Mark {
        var text: Text
        var at: CGPoint
        var anchor = UnitPoint.leading
        /// A halo in the background's color keeps a name readable over busy cells.
        var halo = false
    }

    private var s: DetailSeries { series }
    private var w: CGFloat { size.width }
    private var h: CGFloat { size.height }
    private func x(_ t: Double) -> CGFloat { CGFloat((t - s.start) / max(s.span, 1)) * w }
    /// The left and right edges of column `i`.
    private func edges(_ i: Int) -> (CGFloat, CGFloat) {
        (x(Double(s.firstBucket + i) * s.bucket), x(Double(s.firstBucket + i + 1) * s.bucket))
    }
    private func mid(_ i: Int) -> CGFloat { x(s.time(i)) }
    /// How many columns without a value a line or an area carries on across, so that
    /// once-a-minute readings still join up in a fine-grained view.
    private var gap: Int { max(2, s.reach) }

    /// Draws the lane's plot.
    func draw(_ lane: DetailLane, in context: inout GraphicsContext) {
        for sleep in s.sleeps where lane != .state && lane != .events {
            context.fill(Path(CGRect(x: x(sleep.start), y: 0, width: max(1, x(sleep.end) - x(sleep.start)), height: h)),
                         with: .color(Color.primary.opacity(0.06)))
        }
        guard s.count > 0 else { return }
        let legend = legend(for: lane)
        guard legend.note == nil else { return }
        for guide in legend.guides {
            var rule = Path()
            rule.move(to: CGPoint(x: 0, y: guide.y))
            rule.addLine(to: CGPoint(x: w, y: guide.y))
            context.stroke(rule, with: .color(DetailColor.grid), lineWidth: 0.5)
        }
        switch lane {
        case .cpu: drawCPU(&context, scale: legend.scale)
        case .cores: drawCores(&context)
        case .memory: drawMemory(&context, scale: legend.scale)
        case .memoryActivity: drawMemoryActivity(&context, scale: legend.scale)
        case .network: drawNetwork(&context, scale: legend.scale)
        case .power: drawPower(&context, scale: legend.scale)
        case .battery: drawBattery(&context)
        case .load: drawLoad(&context, scale: legend.scale)
        case .state: drawState(&context)
        case .events: drawEvents(&context)
        }
    }

    /// Draws the lane's scale labels and notes. The plot itself is in the lane's image.
    func drawLabels(_ lane: DetailLane, in context: GraphicsContext) {
        guard s.count > 0 else { return }
        let legend = legend(for: lane)
        if let note = legend.note {
            context.draw(Text(note).font(.system(size: 11)).foregroundColor(.secondary), at: CGPoint(x: w / 2, y: h / 2))
            return
        }
        for guide in legend.guides {
            context.draw(Text(guide.label).font(.system(size: 9)).foregroundColor(DetailColor.label),
                         at: CGPoint(x: w - 5, y: guide.y + 7), anchor: .trailing)
        }
        for mark in legend.marks {
            if mark.halo {
                var haloed = context
                haloed.addFilter(.shadow(color: DetailColor.background, radius: 1.5))
                for _ in 0..<3 { haloed.draw(mark.text, at: mark.at, anchor: mark.anchor) }
            } else {
                context.draw(mark.text, at: mark.at, anchor: mark.anchor)
            }
        }
    }

    private func legend(for lane: DetailLane) -> Legend {
        switch lane {
        case .cpu: return cpuLegend
        case .cores: return coresLegend
        case .memory: return memoryLegend
        case .memoryActivity: return memoryActivityLegend
        case .network: return networkLegend
        case .power: return powerLegend
        case .battery: return batteryLegend
        case .load: return loadLegend
        case .state, .events: return Legend()
        }
    }

    // MARK: Building blocks

    /// A round figure at or above `value`: 1, 2 or 5 times a power of ten.
    private func ceiling(_ value: Double, least: Double) -> Double {
        let v = max(value, least)
        let magnitude = pow(10, floor(log10(v)))
        for step in [1.0, 2, 5, 10] where step * magnitude >= v { return step * magnitude }
        return 10 * magnitude
    }

    /// Stacked areas growing from `baseline` by up to `reach` points (negative reach hangs
    /// downward). Each layer's value is on the scale 0...`scale`.
    private func stack(_ context: inout GraphicsContext, layers: [(color: Color, value: (Int) -> Double?)],
                       scale: Double, baseline: CGFloat, reach: CGFloat) {
        guard let first = layers.first, scale > 0 else { return }
        // The columns with a reading, in stretches unbroken by more than the usual gap. A
        // column a late reading skipped is drawn straight across.
        let gap = self.gap
        var groups: [[Int]] = []
        for i in 0..<s.count where first.value(i) != nil {
            if let last = groups.last?.last, i - last <= gap { groups[groups.count - 1].append(i) } else { groups.append([i]) }
        }
        for run in groups {
            var base = [Double](repeating: 0, count: run.count)
            let left = edges(run[0]).0, right = edges(run[run.count - 1]).1
            func y(_ v: Double) -> CGFloat { baseline - CGFloat(min(max(v / scale, 0), 1)) * reach }
            for layer in layers {
                let top = run.enumerated().map { offset, i in base[offset] + (layer.value(i) ?? 0) }
                var area = Path()
                area.move(to: CGPoint(x: left, y: y(base[0])))
                area.addLine(to: CGPoint(x: left, y: y(top[0])))
                for (offset, i) in run.enumerated() { area.addLine(to: CGPoint(x: mid(i), y: y(top[offset]))) }
                area.addLine(to: CGPoint(x: right, y: y(top[run.count - 1])))
                area.addLine(to: CGPoint(x: right, y: y(base[run.count - 1])))
                for (offset, i) in run.enumerated().reversed() { area.addLine(to: CGPoint(x: mid(i), y: y(base[offset]))) }
                area.closeSubpath()
                context.fill(area, with: .color(layer.color))
                base = top
            }
        }
    }

    /// A line through the columns that have a value, broken where more than `gap` columns in a
    /// row have none.
    private func line(_ context: inout GraphicsContext, _ value: (Int) -> Double?, low: Double, high: Double,
                      top: CGFloat, bottom: CGFloat, color: Color, width: CGFloat = 1.2, dash: [CGFloat] = []) {
        line(&context, value, low: low, high: high, top: top, bottom: bottom, color: { _ in color }, width: width, dash: dash)
    }

    /// The same line with each stretch in the color `color` gives for the reading it ends at.
    private func line(_ context: inout GraphicsContext, _ value: (Int) -> Double?, low: Double, high: Double,
                      top: CGFloat, bottom: CGFloat, color: (Int) -> Color, width: CGFloat = 1.2, dash: [CGFloat] = []) {
        guard high > low else { return }
        let gap = self.gap
        var stretches: [(color: Color, path: Path)] = []
        var last: (i: Int, point: CGPoint)?
        for i in 0..<s.count {
            guard let v = value(i) else { continue }
            let point = CGPoint(x: mid(i), y: bottom - CGFloat(min(max((v - low) / (high - low), 0), 1)) * (bottom - top))
            let shade = color(i)
            if let last, i - last.i <= gap {
                if stretches.last?.color != shade {
                    var path = Path()
                    path.move(to: last.point)
                    stretches.append((shade, path))
                }
                stretches[stretches.count - 1].path.addLine(to: point)
            } else {
                var path = Path()
                path.move(to: point)
                stretches.append((shade, path))
            }
            last = (i, point)
        }
        for stretch in stretches {
            context.stroke(stretch.path, with: .color(stretch.color), style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round, dash: dash))
        }
    }

    /// A faint line along the middle, for the lanes that draw above and below it.
    private func centerLine(_ context: inout GraphicsContext) {
        var middle = Path()
        middle.move(to: CGPoint(x: 0, y: h / 2)); middle.addLine(to: CGPoint(x: w, y: h / 2))
        context.stroke(middle, with: .color(Color.primary.opacity(0.12)), lineWidth: 0.5)
    }

    // MARK: CPU

    private var cpuLegend: Legend {
        let peak = focus.compactMap { s.cpu($0) }.max() ?? 0
        guard peak > 0 else { return Legend(note: "No CPU readings in this range") }
        let scale: Double = peak > 50 ? 100 : peak > 25 ? 50 : 25
        let reach = h - 6
        return Legend(scale: scale, guides: [(h - reach, "\(Int(scale))%"), (h - reach / 2, "\(Int(scale / 2))%")])
    }

    private func drawCPU(_ context: inout GraphicsContext, scale: Double) {
        let reach = h - 6
        stack(&context, layers: [(DetailColor.cpuUser.opacity(0.75), { s.cpuUser[$0] }), (DetailColor.cpuSystem.opacity(0.85), { s.cpuSystem[$0] })],
              scale: scale, baseline: h, reach: reach)
        line(&context, { s.cpu($0) }, low: 0, high: scale, top: h - reach, bottom: h, color: Color.primary.opacity(0.75), width: 0.9)
    }

    /// The cores in the order their rows are drawn, grouped by kind, with the rows' height and
    /// the space between two kinds.
    private var coreRows: (order: [(core: Int, kind: Int)], height: CGFloat, gap: CGFloat) {
        let groups = SystemInfo.coreGroups
        let order = groups.enumerated().flatMap { kind, group in group.cores.map { (core: $0, kind: kind) } }
        let gap: CGFloat = groups.count > 1 ? 3 : 0
        return (order, (h - gap * CGFloat(groups.count - 1)) / CGFloat(max(order.count, 1)), gap)
    }

    private var coresLegend: Legend {
        let groups = SystemInfo.coreGroups
        let rows = coreRows
        guard !rows.order.isEmpty, s.cores.contains(where: { $0 != nil }) else { return Legend(note: "No per-core readings in this range") }
        // The kinds' names, at the left edge of their rows.
        var legend = Legend()
        var y: CGFloat = 0
        for (index, group) in groups.enumerated() where groups.count > 1 {
            legend.marks.append(Mark(text: Text(group.name).font(.system(size: 9.5, weight: .semibold)).foregroundColor(Color.primary.opacity(0.9)),
                                     at: CGPoint(x: 5, y: y + 7), halo: true))
            y += rows.height * CGFloat(group.cores.count) + (index < groups.count - 1 ? rows.gap : 0)
        }
        return legend
    }

    /// One row per core, grouped by kind: the brighter a cell, the busier that core was.
    private func drawCores(_ context: inout GraphicsContext) {
        let rows = coreRows
        let held = s.heldColumns()
        let levels = 24
        var shades = [[Path]](repeating: [Path](repeating: Path(), count: levels + 1), count: SystemInfo.coreGroups.count)
        var top: CGFloat = 0
        var kind = 0
        for entry in rows.order {
            if entry.kind != kind { top += rows.gap; kind = entry.kind }
            // Cells are gathered by shade and each shade is filled once, which avoids
            // thousands of separate fills.
            var start: (i: Int, shade: Int)?
            func close(_ through: Int) {
                guard let cell = start else { return }
                let left = edges(cell.i).0, right = edges(through).1
                shades[entry.kind][cell.shade].addRect(CGRect(x: left, y: top, width: right - left + 0.5, height: rows.height - 0.6))
                start = nil
            }
            for i in 0..<s.count {
                var shade = 0
                if let at = held[i], let cores = s.cores[at], cores.indices.contains(entry.core), cores[entry.core] > 0.4 {
                    shade = max(1, Int((pow(cores[entry.core] / 100, 0.55) * Double(levels)).rounded()))
                }
                if let cell = start, cell.shade == shade { continue }
                close(i - 1)
                if shade > 0 { start = (i, shade) }
            }
            close(s.count - 1)
            top += rows.height
        }
        for (kind, paths) in shades.enumerated() {
            for (shade, path) in paths.enumerated() where !path.isEmpty {
                context.fill(path, with: .color(PlotColor.cpuKind(kind).opacity(0.10 + 0.90 * Double(shade) / Double(levels))))
            }
        }
    }

    // MARK: Memory

    private var memoryLegend: Legend {
        guard s.memWired.contains(where: { $0 != nil }) else { return Legend(note: "No memory readings in this range") }
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        let reach = h - 5
        return Legend(scale: total, guides: [(h - reach, DetailFormat.memory(total)), (h - reach / 2, DetailFormat.memory(total / 2))])
    }

    private func drawMemory(_ context: inout GraphicsContext, scale total: Double) {
        let reach = h - 5
        stack(&context, layers: [(PlotColor.memWired, { s.memWired[$0] }), (PlotColor.memApp, { s.memApp[$0] }),
                                 (PlotColor.memCompressed, { s.memCompressed[$0] }), (PlotColor.memCached, { s.memCached[$0] })],
              scale: total, baseline: h, reach: reach)
        line(&context, { s.swapUsed[$0] }, low: 0, high: total, top: h - reach, bottom: h - 1, color: PlotColor.swap, width: 1.6, dash: [0.01, 3.2])
        // Memory pressure: a band along the top while macOS reports it raised. Pressure is
        // read once a minute, so a reading covers the minute up to it.
        let minute = s.columnsPerMinute
        for i in 0..<s.count {
            guard let level = s.pressure[i], level > 1 else { continue }
            let from = edges(max(0, i - minute + 1)).0, to = edges(i).1
            context.fill(Path(CGRect(x: from, y: 0, width: to - from, height: 3)), with: .color(level >= 4 ? PlotColor.thermal[3] : PlotColor.thermal[1]))
        }
    }

    private var memoryActivityLegend: Legend {
        guard s.pageIns.contains(where: { $0 != nil }) else { return Legend(note: "No paging readings in this range") }
        func sum(_ parts: [[Double?]], _ i: Int) -> Double { parts.reduce(0) { $0 + ($1[i] ?? 0) } }
        let incoming = [s.pageIns, s.decompressions, s.swapIns], outgoing = [s.pageOuts, s.compressions, s.swapOuts]
        let peak = focus.reduce(0.0) { max($0, sum(incoming, $1), sum(outgoing, $1)) }
        let scale = ceiling(peak, least: 1_000_000)
        return Legend(scale: scale, guides: [(3, DetailFormat.rate(scale))])
    }

    /// Reading in above the center line, writing out below it.
    private func drawMemoryActivity(_ context: inout GraphicsContext, scale: Double) {
        let center = h / 2, reach = h / 2 - 3
        centerLine(&context)
        let colors = [DetailColor.pagedIn, DetailColor.compressed, DetailColor.swapped]
        func layers(_ parts: [[Double?]]) -> [(color: Color, value: (Int) -> Double?)] {
            zip(colors, parts).map { color, values in (color.opacity(0.85), { values[$0] ?? (s.pageIns[$0] == nil ? nil : 0) }) }
        }
        stack(&context, layers: layers([s.pageIns, s.decompressions, s.swapIns]), scale: scale, baseline: center, reach: reach)
        stack(&context, layers: layers([s.pageOuts, s.compressions, s.swapOuts]), scale: scale, baseline: center, reach: -reach)
    }

    // MARK: Network

    private var networkLegend: Legend {
        guard s.netIn.contains(where: { $0 != nil }) else { return Legend(note: "No network readings in this range") }
        let peak = focus.reduce(0.0) { max($0, s.netIn[$1] ?? 0, s.netOut[$1] ?? 0) }
        let scale = ceiling(peak, least: 100_000)
        return Legend(scale: scale, guides: [(4, "↓ " + DetailFormat.rate(scale)), (h - 4, "↑ " + DetailFormat.rate(scale))])
    }

    /// Download above the center line and upload below, each stacked by interface.
    private func drawNetwork(_ context: inout GraphicsContext, scale: Double) {
        let center = h / 2, reach = h / 2 - 4
        centerLine(&context)
        // The busiest interface is the solid color; the others are lighter shades above it.
        let names = Array(s.interfaces.prefix(4))
        func layers(_ color: Color, _ table: [String: [Double?]], _ whole: [Double?]) -> [(color: Color, value: (Int) -> Double?)] {
            guard !names.isEmpty else { return [(color.opacity(0.8), { whole[$0] })] }
            var out: [(color: Color, value: (Int) -> Double?)] = names.enumerated().map { index, name in
                (color.opacity(0.85 - 0.2 * Double(index)), { i in whole[i] == nil ? nil : (table[name]?[i] ?? 0) })
            }
            // Whatever the listed interfaces don't account for.
            out.append((color.opacity(0.2), { i in
                guard let all = whole[i] else { return nil }
                return max(0, all - names.reduce(0) { $0 + ((table[$1]?[i] ?? nil) ?? 0) })
            }))
            return out
        }
        stack(&context, layers: layers(PlotColor.netDown, s.interfaceIn, s.netIn), scale: scale, baseline: center, reach: reach)
        stack(&context, layers: layers(PlotColor.netUp, s.interfaceOut, s.netOut), scale: scale, baseline: center, reach: -reach)
        for i in 0..<s.count where (s.netErrors[i] ?? 0) > 0 {
            context.fill(Path(ellipseIn: CGRect(x: mid(i) - 1.5, y: center - 1.5, width: 3, height: 3)), with: .color(PlotColor.swap))
        }
    }

    // MARK: Power and battery

    private var powerLegend: Legend {
        guard s.systemLoad.contains(where: { $0 != nil }) else { return Legend(note: "No power readings in this range") }
        let peak = focus.reduce(0.0) { max($0, s.systemLoad[$1] ?? 0) }
        let scale = ceiling(peak, least: 10)
        let reach = h - 6
        return Legend(scale: scale, guides: [(h - reach, DetailFormat.watts(scale)), (h - reach / 2, DetailFormat.watts(scale / 2))])
    }

    /// What the Mac drew, one bar per reading: the adapter's part below, the battery's above.
    /// A bar covers the columns its reading stands for (see `DetailSeries.powerSpans`), so
    /// bars meet without overlapping.
    private func drawPower(_ context: inout GraphicsContext, scale: Double) {
        let reach = h - 6
        for span in s.powerSpans() {
            guard let parts = s.powerSources(span.reading) else { continue }
            let watts = span.watts
            let from = edges(span.columns.lowerBound).0, to = edges(span.columns.upperBound).1
            let height = max(1, CGFloat(min(watts / scale, 1)) * reach)
            let split = watts > 0 ? height * CGFloat(parts.adapter / watts) : height
            let inset: CGFloat = to - from > 4 ? 0.5 : 0
            let x = from + inset, width = max(0.75, to - from - inset * 2)
            if split > 0 { context.fill(Path(CGRect(x: x, y: h - split, width: width, height: split)), with: .color(PlotColor.charger.opacity(0.9))) }
            if height - split > 0 { context.fill(Path(CGRect(x: x, y: h - height, width: width, height: height - split)), with: .color(PlotColor.onBattery.opacity(0.9))) }
        }
    }

    /// The lowest and highest battery voltage in view.
    private var voltageRange: (low: Double, high: Double)? {
        let volts = focus.compactMap { s.batteryVoltage[$0] }
        guard let low = volts.min(), let high = volts.max() else { return nil }
        return (low, high)
    }

    private var batteryLegend: Legend {
        guard s.batteryPercent.contains(where: { $0 != nil }) else { return Legend(note: "No battery readings in this range") }
        let reach = h - 5
        var legend = Legend(guides: [(h - reach, "100%"), (h - reach / 2, "50%")])
        if let volts = voltageRange {
            legend.marks.append(Mark(text: Text(String(format: "%.2f – %.2f V", volts.low, volts.high)).font(.system(size: 9))
                                        .foregroundColor(DetailColor.voltage.opacity(0.9)),
                                     at: CGPoint(x: 5, y: 9)))
        }
        return legend
    }

    private func drawBattery(_ context: inout GraphicsContext) {
        let reach = h - 5
        // The level, joined from reading to reading and colored by the power source at the
        // later one. Each color is one path, so neighboring pieces leave no seams between them.
        let gap = self.gap
        var onCharger = Path(), onBattery = Path()
        var previous: (i: Int, level: Double)?
        for i in 0..<s.count {
            guard let level = s.batteryPercent[i] else { continue }
            if let was = previous, i - was.i <= gap {
                let left = mid(was.i), right = mid(i) + 0.4
                var area = Path()
                area.move(to: CGPoint(x: left, y: h))
                area.addLine(to: CGPoint(x: left, y: h - CGFloat(was.level / 100) * reach))
                area.addLine(to: CGPoint(x: right, y: h - CGFloat(level / 100) * reach))
                area.addLine(to: CGPoint(x: right, y: h))
                area.closeSubpath()
                if s.onAC[i] ?? false { onCharger.addPath(area) } else { onBattery.addPath(area) }
            }
            previous = (i, level)
        }
        context.fill(onBattery, with: .color(PlotColor.onBattery.opacity(0.85)))
        context.fill(onCharger, with: .color(PlotColor.charger.opacity(0.85)))
        // Voltage on its own scale, fitted to the range it covers.
        if let volts = voltageRange {
            let margin = max(0.05, (volts.high - volts.low) * 0.15)
            // The line is the battery's voltage, in the color of what the battery is doing:
            // charging or not. That is separate from the fill, which shows the power source,
            // because a battery can drain a little while the charger is connected.
            line(&context, { s.batteryVoltage[$0] }, low: volts.low - margin, high: volts.high + margin, top: 4, bottom: h - 4,
                 color: { DetailColor.voltage(charging: (s.batteryCurrent[$0] ?? 0) > 0.05) }, width: 1.7, dash: [0.01, 3.6])
        }
    }

    /// Where the line marking as much load as there are cores goes, when the scale reaches it.
    /// Above it, more is waiting to run than there are cores.
    private func coresLine(scale: Double) -> CGFloat? {
        let cores = Double(ProcessInfo.processInfo.processorCount)
        return cores <= scale ? h - CGFloat(cores / scale) * (h - 5) : nil
    }

    private var loadLegend: Legend {
        guard s.load1.contains(where: { $0 != nil }) else { return Legend(note: "No load readings in this range") }
        let peak = focus.reduce(0.0) { max($0, s.load1[$1] ?? 0, s.load5[$1] ?? 0, s.load15[$1] ?? 0) }
        let scale = ceiling(peak, least: 2)
        var legend = Legend(scale: scale, guides: [(5, String(format: "%g", scale))])
        if let y = coresLine(scale: scale) {
            legend.marks.append(Mark(text: Text("\(ProcessInfo.processInfo.processorCount) cores").font(.system(size: 9)).foregroundColor(DetailColor.label),
                                     at: CGPoint(x: 5, y: y - 6)))
        }
        return legend
    }

    private func drawLoad(_ context: inout GraphicsContext, scale: Double) {
        let reach = h - 5
        if let y = coresLine(scale: scale) {
            var limit = Path()
            limit.move(to: CGPoint(x: 0, y: y)); limit.addLine(to: CGPoint(x: w, y: y))
            context.stroke(limit, with: .color(Color.primary.opacity(0.25)), style: StrokeStyle(lineWidth: 0.6, dash: [3, 3]))
        }
        line(&context, { s.load15[$0] }, low: 0, high: scale, top: h - reach, bottom: h, color: DetailColor.load.opacity(0.35), width: 1)
        line(&context, { s.load5[$0] }, low: 0, high: scale, top: h - reach, bottom: h, color: DetailColor.load.opacity(0.6), width: 1)
        line(&context, { s.load1[$0] }, low: 0, high: scale, top: h - reach, bottom: h, color: DetailColor.load, width: 1.4)
    }

    // MARK: State and events

    private func drawState(_ context: inout GraphicsContext) {
        let off = Color.primary.opacity(0.07)
        let background = DetailColor.background
        let held = s.heldColumns()
        for row in DetailStateRow.allCases {
            /// The strip's color in a column that has a reading.
            func color(_ i: Int) -> Color? {
                switch row {
                case .powerSource: return s.onAC[i].map { $0 ? PlotColor.charger : PlotColor.onBattery }
                case .lid: return s.lidClosed[i].map { $0 ? off : PlotColor.lid }
                case .stayAwake: return s.session[i].map { $0 ? PlotColor.session : off }
                case .powerMode: return s.powerMode[i].map { $0 == 1 ? PlotColor.lowPower : $0 == 2 ? PlotColor.highPower : PlotColor.autoPower }
                case .heat: return s.thermal[i].map { PlotColor.thermal[min(max($0, 0), 3)].opacity($0 == 0 ? 0.55 : 1) }
                }
            }
            let top = CGFloat(row.rawValue + 1) * DetailMetrics.stateRowPitch + (DetailMetrics.stateRowPitch - DetailMetrics.stateRowHeight) / 2
            let track = CGRect(x: 0, y: top, width: w, height: DetailMetrics.stateRowHeight)
            var strip = context
            strip.clip(to: Path(roundedRect: track, cornerRadius: 3))
            // Nothing recorded: hatching, as in the popup.
            var hatch = Path()
            var hx = -track.height
            while hx < w { hatch.move(to: CGPoint(x: hx, y: track.maxY)); hatch.addLine(to: CGPoint(x: hx + track.height, y: track.minY)); hx += 4 }
            strip.stroke(hatch, with: .color(Color.primary.opacity(0.16)), lineWidth: 0.8)
            /// Paints a stretch of the strip over the hatching. The colors are translucent, so
            /// the background goes down first.
            func cover(from left: CGFloat, to right: CGFloat, _ color: Color) {
                let rect = Path(CGRect(x: left, y: top, width: right - left, height: track.height))
                strip.fill(rect, with: .color(background))
                strip.fill(rect, with: .color(color))
            }
            // Consecutive columns of one color are drawn as one rectangle.
            var from: (i: Int, color: Color)?
            func flush(_ through: Int) {
                guard let f = from else { return }
                cover(from: edges(f.i).0 - 0.3, to: edges(through).1 + 0.3, f.color)
            }
            for i in 0..<s.count {
                let now = held[i].flatMap(color)
                if let now, let f = from, f.color == now { continue }
                flush(i - 1)
                from = now.map { (i, $0) }
            }
            flush(s.count - 1)
            if row == .powerMode {
                for sleep in s.sleeps { cover(from: x(sleep.start), to: max(x(sleep.start) + 1, x(sleep.end)), PlotColor.asleep) }
            }
        }
    }

    private func drawEvents(_ context: inout GraphicsContext) {
        var base = Path()
        base.move(to: CGPoint(x: 0, y: h / 2)); base.addLine(to: CGPoint(x: w, y: h / 2))
        context.stroke(base, with: .color(Color.primary.opacity(0.10)), lineWidth: 0.5)
        for event in s.events {
            let center = CGPoint(x: x(event.ts), y: h / 2)
            let color = DetailColor.event(event.kind)
            let quiet = event.kind == "launch" || event.kind == "quit"
            var stem = Path()
            stem.move(to: CGPoint(x: center.x, y: quiet ? h / 2 - 4 : 3)); stem.addLine(to: CGPoint(x: center.x, y: quiet ? h / 2 + 4 : h - 3))
            context.stroke(stem, with: .color(color.opacity(0.55)), lineWidth: 1)
            if !quiet {
                var diamond = Path()
                diamond.move(to: CGPoint(x: center.x, y: center.y - 4.5))
                diamond.addLine(to: CGPoint(x: center.x + 4.5, y: center.y))
                diamond.addLine(to: CGPoint(x: center.x, y: center.y + 4.5))
                diamond.addLine(to: CGPoint(x: center.x - 4.5, y: center.y))
                diamond.closeSubpath()
                context.fill(diamond, with: .color(DetailColor.background))
                context.fill(diamond, with: .color(color))
            }
        }
    }
}
