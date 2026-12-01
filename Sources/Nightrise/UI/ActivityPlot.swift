import SwiftUI
import AppKit
import Combine
import NightriseCore

// MARK: - View state

/// What the popup's activity plot is showing: its time range, the data for it, and the hover.
///
/// "Live" means the right edge is pinned to now. "Default" means live and showing the last hour.
/// Zooming keeps live; scrolling back in time leaves it, and `backToLive()` returns.
@MainActor
final class PlotModel: ObservableObject {
    static let defaultSpan: TimeInterval = 3600
    static let minSpan: TimeInterval = 300

    @Published private(set) var span = defaultSpan
    /// The right edge of the view (seconds since 1970), or nil when live.
    @Published private(set) var end: Double? = nil
    @Published private(set) var series = PlotSeries.empty
    /// Pointer position across the plot (0...1), or nil when it isn't over it.
    @Published var hover: Double? = nil
    /// The pointer's distance from the top of the plot, while it is over it.
    @Published var hoverY: CGFloat? = nil
    /// The lane or strip whose margin icon the pointer is over, if any.
    @Published var hoveredIcon: PlotLegend? = nil
    /// Flips to false and animates back to true every few seconds while live; the live dot's
    /// ring expands and fades on that change.
    @Published private(set) var pulseSettled = true
    /// Called when a plot is clicked: opens the detail window.
    var onOpenDetail: (() -> Void)?
    /// The section is folded down to its header (from the button the live dot turns into).
    /// Activity is recorded either way.
    @Published var collapsed = false { didSet { if collapsed != oldValue { onCollapsedChanged?(collapsed) } } }
    var onCollapsedChanged: ((Bool) -> Void)?

    let store: ActivityStore
    /// How many columns the plot has room for.
    private let columns = PlotLayout.columns
    private var visible = false
    private var loading = false
    private var slide: Timer?
    private var pulseTimer: Timer?
    private var cancellable: AnyCancellable?

    init(store: ActivityStore) {
        self.store = store
        // `revision` is published just before it changes; look after the new row has landed.
        cancellable = store.$revision.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.newData() } }
        }
    }

    var isLive: Bool { end == nil }
    var isDefault: Bool { isLive && abs(span - Self.defaultSpan) < 1 }
    var maxSpan: TimeInterval { max(store.retention, Self.defaultSpan) }
    private var now: Double { Date().timeIntervalSince1970 }

    /// The time under the pointer, if it is over the plot.
    var hoverTime: Double? { hover.map { series.start + $0 * series.span } }

    /// Called when the popup opens or closes. Opening always starts from the default view.
    func setVisible(_ visible: Bool) {
        self.visible = visible
        slide?.invalidate()
        pulseTimer?.invalidate()
        pulseTimer = nil
        hover = nil
        if visible {
            span = Self.defaultSpan
            end = nil
            refresh()
            // A steady heartbeat while the popup is open, independent of when samples land.
            let timer = Timer(timeInterval: Self.pulseInterval, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.pulse() }
            }
            timer.tolerance = 0.2
            RunLoop.main.add(timer, forMode: .common)
            pulseTimer = timer
            pulse()
        }
    }

    private func newData() {
        guard visible || series.points.isEmpty else { return }
        guard isLive else { return }
        refresh()
    }

    /// How often the live dot pulses while the plot is on screen and live.
    static let pulseInterval: TimeInterval = 3

    /// One soft pulse of the live dot: its ring expands and fades.
    private func pulse() {
        guard visible, isLive, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { pulseSettled = false }
        DispatchQueue.main.async {
            MainActor.assumeIsolated { withAnimation(.easeOut(duration: 0.8)) { self.pulseSettled = true } }
        }
    }

    // MARK: Zoom and scroll

    /// Zooms by `factor` (above 1 zooms in) around the point `fraction` of the way across the plot.
    func zoom(by factor: Double, at fraction: Double) {
        guard factor.isFinite, factor > 0 else { return }
        slide?.invalidate()
        let newSpan = min(max(span / factor, Self.minSpan), maxSpan)
        guard abs(newSpan - span) > 0.01 else { return }
        if let end {
            // Keep the moment under the pointer where it is.
            let anchor = (end - span) + fraction * span
            let newEnd = anchor + (1 - fraction) * newSpan
            self.end = newEnd >= now - 1 ? nil : newEnd
        }
        span = newSpan
        refresh()
    }

    /// Scrolls through time by `fraction` of the visible span; positive moves into the past.
    func pan(by fraction: Double) {
        guard fraction.isFinite, fraction != 0 else { return }
        slide?.invalidate()
        let t = now
        var newEnd = (end ?? t) - fraction * span
        newEnd = max(newEnd, t - maxSpan + span)
        end = newEnd >= t - span * 0.002 ? nil : newEnd
        refresh()
    }

    /// Slides back to the default view: live, showing the last hour.
    func backToLive() {
        slide?.invalidate()
        guard !isDefault else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            span = Self.defaultSpan; end = nil; refresh()
            return
        }
        let fromSpan = span, fromBack = now - (end ?? now)   // how far behind now the right edge is
        var step = 0
        let steps = 14
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                step += 1
                let p = Double(step) / Double(steps)
                let eased = 1 - pow(1 - p, 3)
                if step >= steps {
                    timer.invalidate()
                    self.span = Self.defaultSpan
                    self.end = nil
                } else {
                    // Spans interpolate in log space so a long zoom-out doesn't snap at the end.
                    self.span = exp(log(fromSpan) + (log(Self.defaultSpan) - log(fromSpan)) * eased)
                    self.end = self.now - fromBack * (1 - eased)
                }
                self.refresh()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        slide = timer
    }

    // MARK: Data

    func refresh() {
        let t = now
        let e = end ?? t
        let s = e - span
        if s >= t - ActivityStore.recentWindow + 60 {
            // Within the last two hours: everything needed is already in memory.
            series = PlotSeries.build(rows: store.recent, sleeps: store.sleeps, start: s, end: e, columns: columns, now: t)
            return
        }
        // Older history comes from the journal, averaged there. One query runs at a time. When
        // it finishes, the view it was made for is compared with the view at that moment, and
        // a view that has moved is refreshed again.
        guard !loading else { return }
        loading = true
        let requested = (span: span, end: end)
        let bucket = PlotSeries.bucket(forSpan: span, columns: columns)
        store.loadRows(start: s, end: e, bucket: bucket) { [weak self] rows in
            guard let self else { return }
            self.loading = false
            // The last minute's rows may not be written yet; take those from memory.
            let lastStored = rows.last?.ts ?? s
            let unwritten = self.store.recent.filter { $0.ts > lastStored + bucket / 2 }
            let current = self.now
            let moved = self.span != requested.span || self.end != requested.end
            // A result for a view that has moved is still drawn while it is near the current
            // one, so a long scroll shows history on the way. The refresh below replaces it.
            if !moved || abs((self.end ?? current) - e) < self.span * 0.5 {
                self.series = PlotSeries.build(rows: rows + unwritten, sleeps: self.store.sleeps, start: s, end: e,
                                               columns: self.columns, now: current)
            }
            if moved { self.refresh() }
        }
    }
}

// MARK: - Layout and colors

private enum PlotLayout {
    static let width: CGFloat = PanelView.width - 32
    /// Left margin holding the icons of the lanes and strips.
    static let gutter: CGFloat = 20
    /// The CPU, memory, network and power lanes are exactly the same height.
    static let laneHeight: CGFloat = 43
    static let batteryHeight: CGFloat = 26
    static let gap: CGFloat = 6
    static let stripHeight: CGFloat = 10
    static let stripGap: CGFloat = 5
    static let axisHeight: CGFloat = 13
    static var strips: Int { ActivityPlot.strips.count }

    static var plotWidth: CGFloat { width - gutter }
    static var memoryTop: CGFloat { laneHeight + gap }
    static var networkTop: CGFloat { memoryTop + laneHeight + gap }
    static var powerTop: CGFloat { networkTop + laneHeight + gap }
    static var batteryTop: CGFloat { powerTop + laneHeight + gap }
    static var stripsTop: CGFloat { batteryTop + batteryHeight + gap }
    static var stripsHeight: CGFloat { CGFloat(strips) * stripHeight + CGFloat(strips - 1) * stripGap }
    /// The bottom of the last strip, where the sleep bands, time ticks and hover line end.
    static var stripsBottom: CGFloat { stripsTop + stripsHeight }
    /// A little air between the last strip and the row of time labels (or the hover legend).
    static var axisTop: CGFloat { stripsBottom + 7 }
    static var height: CGFloat { axisTop + axisHeight }
    /// One column for roughly every point and a half of width.
    static var columns: Int { Int(plotWidth / 1.5) }
}

/// A part of the plot that has a margin icon and a hover legend: one of the five lanes or one
/// of the three state strips.
enum PlotLegend: Hashable {
    case cpu, memory, network, power, battery
    case lid, stayAwake, powerMode
}

enum PlotColor {
    /// The faint backing behind every lane, and the slightly stronger one a strip shows while
    /// its state is off. One place to tune them all.
    static let laneBackground = Color.primary.opacity(0.032)
    static let offBackground = Color.primary.opacity(0.055)
    /// A bright sky blue of the app's own, livelier than the system accent and the same on
    /// every Mac whatever accent color is chosen.
    static let cpu = Color(red: 0.24, green: 0.72, blue: 1.0)
    // The memory lane's stack, bottom to top. The three layers that count as memory in use
    // (wired, apps, compressed) are one gentle shift of hue from violet through periwinkle to sky, so
    // they read as one thing. Cached is a real break, memory that is given up on demand, so it
    // is a neutral gray and not part of that ramp.
    static let memWired = Color(red: 0.49, green: 0.36, blue: 0.85)
    static let memApp = Color(red: 0.40, green: 0.49, blue: 0.90)
    static let memCompressed = Color(red: 0.38, green: 0.65, blue: 0.90)
    static let memCached = Color.primary.opacity(0.20)
    /// The CPU lane stacks one layer per core. Each kind of core has its own color, fastest
    /// kind first; a Mac with more kinds than colors reuses the last.
    static let cpuKinds = [cpu, Color(red: 0.25, green: 0.80, blue: 0.84)]
    static func cpuKind(_ index: Int) -> Color { cpuKinds[min(max(index, 0), cpuKinds.count - 1)] }
    /// Network traffic: download above the center line, upload below it.
    static let netDown = Color(red: 0.36, green: 0.72, blue: 0.64)
    static let netUp = Color(red: 0.84, green: 0.58, blue: 0.44)
    /// Swap in use: a dotted red line.
    static let swap = Color(red: 0.96, green: 0.30, blue: 0.27)
    /// The heat levels' names, coolest first, in the order of `thermal`.
    static let thermalNames = ["Cool", "Warm", "Hot", "Critical"]
    /// Power columns by thermal state: a cool blue while cool, then amber, coral and red.
    static let thermal: [Color] = [
        Color(red: 0.45, green: 0.68, blue: 0.92),
        Color(red: 0.95, green: 0.68, blue: 0.16),
        Color(red: 0.98, green: 0.46, blue: 0.36),
        Color(red: 0.88, green: 0.20, blue: 0.20),
    ]
    // One color per state strip, so they can be told apart at a glance.
    static let session = Color(red: 0.64, green: 0.41, blue: 0.69)      // a purple that leans magenta
    /// The lid strip is the most neutral of them, so it is plain gray: bright while the lid is
    /// open, dim while it is closed.
    static let lid = Color.primary.opacity(0.5)
    // The power-mode strip: gray while asleep, then a warming ramp: yellow for Low Power, orange
    // for Automatic, red for High Power.
    static let asleep = Color.primary.opacity(0.5)
    static let lowPower = Color(red: 0.78, green: 0.69, blue: 0.37)
    static let autoPower = Color(red: 0.78, green: 0.56, blue: 0.32)
    static let highPower = Color(red: 0.72, green: 0.37, blue: 0.34)
    static let charger = Color(red: 0.30, green: 0.62, blue: 0.38)
    /// The "back to live" button, lit up while the view is away from the present.
    static let backToLive = Color.green      // the same green as the live dot it leads back to
    /// The battery lane's fill while running on battery.
    static let onBattery = Color(red: 0.28, green: 0.53, blue: 0.54)      // teal, a step away from the charger's green
}

// MARK: - The plot

/// The activity plot in the popup: CPU by core, memory, network, power draw (one column a
/// minute, colored by heat), battery level, and strips for lid, Stay Awake and power mode, all
/// on one shared time axis. Its height changes only when the section is folded to its header.
struct ActivityPlot: View {
    @ObservedObject var model: PlotModel
    @ObservedObject var store: ActivityStore

    private static let timeFormat: DateFormatter = { let f = DateFormatter(); f.timeStyle = .short; f.dateStyle = .none; return f }()
    fileprivate static let dayFormat: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("MMMd"); return f }()
    private static let weekdayFormat: DateFormatter = { let f = DateFormatter(); f.setLocalizedDateFormatFromTemplate("EEE"); return f }()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // The section header is laid out like the "Stay Awake" header above it. Its status
            // line says what is in view, and the control at its right is the live light or the
            // way back to live. The whole row is the button: a click anywhere on it does what
            // that control shows, and the control lights up while the pointer is on the row.
            Button {
                if model.collapsed || model.isDefault { model.collapsed.toggle() } else { model.backToLive() }
            } label: {
                Hovering { hovering in
                    HStack(spacing: 7) {
                        Image(systemName: "waveform.path.ecg")
                            .font(.system(size: 21, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("System Utilization")
                                .font(.system(size: 15, weight: .semibold))
                                .lineLimit(1)
                            Text(statusText)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .lineLimit(1)
                        }
                        Spacer()
                        if model.isDefault || model.collapsed {
                            // The live light: a green dot that pulses every few seconds. Under
                            // the pointer it turns into the arrow that folds the section away.
                            // While the section is folded there is no dot, only the arrow that
                            // brings it back.
                            ZStack {
                                ZStack {
                                    Circle().stroke(Color.green, lineWidth: 1.5)
                                        .scaleEffect(model.pulseSettled ? 2.4 : 1)
                                        .opacity(model.pulseSettled ? 0 : 0.7)
                                    Circle().fill(Color.green)
                                }
                                .frame(width: 8, height: 8)
                                .opacity(hovering || model.collapsed ? 0 : 1)
                                Image(systemName: model.collapsed ? "chevron.down" : "chevron.up")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(.primary)
                                    .opacity(hovering ? 0.9 : (model.collapsed ? 0.5 : 0))
                            }
                            .frame(width: 26, height: 22)
                            .padding(.trailing, -3)
                        } else {
                            // Back to live: a dim green mark that brightens, with a soft glow,
                            // under the pointer.
                            Image(systemName: "forward.end.fill")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundColor(PlotColor.backToLive.opacity(hovering ? 1 : 0.7))
                                .shadow(color: PlotColor.backToLive.opacity(hovering ? 0.45 : 0), radius: 3)
                                .frame(width: 26, height: 22)
                        }
                    }
                    .contentShape(Rectangle())
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(model.collapsed ? "Show System Utilization" : (model.isDefault ? "Hide System Utilization" : "Back to live"))
            .padding(.bottom, model.collapsed ? 0 : 7)
            if !model.collapsed {
                readout
                ZStack(alignment: .topLeading) {
                    Canvas { context, _ in
                        PlotRenderer(series: model.series, hoverTime: model.hoverTime, totalMemory: Self.totalMemory,
                                     showAxisLabels: hoveredPart == nil).draw(&context)
                    }
                    icons
                    // What a lane or strip means is shown only while the pointer is over it (or
                    // its icon): a small legend takes the place of the time labels below the strips.
                    if let part = hoveredPart {
                        hoverLegend(part).offset(y: PlotLayout.axisTop + 1)
                    }
                    PlotEvents(model: model)
                        .frame(width: PlotLayout.plotWidth, height: PlotLayout.axisTop)
                        .offset(x: PlotLayout.gutter)
                }
                .frame(width: PlotLayout.width, height: PlotLayout.height)
            }
        }
        .frame(width: PlotLayout.width, alignment: .leading)
    }

    // MARK: Readout

    private var readout: some View {
        // Every value in one place, each with a swatch matching how it is drawn below. One row,
        // pinned to the plot's width (a row that is too wide pushes the whole panel out of
        // line); each lane's hover legend has the detail.
        HStack(spacing: 6) {
            readoutItem(swatch: AnyView(RoundedRectangle(cornerRadius: 2).fill(PlotColor.cpu.opacity(0.55)).frame(width: 8, height: 8)),
                        name: "CPU", value: percent(shownPoint?.cpu ?? liveCPU), width: 23)
            readoutItem(swatch: AnyView(RoundedRectangle(cornerRadius: 2).fill(PlotColor.memApp).frame(width: 8, height: 8)),
                        name: "RAM", value: "\(gigabytes(memoryUsed)) GB", width: 30)
            readoutItem(swatch: AnyView(Image(systemName: "arrow.down").font(.system(size: 8, weight: .bold)).foregroundStyle(PlotColor.netDown)),
                        name: nil, value: Self.rate(networkPoint?.netIn), width: 0)
                .help("Download rate")
            // Power and heat share a lane, so they share an entry: a thermometer in the color
            // of the column being shown (blue, amber, coral or red), then the watts.
            readoutItem(swatch: AnyView(Image(systemName: Self.thermalIcons[shownThermal])
                                            .font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(PlotColor.thermal[shownThermal])),
                        name: nil, value: watts(shownPower?.watts), width: 27)
                .help("Power draw. Heat: \(PlotColor.thermalNames[shownThermal].lowercased())")
            // A plug while on the charger and a battery while running on it, in the color the
            // battery lane is filled with: green on the charger, teal on battery.
            readoutItem(swatch: AnyView(Image(systemName: onCharger ? "powerplug.fill" : "battery.75percent")
                                            .font(.system(size: 9))
                                            .foregroundColor(onCharger ? PlotColor.charger : PlotColor.onBattery)),
                        name: nil, value: percent(shownBattery), width: 23)
                .help(onCharger ? "Battery level (on charger)" : "Battery level (on battery)")
            Spacer(minLength: 0)
        }
        .font(.system(size: 10))
        .lineLimit(1)
        .minimumScaleFactor(0.85)
        .frame(width: PlotLayout.width, alignment: .leading)     // never wider than the plot
    }

    private func readoutItem(swatch: AnyView, name: String?, value: String, width: CGFloat) -> some View {
        HStack(spacing: 3) {
            swatch
            if let name { Text(name).foregroundStyle(.secondary).fixedSize() }
            Text(value).monospacedDigit().frame(minWidth: width, alignment: .leading)
        }
    }

    /// The status line under "System Utilization": the moment under the pointer, or what is in view.
    private var statusText: String {
        if model.collapsed { return "Hidden" }
        if let t = model.hoverTime { return Self.moment(t, span: model.series.span) }
        let s = model.series
        guard model.isLive else { return Self.range(s.start, s.end) }
        let span = model.span
        let amount: String
        if abs(span - 3600) < 1 { amount = "hour" }
        else if span < 5400 { amount = "\(Int((span / 60).rounded())) minutes" }
        else if span < 36 * 3600 { amount = String(format: "%.0f hours", span / 3600) }
        else { amount = String(format: "%.0f days", span / 86400) }
        return "Live · showing last \(amount)"
    }

    // MARK: Memory

    static let totalMemory = Double(ProcessInfo.processInfo.physicalMemory)

    /// The column whose memory is shown: under the pointer, or the latest.
    private var memoryPoint: PlotSeries.Point? {
        if let t = model.hoverTime { return model.series.point(near: t) }
        return model.series.points.last { $0.wired != nil }
    }

    /// Swap in use at the moment being shown (read once a minute).
    private var shownSwap: Double? {
        (model.hoverTime.flatMap { model.series.power(at: $0) } ?? model.series.power.last { $0.swap != nil })?.swap
    }

    /// Memory in use (wired, app and compressed) at the moment being shown.
    private var memoryUsed: Double? {
        memoryPoint.flatMap { p in p.wired.map { $0 + (p.active ?? 0) + (p.compressed ?? 0) } }
    }

    private func gigabytes(_ bytes: Double?) -> String {
        guard let bytes else { return "–" }
        let gb = bytes / 1_073_741_824
        return gb >= 9.95 ? String(format: "%.0f", gb) : String(format: "%.1f", gb)
    }

    // MARK: Values

    /// The column under the pointer, if hovering.
    private var shownPoint: PlotSeries.Point? { model.hoverTime.flatMap { model.series.point(near: $0) } }

    /// The newest CPU value, when not hovering: the 1-second reading while live, else the last column.
    private var liveCPU: Double? {
        guard model.hover == nil else { return nil }
        if model.isLive, let now = store.reading.cpu { return now }
        return model.series.points.last?.cpu
    }

    /// Whether the charger was connected at the moment being shown (under the pointer, or now).
    private var onCharger: Bool {
        if model.hover == nil, model.isLive, let now = store.recent.last?.onAC { return now }
        return (shownPoint ?? model.series.points.last)?.onAC ?? false
    }

    /// The battery level being shown. While live and not hovering this is the newest reading
    /// itself, not whatever the last drawn column happens to hold.
    private var shownBattery: Double? {
        if model.hover == nil, model.isLive, let latest = store.recent.last(where: { $0.battery != nil })?.battery { return latest }
        return shownPower?.battery
    }

    private static let thermalIcons = ["thermometer.low", "thermometer.medium", "thermometer.high", "thermometer.high"]

    /// The heat level being shown (0 cool ... 3 critical): the hovered column's, or right now.
    private var shownThermal: Int {
        if model.hover == nil, model.isLive, let now = store.recent.last?.thermal { return min(max(now, 0), 3) }
        return min(max(shownPower?.thermal ?? 0, 0), 3)
    }

    /// The power column whose watts and battery are shown: under the pointer, or the latest.
    private var shownPower: PlotSeries.Power? {
        if let t = model.hoverTime { return model.series.power(at: t) }
        return model.series.power.last { $0.watts != nil || $0.battery != nil }
    }

    private func watts(_ v: Double?) -> String {
        guard let v else { return "–" }
        return v >= 9.95 ? String(format: "%.0f W", v) : String(format: "%.1f W", v)
    }

    /// The column whose network traffic is shown: under the pointer, or the latest with any.
    private var networkPoint: PlotSeries.Point? {
        if let t = model.hoverTime { return model.series.point(near: t) }
        return model.series.points.last { $0.netIn != nil }
    }

    /// A network rate in decimal units, e.g. "850 B/s", "12 KB/s", "1.2 MB/s".
    static func rate(_ bytesPerSecond: Double?) -> String {
        guard let v = bytesPerSecond else { return "–" }
        for (unit, size) in [("GB/s", 1e9), ("MB/s", 1e6), ("KB/s", 1e3)] where v >= size {
            let scaled = v / size
            return scaled >= 9.95 ? String(format: "%.0f %@", scaled, unit) : String(format: "%.1f %@", scaled, unit)
        }
        return String(format: "%.0f B/s", v)
    }

    /// The kinds of core as the CPU lane colors them, each with its average percent busy at
    /// the given column. Empty when the column's cores don't match this Mac's.
    private func coreKinds(_ point: PlotSeries.Point?) -> [(name: String, color: Color, percent: Double?)] {
        let groups = SystemInfo.coreGroups
        guard groups.count > 1 else { return [] }
        let cores = point?.cores
        return groups.enumerated().map { index, group in
            let values = group.cores.compactMap { core in cores.flatMap { $0.indices.contains(core) ? $0[core] : nil } }
            return (group.name, PlotColor.cpuKind(index), values.isEmpty ? nil : values.reduce(0, +) / Double(values.count))
        }
    }

    private func percent(_ v: Double?) -> String { v.map { String(format: "%.0f%%", $0) } ?? "–" }

    static func time(_ t: Double) -> String { timeFormat.string(from: Date(timeIntervalSince1970: t)) }

    /// A single moment, with the day when the view spans more than one.
    static func moment(_ t: Double, span: Double) -> String {
        let date = Date(timeIntervalSince1970: t)
        if span > 20 * 3600 || !Calendar.current.isDateInToday(date) { return "\(weekdayFormat.string(from: date)) \(time(t))" }
        return time(t)
    }

    /// A compact description of a time range, e.g. "14:05 – 15:05", "Sun 14:05 – 15:05", "Nov 23 – 30".
    static func range(_ a: Double, _ b: Double) -> String {
        let da = Date(timeIntervalSince1970: a), db = Date(timeIntervalSince1970: b)
        let cal = Calendar.current
        if cal.isDate(da, inSameDayAs: db) {
            let prefix = cal.isDateInToday(da) ? "" : weekdayFormat.string(from: da) + " "
            return "\(prefix)\(time(a)) – \(time(b))"
        }
        if b - a < 36 * 3600 { return "\(weekdayFormat.string(from: da)) \(time(a)) – \(time(b))" }
        return "\(dayFormat.string(from: da)) – \(dayFormat.string(from: db))"
    }

    // MARK: Hover legends

    /// The lane or strip under the pointer, or the one whose icon it is over.
    private var hoveredPart: PlotLegend? {
        if let icon = model.hoveredIcon { return icon }
        guard let y = model.hoverY, model.hover != nil else { return nil }
        for lane in Self.lanes where y >= lane.top && y <= lane.top + lane.height { return lane.legend }
        let pitch = PlotLayout.stripHeight + PlotLayout.stripGap
        let slack = PlotLayout.stripGap / 2
        for (index, strip) in Self.strips.enumerated() {
            let top = PlotLayout.stripsTop + CGFloat(index) * pitch
            if y >= top - slack && y <= top + PlotLayout.stripHeight + slack { return strip.legend }
        }
        return nil
    }

    /// The names of the legend entries that hold at the moment under the pointer. Empty when
    /// the pointer is over an icon (no moment), or nothing in that legend applies there.
    private func currentEntries(_ part: PlotLegend) -> Set<String> {
        guard model.hoveredIcon == nil, let t = model.hoverTime else { return [] }
        let series = model.series
        let point = series.point(near: t)
        switch part {
        case .cpu, .memory, .network:
            return []
        case .battery:
            guard let point else { return ["No data"] }
            return [point.onAC ? "On charger" : "On battery"]
        case .power:
            guard let column = series.power(at: t), column.watts != nil else { return [] }
            return [PlotColor.thermalNames[min(max(column.thermal, 0), 3)]]
        case .stayAwake: return point.map { $0.session ? ["Staying awake"] : ["Not staying awake"] } ?? ["No data"]
        case .lid: return point.map { $0.lidClosed ? ["Lid closed"] : ["Lid open"] } ?? ["No data"]
        case .powerMode:
            if series.sleeps.contains(where: { t >= $0.start && t <= $0.end }) { return ["Asleep"] }
            switch point?.mode {
            case 0: return ["Automatic"]
            case 1: return ["Low Power"]
            case 2: return ["High Power"]
            default: return ["No data"]
            }
        }
    }

    private enum Swatch { case block(Color), line(Color), dashes }

    /// The legend's swatch for a state that is off. It is stronger than
    /// `PlotColor.offBackground`, which the strips draw, so that the small swatch stays visible.
    private static let offSwatch = Color.primary.opacity(0.11)

    /// The colors (and line styles) of one lane or strip, and what each means.
    private func hoverLegend(_ part: PlotLegend) -> some View {
        let entries: [(name: String, swatch: Swatch)]
        switch part {
        case .battery:
            entries = [("On charger", .block(PlotColor.charger)), ("On battery", .block(PlotColor.onBattery))]
        case .cpu:
            let p = shownPoint ?? model.series.points.last
            // The total, then each kind of core in the color its layers are drawn in.
            entries = [("CPU \(percent(p?.cpu))", .line(Color.primary.opacity(0.8)))]
                + coreKinds(p).map { ("\($0.name) cores \(percent($0.percent))", .block($0.color)) }
        case .network:
            let p = networkPoint
            entries = [("Download \(Self.rate(p?.netIn))", .block(PlotColor.netDown)), ("Upload \(Self.rate(p?.netOut))", .block(PlotColor.netUp))]
        case .memory:
            // What the stacked areas are, with their sizes in gigabytes at the moment shown.
            let p = memoryPoint
            entries = [("Wired \(gigabytes(p?.wired)) GB", .block(PlotColor.memWired)), ("Apps \(gigabytes(p?.active)) GB", .block(PlotColor.memApp)),
                       ("Compressed \(gigabytes(p?.compressed)) GB", .block(PlotColor.memCompressed)),
                       ("Cached \(gigabytes(p?.inactive)) GB", .block(PlotColor.memCached)),
                       ("Swap \(gigabytes(shownSwap)) GB", .dashes)]
        case .power:
            entries = zip(PlotColor.thermalNames, PlotColor.thermal).map { ($0, .block($1)) }
        case .stayAwake: entries = [("Staying awake", .block(PlotColor.session)), ("Not staying awake", .block(Self.offSwatch))]
        case .lid: entries = [("Lid open", .block(PlotColor.lid)), ("Lid closed", .block(Self.offSwatch))]
        case .powerMode: entries = Self.powerStates.map { ($0.name, .block($0.color)) }
        }
        // The entries that are true at the moment under the pointer stand out: bright text and
        // a glowing swatch, with the rest dimmed, so it is clear what is being pointed at.
        let current = currentEntries(part)
        // One line, squeezed by shrinking its text if it has a lot in it. Hatching ("no data")
        // isn't listed: it explains itself, and leaving it out gives the real states more room.
        // (Memory is the exception: its five entries, each with a size, go on two lines. The
        // second line sits in the popup's bottom margin, so no space has to be reserved for it.)
        let rows = part == .memory ? [Array(entries.prefix(3)), Array(entries.dropFirst(3))] : [entries]
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: entries.count > 4 ? 5 : 8) {
                    ForEach(row, id: \.name) { entry in
                        let isCurrent = current.contains(entry.name)
                        HStack(spacing: 3) {
                            Group {
                                switch entry.swatch {
                                case .block(let color):
                                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 9, height: 6)
                                        .shadow(color: isCurrent ? color : .clear, radius: 3)
                                        .shadow(color: isCurrent ? color.opacity(0.7) : .clear, radius: 5)
                                case .line(let color):
                                    Capsule().fill(color).frame(width: 11, height: 1.5)
                                        .shadow(color: isCurrent ? color : .clear, radius: 3)
                                case .dashes:      // the dotted red swap line
                                    HStack(spacing: 2) {
                                        ForEach(0..<3, id: \.self) { _ in Circle().fill(PlotColor.swap).frame(width: 2, height: 2) }
                                    }
                                    .shadow(color: isCurrent ? PlotColor.swap : .clear, radius: 3)
                                }
                            }
                            Text(entry.name)
                                .fontWeight(isCurrent ? .semibold : .regular)
                                .foregroundColor(isCurrent ? Color.primary : Color.secondary)
                        }
                        .opacity(current.isEmpty || isCurrent ? 1 : 0.5)
                    }
                    Spacer(minLength: 0)
                }
                .frame(height: 11)
            }
        }
        .font(.system(size: 9.5))
        .lineLimit(1)
        .minimumScaleFactor(0.6)
        .frame(width: PlotLayout.plotWidth, alignment: .leading)
        .padding(.leading, PlotLayout.gutter)      // lined up with the lanes and strips it explains
    }

    private static let powerStates: [(name: String, color: Color)] = [
        ("Asleep", PlotColor.asleep), ("Low Power", PlotColor.lowPower),
        ("Automatic", PlotColor.autoPower), ("High Power", PlotColor.highPower),
    ]

    // MARK: Margin icons

    /// The column the icons describe: under the pointer, or the newest one.
    private var statePoint: PlotSeries.Point? { model.hoverTime == nil ? model.series.points.last : shownPoint }

    /// Each icon takes the color of its lane or strip at the moment being shown (the hovered
    /// moment, or now), so the margin is a live summary: the thermometer is the heat color, the
    /// battery is green or teal, the bolt is the power mode, and so on. CPU, memory and network
    /// have one color each.
    private func iconColor(_ part: PlotLegend) -> Color {
        let quiet = Color.primary.opacity(0.35)     // off, closed, or nothing recorded
        switch part {
        case .cpu: return PlotColor.cpu
        case .memory: return PlotColor.memApp
        case .network: return PlotColor.netDown
        case .power: return PlotColor.thermal[shownThermal]
        case .battery: return onCharger ? PlotColor.charger : PlotColor.onBattery
        case .stayAwake: return statePoint?.session == true ? PlotColor.session : quiet
        case .lid: return statePoint?.lidClosed == false ? PlotColor.lid : quiet
        case .powerMode:
            guard let point = statePoint else { return quiet }
            if let t = model.hoverTime, model.series.sleeps.contains(where: { t >= $0.start && t <= $0.end }) { return PlotColor.asleep }
            switch point.mode {
            case 0: return PlotColor.autoPower
            case 1: return PlotColor.lowPower
            case 2: return PlotColor.highPower
            default: return quiet
            }
        }
    }

    /// The lanes, top to bottom, each with its margin icon and hover legend.
    private static let lanes: [(legend: PlotLegend, symbol: String, label: String, top: CGFloat, height: CGFloat)] = [
        (.cpu, "cpu", "CPU use", 0, PlotLayout.laneHeight),
        (.memory, "memorychip", "Memory use", PlotLayout.memoryTop, PlotLayout.laneHeight),
        (.network, "arrow.up.arrow.down", "Network traffic", PlotLayout.networkTop, PlotLayout.laneHeight),
        (.power, "thermometer.medium", "Power draw, colored by heat", PlotLayout.powerTop, PlotLayout.laneHeight),
        (.battery, "battery.75percent", "Battery level, colored by power source", PlotLayout.batteryTop, PlotLayout.batteryHeight),
    ]

    /// The strips, top to bottom, in the order `PlotRenderer` draws them. The Stay Awake strip
    /// has no symbol name because its icon is the app's own cup.
    fileprivate static let strips: [(legend: PlotLegend, symbol: String?, label: String)] = [
        (.lid, "laptopcomputer", "Lid open or closed"),
        (.stayAwake, nil, "Staying awake"),
        (.powerMode, "bolt.fill", "Power mode"),
    ]

    private var icons: some View {
        VStack(spacing: PlotLayout.stripGap) {
            ForEach(Self.strips, id: \.legend) { strip in
                Group {
                    if let symbol = strip.symbol {
                        Image(systemName: symbol).font(.system(size: 10, weight: .medium))
                    } else {
                        CupIconView(steaming: true).frame(width: 12, height: 12)
                    }
                }
                .foregroundStyle(iconColor(strip.legend))
                .frame(width: PlotLayout.gutter - 4, height: PlotLayout.stripHeight)
                .contentShape(Rectangle())
                .onHover { hover(strip.legend, $0) }
                .accessibilityLabel(strip.label)
            }
        }
        .offset(y: PlotLayout.stripsTop)
        .overlay(alignment: .topLeading) {
            // The lanes' icons sit in the same margin. They are in an explicit top-aligned stack
            // because several views in an overlay are otherwise centered on each other, which
            // would put the shorter lanes' icons too low.
            ZStack(alignment: .topLeading) {
                ForEach(Self.lanes, id: \.legend) { lane in
                    Image(systemName: lane.symbol)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(iconColor(lane.legend))
                        // The battery and the memory chip stand upright (the system symbols lie on
                        // their sides), like the levels they sit beside, which fill from the bottom.
                        .rotationEffect(.degrees(lane.legend == .battery || lane.legend == .memory ? -90 : 0))
                        .frame(width: PlotLayout.gutter - 4, height: lane.height)
                        .contentShape(Rectangle())
                        .onHover { hover(lane.legend, $0) }
                        .accessibilityLabel(lane.label)
                        .offset(y: lane.top)
                }
            }
        }
    }

    /// Hovering an icon shows the legend of its lane or strip, the same as hovering the lane
    /// or strip itself.
    private func hover(_ part: PlotLegend, _ inside: Bool) {
        if inside { model.hoveredIcon = part } else if model.hoveredIcon == part { model.hoveredIcon = nil }
    }
}

// MARK: - Drawing

private struct PlotRenderer {
    let series: PlotSeries
    let hoverTime: Double?
    /// The Mac's installed memory in bytes, which is the full height of the memory lane.
    let totalMemory: Double
    var showAxisLabels = true

    private var x0: CGFloat { PlotLayout.gutter }
    private var w: CGFloat { PlotLayout.plotWidth }
    /// Half the width of one column.
    private var halfColumn: CGFloat { CGFloat(series.bucket / max(series.span, 1)) * w / 2 }

    private func x(_ t: Double) -> CGFloat {
        x0 + CGFloat((t - series.start) / max(series.span, 1)) * w
    }

    func draw(_ context: inout GraphicsContext) {
        // Sleep: a gray band through the full height. Lines break across it.
        for sleep in series.sleeps {
            let rect = CGRect(x: x(sleep.start), y: 0, width: max(1, x(sleep.end) - x(sleep.start)), height: PlotLayout.stripsBottom)
            context.fill(Path(rect), with: .color(Color.primary.opacity(0.07)))
        }
        drawAxis(&context)
        // Columns at the edges can reach slightly past the plot; keep the drawing inside it.
        var plot = context
        plot.clip(to: Path(CGRect(x: x0, y: -2, width: w, height: PlotLayout.stripsBottom + 4)))
        // The CPU lane's contents follow its rounded corners, like the other lanes.
        var cpuLane = plot
        cpuLane.clip(to: Path(roundedRect: CGRect(x: x0, y: 0, width: w, height: PlotLayout.laneHeight), cornerRadius: 3))
        drawCPU(&cpuLane)
        drawMemory(&context)
        drawNetwork(&plot)
        drawPower(&plot)
        drawBattery(&context)
        drawStrips(&context)
        // The hover line is drawn last, so it shows over every lane.
        if let t = hoverTime {
            var line = Path()
            line.move(to: CGPoint(x: x(t), y: 0))
            line.addLine(to: CGPoint(x: x(t), y: PlotLayout.stripsBottom))
            context.stroke(line, with: .color(Color.primary.opacity(0.4)), lineWidth: 0.75)
        }
    }

    // MARK: Shared pieces

    /// Splits the columns that pass `included` into runs with no gap between them (a gap is a
    /// sleep, the app not running, or a value that wasn't recorded).
    private func runs(where included: (PlotSeries.Point) -> Bool = { _ in true }) -> [[PlotSeries.Point]] {
        var out: [[PlotSeries.Point]] = []
        var current: [PlotSeries.Point] = []
        for p in series.points where included(p) {
            if let last = current.last, p.t - last.t > series.bucket * 2.5 {
                out.append(current)
                current = []
            }
            current.append(p)
        }
        if !current.isEmpty { out.append(current) }
        return out
    }

    /// The area between two lines across a run of columns, reaching half a column past each
    /// end. `lower` and `upper` hold the lines' positions at each column of the run.
    private func band(_ run: [PlotSeries.Point], lower: [CGFloat], upper: [CGFloat]) -> Path {
        var path = Path()
        guard let first = run.first, let last = run.last else { return path }
        let left = x(first.t) - halfColumn, right = x(last.t) + halfColumn
        let end = run.count - 1
        path.move(to: CGPoint(x: left, y: lower[0]))
        path.addLine(to: CGPoint(x: left, y: upper[0]))
        for (i, point) in run.enumerated() { path.addLine(to: CGPoint(x: x(point.t), y: upper[i])) }
        path.addLine(to: CGPoint(x: right, y: upper[end]))
        path.addLine(to: CGPoint(x: right, y: lower[end]))
        for (i, point) in run.enumerated().reversed() { path.addLine(to: CGPoint(x: x(point.t), y: lower[i])) }
        path.closeSubpath()
        return path
    }

    /// The time that column `index` owns. It reaches halfway to each neighbor, so consecutive
    /// columns always meet exactly, even across a column or two with no samples (a restart,
    /// say). Next to a real gap in the data it reaches half a column.
    private func extent(ofColumn index: Int) -> (from: Double, to: Double) {
        let points = series.points, t = points[index].t
        var from = t - series.bucket / 2, to = t + series.bucket / 2
        if index > 0, t - points[index - 1].t <= series.bucket * 2.5 { from = (points[index - 1].t + t) / 2 }
        if index + 1 < points.count, points[index + 1].t - t <= series.bucket * 2.5 { to = (t + points[index + 1].t) / 2 }
        return (from, to)
    }

    /// The part of the plot's width that the times `from` to `to` cover, or nil if none of it
    /// is in view.
    private func visibleSpan(_ from: Double, _ to: Double) -> (left: CGFloat, right: CGFloat)? {
        let left = max(x0, x(from)), right = min(x0 + w, x(to))
        return right > left ? (left, right) : nil
    }

    /// A rectangle over the times `from` to `to`, a hair wider than its span so that it
    /// overlaps its neighbors and no seam shows between them. Nil if none of it is in view.
    private func piece(_ from: Double, _ to: Double, y: CGFloat, height: CGFloat) -> CGRect? {
        visibleSpan(from, to).map { CGRect(x: $0.left - 0.4, y: y, width: $0.right - $0.left + 0.8, height: height) }
    }

    /// Diagonal hatching over the parts of `lane` that none of `known` covers, where nothing
    /// was recorded.
    private func hatchUnknown(_ context: GraphicsContext, lane: CGRect, known: [CGRect]) {
        var unknown = context
        unknown.clip(to: Path(roundedRect: lane, cornerRadius: 3))
        unknown.clip(to: everythingBut(known, in: lane), style: FillStyle(eoFill: true))
        var hatch = Path()
        var hx = lane.minX - lane.height
        while hx < lane.maxX {
            hatch.move(to: CGPoint(x: hx, y: lane.maxY))
            hatch.addLine(to: CGPoint(x: hx + lane.height, y: lane.minY))
            hx += 4
        }
        unknown.stroke(hatch, with: .color(Color.primary.opacity(0.28)), lineWidth: 0.8)
    }

    /// A path that, filled even-odd, covers `lane` except the horizontal spans of `known`.
    ///
    /// The spans are merged first. Neighboring pieces overlap slightly so no seam shows between
    /// them, and with an even-odd fill every overlap would flip back to "covered", letting the
    /// hatching for "no data" show through as fine stripes wherever there is data.
    private func everythingBut(_ known: [CGRect], in lane: CGRect) -> Path {
        var path = Path(lane)
        for (a, b) in mergedSpans(known) { path.addRect(CGRect(x: a, y: lane.minY, width: b - a, height: lane.height)) }
        return path
    }

    /// The horizontal extents of `rects`, with overlapping and touching ones joined.
    private func mergedSpans(_ rects: [CGRect]) -> [(CGFloat, CGFloat)] {
        var spans: [(CGFloat, CGFloat)] = []
        for r in rects.sorted(by: { $0.minX < $1.minX }) {
            if let last = spans.last, r.minX <= last.1 {
                spans[spans.count - 1].1 = max(last.1, r.maxX)
            } else {
                spans.append((r.minX, r.maxX))
            }
        }
        return spans
    }

    /// A small ringed dot marking a value under the pointer.
    private func marker(_ context: inout GraphicsContext, at center: CGPoint, color: Color) {
        let dot = CGRect(x: center.x - 2.5, y: center.y - 2.5, width: 5, height: 5)
        context.fill(Path(ellipseIn: dot.insetBy(dx: -1.2, dy: -1.2)), with: .color(Color(nsColor: .windowBackgroundColor)))
        context.fill(Path(ellipseIn: dot), with: .color(color))
    }

    /// A soft bright patch where the hover line at `x` crosses a filled area, kept inside `rect`.
    private func glow(_ context: GraphicsContext, x: CGFloat, within rect: CGRect) {
        var lit = context
        lit.clip(to: Path(rect))
        var segment = Path()
        segment.move(to: CGPoint(x: x, y: rect.minY))
        segment.addLine(to: CGPoint(x: x, y: rect.maxY))
        for (width, opacity) in [(12.0, 0.08), (7.0, 0.14), (3.5, 0.22), (1.5, 0.5)] {
            lit.stroke(segment, with: .color(Color.white.opacity(opacity)), lineWidth: width)
        }
    }

    // MARK: CPU lane

    private func drawCPU(_ context: inout GraphicsContext) {
        let h = PlotLayout.laneHeight
        func y(_ v: Double) -> CGFloat { h - CGFloat(min(max(v, 0), 100) / 100) * (h - 1) }

        // The faint rounded backing that every lane has.
        context.fill(Path(roundedRect: CGRect(x: x0, y: 0, width: w, height: h), cornerRadius: 3), with: .color(PlotColor.laneBackground))
        // A faint guide at 50%. (The backing's own edges mark 0% and 100%.)
        var guide = Path()
        guide.move(to: CGPoint(x: x0, y: y(50)))
        guide.addLine(to: CGPoint(x: x0 + w, y: y(50)))
        context.stroke(guide, with: .color(Color.primary.opacity(0.08)), style: StrokeStyle(lineWidth: 0.5, dash: [2, 3]))
        guard !series.points.isEmpty else {
            context.draw(Text("Collecting activity…").font(.system(size: 10)).foregroundColor(.secondary),
                         at: CGPoint(x: x0 + w / 2, y: h / 2))
            return
        }
        for run in runs() {
            let cpu = run.filter { $0.cpu != nil }
            guard let first = cpu.first else { continue }
            // One layer per core, stacked: each core's layer is as tall as its share of the
            // whole CPU, so the top of the stack is the total. Kinds of core are stacked
            // fastest first, in their own colors, with every other layer a little dimmer so
            // that neighbors can be told apart.
            let coreCount = first.cores?.count ?? 0
            let known = SystemInfo.coreGroups.reduce(0) { $0 + $1.cores.count } == coreCount
            let order: [(core: Int, kind: Int)] = known
                ? SystemInfo.coreGroups.enumerated().flatMap { kind, group in group.cores.map { ($0, kind) } }
                : (0..<coreCount).map { ($0, 0) }
            if coreCount > 0, cpu.allSatisfy({ $0.cores?.count == coreCount }) {
                var base = [Double](repeating: 0, count: cpu.count)
                for (position, entry) in order.enumerated() {
                    let top = zip(cpu, base).map { $1 + $0.cores![entry.core] / Double(coreCount) }
                    context.fill(band(cpu, lower: base.map(y), upper: top.map(y)),
                                 with: .color(PlotColor.cpuKind(entry.kind).opacity(position % 2 == 0 ? 0.62 : 0.40)))
                    base = top
                }
            } else {
                // No per-core breakdown for this stretch: the total as one area.
                context.fill(band(cpu, lower: cpu.map { _ in y(0) }, upper: cpu.map { y($0.cpu!) }),
                             with: .color(PlotColor.cpu.opacity(0.42)))
            }
            // The total, along the top of the stack.
            var total = Path()
            total.addLines(cpu.map { CGPoint(x: x($0.t), y: y($0.cpu!)) })
            context.stroke(total, with: .color(Color.primary.opacity(0.75)), lineWidth: 0.8)
        }
        // Hovering: a dot on the total at the column the readout shows.
        if let t = hoverTime, let point = series.point(near: t), let v = point.cpu {
            marker(&context, at: CGPoint(x: x(point.t), y: y(v)), color: PlotColor.cpu)
        }
    }

    // MARK: Memory lane

    /// What RAM is being used for, as stacked areas. From the bottom: wired (can't be moved
    /// out), app memory, compressed, and cached files; the empty space above the stack is free.
    /// The dotted red line is swap in use, on the same scale. A band along the top edge turns
    /// yellow or red while macOS reports memory pressure.
    private func drawMemory(_ context: inout GraphicsContext) {
        let top = PlotLayout.memoryTop, h = PlotLayout.laneHeight
        guard totalMemory > 0 else { return }
        func y(_ bytes: Double) -> CGFloat { top + h - CGFloat(min(max(bytes / totalMemory, 0), 1)) * (h - 1) }

        let lane = Path(roundedRect: CGRect(x: x0, y: top, width: w, height: h), cornerRadius: 3)
        context.fill(lane, with: .color(PlotColor.laneBackground))
        var plot = context
        plot.clip(to: lane)

        let layers: [(Color, (PlotSeries.Point) -> Double)] = [
            (PlotColor.memWired, { $0.wired ?? 0 }),
            (PlotColor.memApp, { $0.active ?? 0 }),
            (PlotColor.memCompressed, { $0.compressed ?? 0 }),
            (PlotColor.memCached, { $0.inactive ?? 0 }),
        ]
        for run in runs(where: { $0.wired != nil }) {
            var base = [Double](repeating: 0, count: run.count)
            for (color, value) in layers {
                let stacked = zip(run, base).map { $1 + value($0) }
                plot.fill(band(run, lower: base.map(y), upper: stacked.map(y)), with: .color(color))
                base = stacked
            }
        }

        // Swap in use: a dotted red line, once a minute.
        var swap = Path()
        var previous: Double?
        for column in series.power {
            guard let bytes = column.swap else { continue }
            let mid = (column.t0 + column.t1) / 2
            let pt = CGPoint(x: x(mid), y: y(bytes))
            if let previous, mid - previous <= series.powerBucket * 2.5 { swap.addLine(to: pt) } else { swap.move(to: pt) }
            previous = mid
        }
        plot.stroke(swap, with: .color(PlotColor.swap), style: StrokeStyle(lineWidth: 1.6, lineCap: .round, dash: [0.01, 3.2]))

        // Memory pressure: a band along the top edge, only while it is raised.
        for column in series.power {
            guard let level = column.pressure, level >= 2 else { continue }
            let rect = CGRect(x: x(column.t0), y: top, width: max(1, x(column.t1) - x(column.t0)), height: 3)
            plot.fill(Path(rect), with: .color(level >= 4 ? PlotColor.thermal[3] : Color(red: 0.96, green: 0.80, blue: 0.22)))
        }
    }

    // MARK: Network lane

    /// A round figure at or above `value`: 1, 2 or 5 times a power of ten.
    static func roundScale(_ value: Double) -> Double {
        let magnitude = pow(10, floor(log10(max(value, 1))))
        for step in [1.0, 2, 5, 10] where step * magnitude >= value { return step * magnitude }
        return 10 * magnitude
    }

    /// Download rises from the center line and upload hangs below it, both on one scale that
    /// fits the busiest moment in view.
    private func drawNetwork(_ context: inout GraphicsContext) {
        let top = PlotLayout.networkTop, h = PlotLayout.laneHeight
        let lane = Path(roundedRect: CGRect(x: x0, y: top, width: w, height: h), cornerRadius: 3)
        context.fill(lane, with: .color(PlotColor.laneBackground))
        var plot = context
        plot.clip(to: lane)
        let mid = top + h / 2
        var center = Path()
        center.move(to: CGPoint(x: x0, y: mid))
        center.addLine(to: CGPoint(x: x0 + w, y: mid))
        plot.stroke(center, with: .color(Color.primary.opacity(0.10)), lineWidth: 0.5)

        let scale = Self.roundScale(max(series.maxNet, 100_000))      // never finer than 100 KB/s
        let reach = h / 2 - 1.5
        func offset(_ rate: Double?) -> CGFloat { CGFloat(min(max((rate ?? 0) / scale, 0), 1)) * reach }
        for run in runs() {
            // Stretches with traffic recorded; a column without it breaks the areas.
            var stretch: [PlotSeries.Point] = []
            func flush() {
                let baseline = stretch.map { _ in mid }
                plot.fill(band(stretch, lower: baseline, upper: stretch.map { mid - offset($0.netIn) }), with: .color(PlotColor.netDown.opacity(0.75)))
                plot.fill(band(stretch, lower: baseline, upper: stretch.map { mid + offset($0.netOut) }), with: .color(PlotColor.netUp.opacity(0.75)))
                stretch = []
            }
            for point in run {
                if point.netIn != nil { stretch.append(point) } else { flush() }
            }
            flush()
        }
        if let t = hoverTime, let point = series.point(near: t), let received = point.netIn, let sent = point.netOut {
            marker(&context, at: CGPoint(x: x(point.t), y: mid - offset(received)), color: PlotColor.netDown)
            marker(&context, at: CGPoint(x: x(point.t), y: mid + offset(sent)), color: PlotColor.netUp)
        }
    }

    // MARK: Power lane

    private func drawPower(_ context: inout GraphicsContext) {
        let top = PlotLayout.powerTop, h = PlotLayout.laneHeight
        let lane = CGRect(x: x0, y: top, width: w, height: h)
        context.fill(Path(roundedRect: lane, cornerRadius: 3), with: .color(PlotColor.laneBackground))

        let inner = h - 4
        let scale = max(10, (series.maxWatts / 10).rounded(.up) * 10)
        func height(_ watts: Double) -> CGFloat { max(1, CGFloat(min(watts / scale, 1)) * inner) }
        func color(_ column: PlotSeries.Power) -> Color { PlotColor.thermal[min(max(column.thermal, 0), 3)] }
        for column in series.power {
            guard let watts = column.watts else { continue }
            let left = x(column.t0), right = x(column.t1)
            let gap: CGFloat = right - left > 3 ? 0.5 : 0
            let rect = CGRect(x: left + gap, y: top + h - height(watts), width: max(0.75, right - left - gap * 2), height: height(watts))
            context.fill(Path(rect), with: .color(color(column)))
        }

        // Hovering: outline the column under the pointer, so it is clear which minute the
        // readout's watts and heat refer to.
        if let t = hoverTime, let column = series.power(at: t), let watts = column.watts {
            let left = x(column.t0), right = x(column.t1)
            let rect = CGRect(x: left, y: top + h - height(watts), width: max(1.5, right - left), height: height(watts))
            context.fill(Path(rect), with: .color(color(column)))
            context.stroke(Path(rect.insetBy(dx: -0.5, dy: -0.5)), with: .color(Color.primary.opacity(0.9)), lineWidth: 1)
        }
    }

    // MARK: Battery lane

    /// The battery level as a filled area, colored by the power source: green while on the
    /// charger, teal while running on battery, and dimmer while asleep. Where nothing
    /// was recorded the lane is hatched. On a Mac with no battery the area is simply full height.
    private func drawBattery(_ context: inout GraphicsContext) {
        let top = PlotLayout.batteryTop, h = PlotLayout.batteryHeight
        let lane = CGRect(x: x0, y: top, width: w, height: h)
        let inner = h - 3

        // Battery level is read once a minute; each CPU-sized column takes the nearest reading.
        let readings: [(t: Double, level: Double)] = series.power.compactMap { c in c.battery.map { ((c.t0 + c.t1) / 2, $0) } }
        func level(at t: Double) -> Double? {
            guard !readings.isEmpty else { return 100 }      // no battery: the lane is all state
            guard let nearest = readings.min(by: { abs($0.t - t) < abs($1.t - t) }),
                  abs(nearest.t - t) <= series.powerBucket * 2.5 else { return nil }
            return nearest.level
        }
        /// A rectangle from the bottom of the lane up to `level`, over the times `from` to `to`.
        func filled(_ from: Double, _ to: Double, level: Double) -> CGRect? {
            let height = max(2, CGFloat(min(max(level, 0), 100) / 100) * inner)
            return piece(from, to, y: top + h - height, height: height)
        }

        // One rectangle per column with a known level.
        var columns: [(rect: CGRect, onAC: Bool)] = []
        for (index, point) in series.points.enumerated() {
            let owned = extent(ofColumn: index)
            guard let value = level(at: point.t), let rect = filled(owned.from, owned.to, level: value) else { continue }
            columns.append((rect, point.onAC))
        }
        // Asleep: the level the battery had going in (or coming out).
        let sleeping = series.sleeps.compactMap { sleep in
            filled(sleep.start, sleep.end, level: level(at: sleep.start) ?? level(at: sleep.end) ?? 100)
        }

        // No data: hatching wherever no column and no sleep covers the lane.
        let known = columns.map(\.rect) + sleeping
        hatchUnknown(context, lane: lane, known: known)

        var inside = context
        inside.clip(to: Path(roundedRect: lane, cornerRadius: 3))
        // The plain background where there is data, then the filled level over it.
        //
        // The columns overlap their neighbors slightly, and these fills are translucent. Filled
        // one at a time, every overlap would be painted twice and come out as a darker stripe:
        // a dithered look across the whole lane. So each color is collected into one path and
        // filled once, which paints every point exactly once however the pieces overlap.
        var background = Path()
        for span in mergedSpans(known) {
            background.addRect(CGRect(x: span.0, y: top, width: span.1 - span.0, height: h))
        }
        inside.fill(background, with: .color(PlotColor.laneBackground))
        var asleepLevel = Path(), chargerLevel = Path(), batteryLevel = Path()
        for r in sleeping { asleepLevel.addRect(r) }
        for c in columns { if c.onAC { chargerLevel.addRect(c.rect) } else { batteryLevel.addRect(c.rect) } }
        inside.fill(asleepLevel, with: .color(PlotColor.onBattery.opacity(0.45)))
        inside.fill(batteryLevel, with: .color(PlotColor.onBattery))
        inside.fill(chargerLevel, with: .color(PlotColor.charger))

        // Hovering: light up the level under the pointer, as the strips do.
        if let t = hoverTime, let hit = known.first(where: { x(t) >= $0.minX && x(t) <= $0.maxX }) {
            glow(inside, x: x(t), within: CGRect(x: x0, y: hit.minY, width: w, height: hit.height))
        }
    }

    // MARK: State strips

    private func drawStrips(_ context: inout GraphicsContext) {
        /// The times of the columns that pass `flag`, with neighboring columns joined.
        func intervals(_ flag: (PlotSeries.Point) -> Bool) -> [(Double, Double)] {
            var out: [(Double, Double)] = []
            for (index, point) in series.points.enumerated() where flag(point) {
                let owned = extent(ofColumn: index)
                if let last = out.last, owned.from <= last.1 + series.bucket * 0.01 {
                    out[out.count - 1].1 = owned.to
                } else {
                    out.append((owned.from, owned.to))
                }
            }
            return out
        }
        /// One strip. `filled` holds its colored stretches. `off` holds the stretches where it
        /// has data but nothing to show: the app was running and the state was off (for the lid
        /// strip, the lid was closed). Those get the plain off background. Anywhere else is "no
        /// data" (the app wasn't running, or the value wasn't recorded) and is hatched, so it
        /// reads as an exception and can't be mistaken for a state.
        struct Strip {
            var filled: [(color: Color, from: Double, to: Double)]
            var off: [(Double, Double)] = []
        }
        // The last strip is the power state: gray while asleep, then Low Power, Automatic and
        // High Power in their colors.
        let asleep = series.sleeps.map { (color: PlotColor.asleep, from: $0.start, to: $0.end) }
        let low = intervals { $0.mode == 1 }.map { (color: PlotColor.lowPower, from: $0.0, to: $0.1) }
        let auto = intervals { $0.mode == 0 }.map { (color: PlotColor.autoPower, from: $0.0, to: $0.1) }
        let high = intervals { $0.mode == 2 }.map { (color: PlotColor.highPower, from: $0.0, to: $0.1) }
        let rows: [Strip] = [
            Strip(filled: intervals { !$0.lidClosed }.map { (PlotColor.lid, $0.0, $0.1) }, off: intervals { $0.lidClosed }),
            Strip(filled: intervals { $0.session }.map { (PlotColor.session, $0.0, $0.1) }, off: intervals { !$0.session }),
            Strip(filled: auto + low + high + asleep),
        ]
        for (index, row) in rows.enumerated() {
            let y = PlotLayout.stripsTop + CGFloat(index) * (PlotLayout.stripHeight + PlotLayout.stripGap)
            let track = CGRect(x: x0, y: y, width: w, height: PlotLayout.stripHeight)
            func span(_ from: Double, _ to: Double) -> CGRect? { piece(from, to, y: y, height: track.height) }
            /// A colored stretch, wide enough to see however brief it was.
            func stretch(_ from: Double, _ to: Double) -> CGRect? {
                visibleSpan(from, to).map { CGRect(x: $0.left, y: y, width: max(1.5, $0.right - $0.left), height: track.height) }
            }
            let off = row.off.compactMap { span($0.0, $0.1) }
            // No data: hatching wherever the strip has neither a colored stretch nor an off one.
            hatchUnknown(context, lane: track, known: row.filled.compactMap { span($0.from, $0.to) } + off)
            // Stretches are plain rectangles, so neighboring states meet with no gap or notch;
            // the strip as a whole has the rounded ends, by clipping to the track's shape.
            var inside = context
            inside.clip(to: Path(roundedRect: track, cornerRadius: 3))
            for rect in off { inside.fill(Path(rect), with: .color(PlotColor.offBackground)) }
            for filled in row.filled {
                guard let rect = stretch(filled.from, filled.to) else { continue }
                // A hair of overlap, so the soft edges of two neighbors don't let the track
                // show through as a seam between them.
                inside.fill(Path(rect.insetBy(dx: -0.4, dy: 0)), with: .color(filled.color))
            }
            // Hovering: where the pointer's moment falls inside a colored stretch, that stretch
            // lights up where the line crosses it.
            if let t = hoverTime, let filled = row.filled.last(where: { t >= $0.from && t <= $0.to }),
               let rect = stretch(filled.from, filled.to) {
                glow(inside, x: x(t), within: rect)
            }
        }
    }

    // MARK: Time axis

    private static let steps: [Double] = [60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400, 2 * 86400, 7 * 86400]

    private func drawAxis(_ context: inout GraphicsContext) {
        guard series.span > 1 else { return }
        let step = Self.steps.first { series.span / $0 <= 4.5 } ?? Self.steps.last!
        // Ticks fall on round local times (the hour, midnight), which are not always round in UTC.
        let offset = Double(TimeZone.current.secondsFromGMT(for: Date(timeIntervalSince1970: series.end)))
        var t = ((series.start + offset) / step).rounded(.up) * step - offset
        var lastLabelEnd = -CGFloat.infinity
        while t <= series.end {
            defer { t += step }
            let px = x(t)
            var tick = Path()
            tick.move(to: CGPoint(x: px, y: 0))
            tick.addLine(to: CGPoint(x: px, y: PlotLayout.stripsBottom))
            context.stroke(tick, with: .color(Color.primary.opacity(0.06)), lineWidth: 0.5)

            guard showAxisLabels else { continue }
            let label = step >= 86400 ? ActivityPlot.dayFormat.string(from: Date(timeIntervalSince1970: t)) : ActivityPlot.time(t)
            let text = context.resolve(Text(label).font(.system(size: 9)).foregroundColor(.secondary))
            let size = text.measure(in: CGSize(width: 200, height: 20))
            let center = min(max(px, x0 + size.width / 2), x0 + w - size.width / 2)
            guard center - size.width / 2 > lastLabelEnd + 6 else { continue }
            lastLabelEnd = center + size.width / 2
            context.draw(text, at: CGPoint(x: center, y: PlotLayout.axisTop + PlotLayout.axisHeight / 2))
        }
    }
}

// MARK: - Pointer, scroll and pinch

/// Sits over the plot and turns trackpad and mouse input into hover, scroll and zoom:
///  - pinch zooms around the pointer; two-finger horizontal scroll moves through time;
///  - with a mouse, the wheel scrolls, and Option or Command plus the wheel zooms.
private struct PlotEvents: NSViewRepresentable {
    let model: PlotModel

    func makeNSView(context: Context) -> EventView {
        let view = EventView()
        view.model = model
        return view
    }

    func updateNSView(_ view: EventView, context: Context) { view.model = model }

    final class EventView: NSView {
        weak var model: PlotModel?
        private var tracking: NSTrackingArea?

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(area)
            tracking = area
        }

        private func fraction(_ event: NSEvent) -> Double {
            guard bounds.width > 0 else { return 1 }
            let p = convert(event.locationInWindow, from: nil)
            return Double(min(max(p.x / bounds.width, 0), 1))
        }

        /// Distance from the top of the plot (AppKit measures from the bottom).
        private func top(_ event: NSEvent) -> CGFloat {
            bounds.height - convert(event.locationInWindow, from: nil).y
        }

        override func mouseEntered(with event: NSEvent) { model?.hover = fraction(event); model?.hoverY = top(event) }
        override func mouseMoved(with event: NSEvent) { model?.hover = fraction(event); model?.hoverY = top(event) }
        override func mouseExited(with event: NSEvent) { model?.hover = nil; model?.hoverY = nil }

        override func scrollWheel(with event: NSEvent) {
            guard let model, bounds.width > 0 else { return }
            let precise = event.hasPreciseScrollingDeltas
            if !event.modifierFlags.intersection([.option, .command]).isEmpty {
                model.zoom(by: exp(Double(event.scrollingDeltaY) * (precise ? 0.01 : 0.12)), at: fraction(event))
                return
            }
            let dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
            // A trackpad scrolls time with a horizontal swipe; a plain mouse wheel has only
            // vertical movement, so that scrolls time instead.
            let delta = abs(dx) >= abs(dy) ? dx : (precise ? 0 : dy)
            guard delta != 0 else { return }
            model.pan(by: delta * (precise ? 1 : 12) / Double(bounds.width))
            model.hover = fraction(event)
        }

        override func magnify(with event: NSEvent) {
            model?.zoom(by: 1 + Double(event.magnification), at: fraction(event))
        }

        // A click anywhere on the plot opens the detail window.
        private var pressedAt: NSPoint?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { pressedAt = event.locationInWindow }
        override func mouseUp(with event: NSEvent) {
            defer { pressedAt = nil }
            guard let from = pressedAt else { return }
            let to = event.locationInWindow
            if abs(to.x - from.x) < 4, abs(to.y - from.y) < 4 { model?.onOpenDetail?() }
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .pointingHand) }
    }
}

// MARK: - Settings row

/// "Keep history": how long samples and the event history stay in the journal.
struct RetentionRow: View {
    @ObservedObject var store: ActivityStore

    var body: some View {
        HStack {
            // The title gives way (and shrinks a little if it must); the options never truncate.
            Text("Keep history").font(.system(size: 13))
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 8)
            SegmentedPill(options: ActivityStore.retentionChoices.map { "\($0) days" }, selection: Binding(
                get: { ActivityStore.retentionChoices.firstIndex(of: store.retentionDays) ?? 1 },
                set: { store.setRetention(days: ActivityStore.retentionChoices[$0]) }))
                .fixedSize()
                .layoutPriority(1)
        }
    }
}
