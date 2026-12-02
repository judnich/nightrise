import AppKit
import SwiftUI
import NightriseCore

/// The range in view and the data for it.
@MainActor
final class DetailModel: ObservableObject {
    static let minSpan: TimeInterval = 120
    static let presets: [(label: String, span: TimeInterval)] = [
        ("5m", 300), ("15m", 900), ("1h", 3600), ("6h", 6 * 3600), ("24h", 24 * 3600), ("7d", 7 * 86400), ("30d", 30 * 86400),
    ]

    let store: ActivityStore
    /// Announces the changes that come with every frame of a scroll or a zoom: where the view
    /// is, and what is loaded. Only the views that must follow frame by frame observe it (the
    /// plots' position, the axis, the crosshair); everything else observes the model itself,
    /// which changes far less often.
    let motion = DetailMotion()
    private(set) var span: TimeInterval = 3600 { willSet { motion.objectWillChange.send() } }
    /// The right edge of the view, or nil when it follows the present.
    private(set) var end: Double? { willSet { motion.objectWillChange.send() } }
    /// The read on screen, which covers the view and as much again on either side.
    private(set) var current = DetailRead() { willSet { motion.objectWillChange.send() } }
    /// Each open lane's plot of `current`; see `DetailLanePlot`.
    private(set) var images: [DetailLane: DetailLaneImage] = [:]
    /// Counts the drawings, so the scale labels know when to draw again.
    private(set) var revision = 0
    /// The part of `current` in view, for the summary tiles and the readouts. It follows the
    /// view a few times a second, where the plots follow it every frame.
    @Published private(set) var series = DetailSeries() { didSet { refreshForecast(); syncPowerSource() } }
    /// Whether the Mac is on the charger right now, while the view follows the present. Nil when
    /// it shows the past, where the readings in view say.
    @Published private(set) var liveOnAC: Bool?
    private let power = PowerMonitor()
    private var observers: [Any] = []
    /// The battery outlook as of the end of the range in view.
    @Published private(set) var forecast: BatteryForecast.Outlook?
    private var forecastTime = 0.0
    /// The lanes folded down to their title.
    @Published private(set) var collapsed: Set<DetailLane>
    /// How much taller the window would have to be to show every lane at its normal height,
    /// as the view last measured it. The window's owner uses it to open the window tall enough.
    var shortfall: CGFloat = 0
    /// Set while the window is hidden behind others or minimized: nothing is read then.
    var occluded = false { didSet { if !occluded, oldValue, isLive { reload() } } }

    /// How far the one journal read allowed at a time has come.
    private enum ReadPhase {
        case idle
        /// The journal has been asked and hasn't answered.
        case reading
        /// The answer is staged and being drawn.
        case drawing
    }
    private var phase = ReadPhase.idle {
        willSet { if (newValue == .idle) != (phase == .idle) { motion.objectWillChange.send() } }
    }
    /// Whether a read was asked for while another was under way.
    private var readAgain = false
    private var lastRead = 0.0
    /// The read being drawn into images, which replaces `current` when every lane is done.
    private var staged: DetailRead?
    /// Numbers the drawings, so that one a newer drawing has overtaken can stop.
    private var drawJob = 0
    /// The sizes the images are drawn for.
    private var layout = DetailLaneLayout()
    private var columns = 600
    private let summary = Debounce()
    private let zoomRead = Debounce()
    private var timer: Timer?
    private var visible = false
    private static let collapsedKey = "detailCollapsedLanes"

    init(store: ActivityStore) {
        self.store = store
        collapsed = Set((UserDefaults.standard.stringArray(forKey: Self.collapsedKey) ?? []).compactMap(DetailLane.init(rawValue:)))
        // Something happened (the charger went on or off, a session started, the lid closed):
        // show it now, not when the next read happens to come round.
        observers.append(power.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.eventHappened() } }
        })
        observers.append(DistributedNotificationCenter.default().addObserver(forName: UtilizationApp.eventNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.eventHappened() }
        })
    }

    private let afterEvent = Debounce()

    private func eventHappened() {
        syncPowerSource()
        guard visible, isLive, !occluded else { return }
        forecastTime = 0
        reload()
        // Once more when the first reading taken after the event has been written.
        afterEvent.schedule(after: 6) { [weak self] in
            guard let self, self.visible, self.isLive, !self.occluded else { return }
            self.forecastTime = 0
            self.reload()
        }
    }

    private func syncPowerSource() {
        let now: Bool? = isLive && power.hasBattery ? power.isOnACPower : nil
        if liveOnAC != now { liveOnAC = now }
    }

    /// Works the outlook out again once the view's end has moved on by half a minute.
    private func refreshForecast() {
        let time = min(series.end, Date().timeIntervalSince1970)
        guard abs(time - forecastTime) >= 30 else { return }
        forecastTime = time
        store.loadForecast(asOf: time) { [weak self] outlook in
            guard let self, self.forecastTime == time else { return }
            if self.forecast != outlook { self.forecast = outlook }
        }
    }

    var isLive: Bool { end == nil }
    var maxSpan: TimeInterval { store.retention }
    /// What `current` holds, from the journal.
    var loaded: DetailSeries { current.series }
    /// Whether the journal is being read, or its answer drawn.
    var showsProgress: Bool { phase != .idle }
    /// The range being asked for (what is loaded may still be the previous one).
    var range: (start: Double, end: Double) {
        let right = end ?? Date().timeIntervalSince1970
        return (right - span, right)
    }
    /// The moment at `fraction` of the way across the view.
    func time(at fraction: Double) -> Double {
        let r = range
        return r.start + (r.end - r.start) * fraction
    }

    func setVisible(_ on: Bool) {
        guard on != visible else { return }
        visible = on
        timer?.invalidate(); timer = nil
        if on {
            reload()
            // Following the present: read again once there is a new column to show (never
            // more than once in 5 seconds, and at least once a minute), and only while the
            // window can be seen.
            let t = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, self.isLive, !self.occluded else { return }
                    let due = min(max(self.loaded.bucket, 5), 60) - 1
                    if Date().timeIntervalSince1970 - self.lastRead >= due { self.reload() }
                }
            }
            t.tolerance = 1
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    /// The lanes' sizes (or the appearance) changed. A new width means a new number of
    /// columns, so the journal is read again; anything else only needs the images redrawn.
    func setLayout(_ new: DetailLaneLayout) {
        guard new != layout else { return }
        layout = new
        let wanted = max(100, Int(new.width / 1.5))
        if wanted != columns {
            columns = wanted
            reload()
        } else if let staged {
            draw(staged)
        } else if loaded.count > 0 {
            draw(current)
        }
    }

    // MARK: Reading and drawing

    private var wantedBucket: Double { DetailHistory.bucket(forSpan: span, columns: columns) }

    /// Reads the view from the journal again. One read runs at a time, from the request until
    /// its answer is on screen; a request made meanwhile is answered with a fresh read after it.
    func reload() {
        guard visible else { return }
        guard phase == .idle else { readAgain = true; return }
        zoomRead.cancel()
        phase = .reading
        readAgain = false
        let r = range, bucket = wantedBucket, viewSpan = span
        let now = Date().timeIntervalSince1970
        let readEnd = min(r.end + viewSpan, now)
        let toNow = r.end + viewSpan >= now
        // Following the present, only a little history beyond the view is kept: it is read and
        // drawn again every few seconds, and more is fetched as soon as the view moves back.
        let before = isLive ? viewSpan / 4 : viewSpan
        store.loadDetail(start: r.start - before, end: readEnd, columns: columns, bucket: bucket) { [weak self] series in
            guard let self else { return }
            self.lastRead = Date().timeIntervalSince1970
            let inView = series.columns(from: r.start, to: r.end)
            self.phase = .drawing
            self.draw(DetailRead(series: series, viewSpan: viewSpan, toNow: toNow, focus: inView.isEmpty ? 0..<series.count : inView))
        }
    }

    /// Draws every open lane of `next` into an image, one lane per turn of the run loop so
    /// that a scroll in progress never waits on more than one, then shows them all at once.
    private func draw(_ next: DetailRead) {
        staged = next
        drawJob += 1
        let job = drawJob, layout = self.layout
        let lanes = DetailLane.shown.filter { layout.heights[$0] != nil }
        var done: [DetailLane: DetailLaneImage] = [:]
        func step(_ index: Int) {
            guard job == drawJob else { return }   // a newer read or layout took over
            guard index < lanes.count, layout.width > 0, next.series.count > 0 else {
                show(next, images: done)
                return
            }
            let lane = lanes[index]
            done[lane] = Self.image(of: lane, read: next, layout: layout)
            DispatchQueue.main.async { step(index + 1) }
        }
        step(0)
    }

    private func show(_ next: DetailRead, images drawn: [DetailLane: DetailLaneImage]) {
        images = drawn
        revision += 1
        current = next
        staged = nil
        // The summary follows at once unless the view is moving, when it is already due to
        // follow as soon as the movement stops.
        if !summary.isPending { series = inView }
        // A redraw for a new layout can finish while the journal is still being read, and
        // that read stays under way. Only the drawing of a read's own answer completes it.
        guard phase == .drawing else { return }
        phase = .idle
        if readAgain, visible { reload() }
    }

    private static func image(of lane: DetailLane, read: DetailRead, layout: DetailLaneLayout) -> DetailLaneImage? {
        let width = layout.width * CGFloat(read.series.span / max(read.viewSpan, 1))
        guard let height = layout.heights[lane], width >= 1, height >= 1 else { return nil }
        let content = Canvas { context, size in
            DetailPainter(series: read.series, size: size, focus: read.focus).draw(lane, in: &context)
        }
        .frame(width: width, height: height)
        .environment(\.colorScheme, layout.dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        // No wider than a texture can be.
        renderer.scale = min(layout.scale, 16_000 / width)
        return renderer.cgImage.map { DetailLaneImage(image: $0, scale: renderer.scale) }
    }

    private var inView: DetailSeries {
        guard loaded.count > 0 else { return loaded }
        let r = range
        return loaded.slice(start: r.start, end: r.end)
    }

    /// Whether the view has moved close enough to an edge of what is loaded that more is needed.
    private var nearEdge: Bool {
        let r = range
        return loaded.count == 0 || r.start - loaded.start < (isLive ? 0 : span / 2) || (!current.toNow && loaded.end - r.end < span / 2)
    }

    /// Where a plot drawn from `current` goes in a lane `width` points wide: the width to draw
    /// it at, how far to stretch that sideways, and where its left edge sits.
    func placement(width: CGFloat) -> (natural: CGFloat, scale: CGFloat, offset: CGFloat) {
        guard loaded.count > 0, loaded.span > 0, current.viewSpan > 0 else { return (width, 1, 0) }
        return (width * CGFloat(loaded.span / current.viewSpan), CGFloat(current.viewSpan / span), CGFloat((loaded.start - range.start) / span) * width)
    }

    // MARK: Moving through time

    private func set(span newSpan: TimeInterval, end newEnd: Double?) {
        let now = Date().timeIntervalSince1970
        span = min(max(newSpan, Self.minSpan), maxSpan)
        if let newEnd, newEnd < now - 1 { end = max(newEnd, now - maxSpan + span) } else { end = nil }
        // The summary waits for the view to hold still, so that it doesn't hold up a scroll
        // or a zoom in progress.
        summary.schedule { [weak self] in
            guard let self else { return }
            self.series = self.inView
        }
        if nearEdge {
            reload()
        } else if abs(span - current.viewSpan) > 0.5 || loaded.bucket != wantedBucket {
            // A zoom stretches what is drawn; the read at the new scale waits until the zoom
            // pauses, since drawing everything again mid-gesture would make it stutter.
            zoomRead.schedule { [weak self] in self?.reload() }
        }
    }

    func select(span: TimeInterval) { set(span: span, end: end) }

    /// Zooms by `factor` (above 1 zooms in), keeping the moment at `fraction` across the plot fixed.
    func zoom(by factor: Double, at fraction: Double) {
        let anchor = time(at: fraction)
        let newSpan = min(max(span / factor, Self.minSpan), maxSpan)
        set(span: newSpan, end: anchor + newSpan * (1 - fraction))
    }

    /// Moves the view by `fraction` of its width; positive moves back in time.
    func pan(by fraction: Double) {
        set(span: span, end: range.end - span * fraction)
    }

    /// Zooms to the stretch between two moments. One shorter than the narrowest view ends up
    /// in the middle of it.
    func zoom(to a: Double, _ b: Double) {
        let lower = min(a, b), upper = max(a, b)
        guard upper - lower >= 1 else { return }
        let newSpan = max(upper - lower, Self.minSpan)
        set(span: newSpan, end: (lower + upper) / 2 + newSpan / 2)
    }

    /// Back to the last hour, following the present.
    func reset() { set(span: 3600, end: nil) }
    func goLive() { set(span: span, end: nil) }
    var isDefault: Bool { isLive && abs(span - 3600) < 1 }

    func toggle(_ lane: DetailLane) {
        if collapsed.contains(lane) { collapsed.remove(lane) } else { collapsed.insert(lane) }
        UserDefaults.standard.set(collapsed.map(\.rawValue), forKey: Self.collapsedKey)
    }
}

/// See `DetailModel.motion`.
final class DetailMotion: ObservableObject {}

/// One read of the journal, as the lanes draw it.
struct DetailRead {
    var series = DetailSeries()
    /// How much time the view showed when this was read. The drawing is made for this width
    /// and stretched until a read at the new width arrives.
    var viewSpan: TimeInterval = 3600
    /// Whether the series reaches the present, so there is nothing later to read.
    var toNow = false
    /// The columns that were in view when this was read; see `DetailPainter.focus`.
    var focus = 0..<0
}

/// A lane's plot as an image, and the scale it was drawn at.
struct DetailLaneImage {
    let image: CGImage
    let scale: CGFloat
}

/// What the lanes' images are drawn for: each open lane's height, the plots' width, and how
/// the screen shows them.
struct DetailLaneLayout: Equatable {
    var width: CGFloat = 0
    var heights: [DetailLane: CGFloat] = [:]
    var dark = true
    var scale: CGFloat = 2
}

/// Runs an action once it has gone a moment without being asked for again. Each request
/// takes the place of the one before.
@MainActor
final class Debounce {
    private var work: DispatchWorkItem?

    /// Whether an action is waiting to run.
    var isPending: Bool { work != nil }

    func schedule(after delay: TimeInterval = 0.15, _ action: @escaping @MainActor () -> Void) {
        work?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.work = nil
                action()
            }
        }
        work = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    func cancel() {
        work?.cancel()
        work = nil
    }
}
