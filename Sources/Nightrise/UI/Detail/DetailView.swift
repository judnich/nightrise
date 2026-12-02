import AppKit
import SwiftUI
import NightriseCore

// The System Utilization window: everything Nightrise records, on one large page, read straight
// from the journal's raw readings.
//
// The title bar holds the range in view and the ways to change it. Below it are a row of
// summary tiles for that range and a column of lanes that share one time axis. A sideways
// swipe moves through time, a pinch zooms, and a drag across the plots selects a stretch to
// zoom into.

struct DetailView: View {
    @ObservedObject var model: DetailModel
    let pointer: DetailPointer
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    /// The space the column of lanes takes beyond the lanes themselves.
    private static let lanesPadding = DetailMetrics.lanesTop + DetailMetrics.lanesBottom

    var body: some View {
        VStack(spacing: 0) {
            // The title and the controls sit in the window's title bar, above this.
            DetailTiles(series: model.series, forecast: model.forecast, liveOnAC: model.liveOnAC)
                .padding(.horizontal, DetailMetrics.padding)
                .padding(.top, DetailMetrics.titleBarHeight + 4)
                .padding(.bottom, 10)
            Divider()
            GeometryReader { geo in
                let scale = laneScale(available: geo.size.height - Self.lanesPadding)
                // When every lane fits there is nothing to scroll to, so up and down does
                // nothing at all (no rubber-banding) and a swipe only moves through time.
                let fits = contentHeight(scale: scale) <= geo.size.height + 0.5
                ScrollView(.vertical) {
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: DetailMetrics.laneGap) {
                            ForEach(DetailLane.shown, id: \.rawValue) { lane in
                                DetailLaneRow(lane: lane, model: model, pointer: pointer, height: height(of: lane, scale: scale))
                            }
                        }
                        // The crosshair, the stretch being dragged out, and the pointer handling
                        // sit over the plots, clear of the lane titles on the left.
                        DetailOverlay(model: model, motion: model.motion, pointer: pointer, sidewaysOnly: fits)
                            .padding(.leading, DetailMetrics.headerWidth)
                    }
                    .padding(.horizontal, DetailMetrics.padding)
                    .padding(.top, DetailMetrics.lanesTop)
                    .padding(.bottom, DetailMetrics.lanesBottom)
                }
                .scrollDisabled(fits)
                .onAppear {
                    model.setLayout(layout(width: geo.size.width, scale: scale))
                    model.shortfall = contentHeight(scale: 1) - geo.size.height
                }
                .onChange(of: geo.size.height) { model.shortfall = contentHeight(scale: 1) - $0 }
                .onChange(of: layout(width: geo.size.width, scale: scale)) { model.setLayout($0) }
            }
            DetailAxis(model: model, motion: model.motion)
                .frame(height: 22)
                .padding(.leading, DetailMetrics.padding + DetailMetrics.headerWidth)
                .padding(.trailing, DetailMetrics.padding)
                .padding(.bottom, 8)
        }
        .frame(minWidth: DetailMetrics.minimumSize.width, minHeight: DetailMetrics.minimumSize.height)
        .background(DetailColor.background)
    }

    private func height(of lane: DetailLane, scale: CGFloat) -> CGFloat {
        model.collapsed.contains(lane) ? DetailMetrics.collapsedHeight
            : max(lane.minimumHeight, lane.height * (lane.stretches ? scale : 1))
    }

    /// The lanes' height in all, with the gaps between them and the padding around them.
    private func contentHeight(scale: CGFloat) -> CGFloat {
        let around = Self.lanesPadding + CGFloat(DetailLane.shown.count - 1) * DetailMetrics.laneGap
        return DetailLane.shown.reduce(around) { $0 + height(of: $1, scale: scale) }
    }

    private func layout(width: CGFloat, scale: CGFloat) -> DetailLaneLayout {
        var heights: [DetailLane: CGFloat] = [:]
        for lane in DetailLane.shown where !model.collapsed.contains(lane) { heights[lane] = height(of: lane, scale: scale) }
        return DetailLaneLayout(width: max(0, width - DetailMetrics.padding * 2 - DetailMetrics.headerWidth), heights: heights,
                                dark: colorScheme == .dark, scale: displayScale)
    }

    /// How much taller than normal the stretching lanes are drawn, to fill a tall window.
    private func laneScale(available: CGFloat) -> CGFloat {
        var fixed: CGFloat = CGFloat(DetailLane.shown.count - 1) * DetailMetrics.laneGap, stretching: CGFloat = 0
        for lane in DetailLane.shown {
            if model.collapsed.contains(lane) { fixed += DetailMetrics.collapsedHeight }
            else if lane.stretches { stretching += lane.height } else { fixed += lane.height }
        }
        guard stretching > 0 else { return 1 }
        return min(max((available - fixed) / stretching, 0.6), 2.2)
    }
}

// MARK: - Title bar

/// The window's name and what is in view, shown in the title bar beside the window buttons.
struct DetailTitle: View {
    let model: DetailModel
    @ObservedObject var motion: DetailMotion
    @ObservedObject var pointer: DetailPointer

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(DetailMetrics.windowTitle).font(.system(size: 13, weight: .semibold)).fixedSize()
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.leading, 6)
    }

    private var subtitle: String {
        if let selection = pointer.selection {
            let a = min(selection.from, selection.to), b = max(selection.from, selection.to)
            return "Zoom to \(DetailFormat.clock(a, seconds: true)) – \(DetailFormat.clock(b, seconds: true)) · \(DetailFormat.duration(b - a))"
        }
        if let fraction = pointer.hover { return DetailFormat.moment(model.time(at: fraction), seconds: model.span <= 6 * 3600) }
        let r = model.range
        return "\(DetailFormat.range(r.start, r.end)) · \(DetailFormat.duration(model.span))"
            + (model.loaded.bucket > 5 ? " · \(DetailFormat.duration(model.loaded.bucket)) per column" : "")
    }
}

/// The range buttons and the rest of the controls, shown at the right of the title bar.
struct DetailControls: View {
    let model: DetailModel
    @ObservedObject var motion: DetailMotion

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            ProgressView().controlSize(.small).scaleEffect(0.8).opacity(model.showsProgress ? 0.6 : 0)
            HStack(spacing: 1) {
                ForEach(DetailModel.presets.filter { $0.span <= model.maxSpan + 1 }, id: \.label) { preset in
                    DetailChip(label: preset.label, selected: abs(model.span - preset.span) < 1) { model.select(span: preset.span) }
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            HStack(spacing: 1) {
                DetailChip(symbol: "chevron.left", help: "Earlier") { model.pan(by: 0.5) }
                DetailChip(symbol: "chevron.right", help: "Later", disabled: model.isLive) { model.pan(by: -0.5) }
                DetailChip(symbol: "minus.magnifyingglass", help: "Zoom out") { model.zoom(by: 0.5, at: 0.5) }
                DetailChip(symbol: "plus.magnifyingglass", help: "Zoom in") { model.zoom(by: 2, at: 0.5) }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(0.06)))
            Button { model.reset() } label: {
                Text("Reset").font(.system(size: 12, weight: .medium))
                    .padding(.horizontal, 10).frame(height: 22)
                    .background(RoundedRectangle(cornerRadius: 7).fill(Color.primary.opacity(model.isDefault ? 0.04 : 0.10)))
                    .foregroundStyle(model.isDefault ? .secondary : .primary)
            }
            .buttonStyle(.plain)
            .disabled(model.isDefault)
            .help("Back to the last hour")
            Button { model.goLive() } label: {
                HStack(spacing: 6) {
                    Circle().fill(model.isLive ? Color.green : Color.primary.opacity(0.3)).frame(width: 7, height: 7)
                    Text("Live").font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 10).frame(height: 22)
                .background(RoundedRectangle(cornerRadius: 7).fill(model.isLive ? Color.green.opacity(0.14) : Color.primary.opacity(0.10)))
            }
            .buttonStyle(.plain)
            .help(model.isLive ? "Following the present" : "Jump to the present")
        }
        .padding(.trailing, 10)
        .fixedSize()
    }
}

struct DetailChip: View {
    var label: String?
    var symbol: String?
    var selected = false
    var help: String?
    var disabled = false
    let action: () -> Void

    init(label: String, selected: Bool, action: @escaping () -> Void) {
        self.label = label; self.selected = selected; self.action = action
    }
    init(symbol: String, help: String, disabled: Bool = false, action: @escaping () -> Void) {
        self.symbol = symbol; self.help = help; self.disabled = disabled; self.action = action
    }

    var body: some View {
        Button(action: action) {
            Hovering { hovering in
                Group {
                    if let label { Text(label).font(.system(size: 12, weight: selected ? .semibold : .regular)).monospacedDigit() }
                    if let symbol { Image(systemName: symbol).font(.system(size: 12, weight: .medium)) }
                }
                .frame(minWidth: 28, minHeight: 18)
                .padding(.horizontal, 3)
                .foregroundStyle(selected ? Color.primary : Color.primary.opacity(disabled ? 0.25 : 0.75))
                .background(RoundedRectangle(cornerRadius: 5).fill(Color.primary.opacity(selected ? 0.16 : hovering && !disabled ? 0.08 : 0)))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .help(help ?? "")
    }
}

// MARK: - Time axis

struct DetailAxis: View {
    let model: DetailModel
    @ObservedObject var motion: DetailMotion

    var body: some View {
        Canvas { context, size in
            let r = model.range, span = r.end - r.start
            guard span > 0, size.width > 0 else { return }
            // Round steps of time, about one label every 110 points.
            let steps: [Double] = [15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400, 2 * 86400, 7 * 86400]
            let step = steps.first { span / $0 * 110 <= Double(size.width) } ?? 7 * 86400
            let offset = Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: r.start)))
            var t = ((r.start + offset) / step).rounded(.up) * step - offset
            // The day is named on the first label drawn and again each time it changes.
            var lastDay = ""
            while t < r.end {
                let x = CGFloat((t - r.start) / span) * size.width
                var tick = Path()
                tick.move(to: CGPoint(x: x, y: 0)); tick.addLine(to: CGPoint(x: x, y: 4))
                context.stroke(tick, with: .color(Color.primary.opacity(0.25)), lineWidth: 0.75)
                if x > 24, x < size.width - 24 {
                    let day = DetailFormat.date(t)
                    let showDay = step >= 86400 || (span > 20 * 3600 && day != lastDay)
                    let label = step >= 86400 ? day : showDay ? "\(day), \(DetailFormat.clock(t))" : DetailFormat.clock(t, seconds: step < 60)
                    lastDay = day
                    context.draw(Text(label).font(.system(size: 10)).foregroundColor(.secondary), at: CGPoint(x: x, y: 13))
                }
                t += step
            }
        }
    }
}
