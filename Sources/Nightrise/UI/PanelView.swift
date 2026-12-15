import SwiftUI
import AppKit
import NightriseCore

/// Root of the drop-down panel: shows the main page or Settings.
struct PanelView: View {
    static let width: CGFloat = 320
    @EnvironmentObject var controller: AwakeController

    var body: some View {
        VStack(spacing: 0) {
            if controller.loginItemOff {
                // Nothing else is offered until "Open at login" is back on.
                LoginItemPage()
            } else {
                switch controller.page {
                case .main: MainPage()
                case .settings: SettingsPage()
                }
            }
        }
        .frame(width: Self.width)
        // Always lay out at the content's natural height, pinned to the top. Without this, the
        // first frame after a page switch is laid out in the old (shorter) window and text that
        // may shrink to fit gets squeezed, then pops back when the window grows.
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxHeight: .infinity, alignment: .top)
    }
}

// MARK: - Main page

/// Header with the on/off switch, the duration picker or timer, and the summary card.
struct MainPage: View {
    @EnvironmentObject var controller: AwakeController

    private let presetRows: [[(String, Int?)]] = [
        [("15m", 15), ("30m", 30), ("1h", 60), ("2h", 120)],
        [("4h", 240), ("8h", 480), ("12h", 720), ("∞", nil)],
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if controller.endDate == nil { warnings }
            // Only this section changes when toggling, with a crossfade. An indefinite session
            // shows the same picker as Off (picking one sets that limit from now). A timed
            // session shows the timer, which is a little shorter, so the panel resizes with it.
            ZStack(alignment: .topLeading) {
                if controller.endDate != nil {
                    timerControls.transition(.opacity)
                } else {
                    startControls.transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: controller.endDate != nil)
            ModeSummary()
            // The second section. It can be folded down to its header, and the panel resizes
            // when it is.
            if controller.showActivityPlot {
                Divider()
                ActivityPlot(model: controller.plot, store: controller.activity)
            }
        }
        .padding(16)
    }

    @ViewBuilder private var warnings: some View {
        let slots = Slot.allCases.filter { controller.settings[$0]?.warning == true }
        if controller.nearBatteryCutoff || controller.batteryEndsFirst != nil || !slots.isEmpty {
            VStack(spacing: 6) {
                if controller.nearBatteryCutoff {
                    warningCard("Battery at \(controller.power.batteryPercent ?? 0)%",
                                "Stay Awake turns off below \(controller.batteryCutoffPercent)% and your Mac can sleep. Plug in to keep it going.")
                } else if let lasts = controller.batteryEndsFirst {
                    let cutoff = controller.batteryCutoffPercent
                    warningCard("Battery may only last \(lasts.compactString)",
                                cutoff > 0
                                    ? "Battery is projected to reach \(cutoff)% and turn Stay Awake off before the timer ends. Plug in to prevent this."
                                    : "Battery is projected to run out before the timer ends. Plug in to prevent this.")
                }
                ForEach(slots, id: \.self) { slot in
                    if let status = controller.settings[slot] {
                        let notice = status.notice(for: slot)
                        warningCard(notice.title, notice.message, icon: "exclamationmark.triangle.fill",
                                    dismiss: status.unresolved ? nil : slot)
                    }
                }
            }
        }
    }

    private func warningCard(_ title: String, _ message: String, icon: String = "battery.25percent",
                             dismiss: Slot? = nil) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold))
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if let dismiss {
                Button { controller.acknowledgeChange(dismiss) } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Dismiss " + title)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.orange.opacity(0.12)))
    }

    @Environment(\.colorScheme) private var colorScheme

    /// The deadline color for this section's text and cup, or nil while they keep their usual
    /// colors. `alpha` is the element's normal strength (1 for the title, less for the status
    /// line), so the shift starts from what is already on screen with no jump.
    private func deadlineColor(alpha: CGFloat) -> Color? {
        let base = (colorScheme == .dark ? NSColor.white : NSColor.black).withAlphaComponent(alpha)
        return DeadlineColor.tint(remaining: controller.remaining, from: base).map { Color(nsColor: $0) }
    }

    private var header: some View {
        HStack(spacing: 7) {
            StatusBadge(active: controller.isActive, activeColor: deadlineColor(alpha: 1) ?? .primary)
            VStack(alignment: .leading, spacing: 1) {
                // This section is titled for the feature; the popup has other sections.
                Text("Stay Awake")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(deadlineColor(alpha: 1) ?? Color.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 12))
                    // Orange when the battery is about to end the session; otherwise the usual
                    // gray, shifting with the title as a timed session nears its end.
                    .foregroundColor(controller.nearBatteryCutoff ? Color.orange : deadlineColor(alpha: 0.6) ?? Color.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer()
            Toggle("Stay Awake", isOn: Binding(
                get: { controller.isActive },
                set: { $0 ? controller.startLastMode() : controller.stop() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
        }
    }

    private var subtitle: String {
        guard controller.isActive else { return controller.lastEndReason ?? "Activate to prevent sleep" }
        if controller.nearBatteryCutoff { return "Until battery hits \(controller.batteryCutoffPercent)%" }
        if let r = controller.remaining, let end = controller.endDate {
            return "\(r.countdownString) left · until \(AwakeController.timeFormatter.string(from: end))"
        }
        return "Until you turn it off"
    }

    /// Off, or on with no time limit: pick how long, from presets or a custom duration/end time.
    private var startControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel(controller.showCustom ? "Keep awake" : "Keep awake for")   // Custom has its own For/Until
                Spacer()
                SegmentedPill(options: ["Presets", "Custom"],
                              selection: Binding(get: { controller.showCustom ? 1 : 0 },
                                                 set: { v in withAnimation(.easeInOut(duration: 0.15)) { controller.showCustom = v == 1 } }))
            }
            .frame(height: 24)
            // Both modes share the same height so the panel doesn't jump when switching.
            ZStack(alignment: .topLeading) {
                if controller.showCustom {
                    customControls.transition(.opacity)
                } else {
                    presetGrid.transition(.opacity)
                }
            }
            .frame(height: 62, alignment: .top)
        }
    }

    private var presetGrid: some View {
        VStack(spacing: 6) {
            ForEach(presetRows.indices, id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(presetRows[row], id: \.0) { title, minutes in
                        Button(title) {
                            if let minutes { controller.start(minutes: minutes) } else { controller.startIndefinite() }
                        }
                        // ∞ is filled with the accent color while an indefinite session is running.
                        .buttonStyle(ChipStyle(prominent: minutes == nil && controller.session == .indefinite))
                    }
                }
            }
        }
    }

    private var customControls: some View {
        VStack(spacing: 6) {
            CustomRow(label: "For",
                      value: controller.customMinutes.minutesString,
                      placeholder: "e.g. 45m, 2h, 1:30",
                      isEditing: controller.editing == .duration,
                      onBeginEdit: { controller.beginEditing(.duration) },
                      canDecrement: controller.customMinutes > AwakeController.customMinutesRange.lowerBound,
                      canIncrement: controller.customMinutes < AwakeController.customMinutesRange.upperBound,
                      onStep: { controller.adjustCustomMinutes(up: $0) },
                      onStart: { controller.start(minutes: controller.customMinutes) })
            CustomRow(label: "Until",
                      value: AwakeController.timeFormatter.string(from: controller.untilTarget),
                      placeholder: "e.g. 3pm, 23:30",
                      isEditing: controller.editing == .until,
                      onBeginEdit: { controller.beginEditing(.until) },
                      canDecrement: controller.canDecrementUntil,
                      canIncrement: controller.canIncrementUntil,
                      onStep: { controller.adjustUntilTarget(up: $0) },
                      onStart: { controller.startUntilPickedTime() })
        }
    }

    /// A timed session: progress bar plus extend chips. The bar sits where "Keep awake for" is,
    /// in a shorter row, and the extend chips fill the same 4x2 grid as the presets.
    private var timerControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The bar has the same space above it (to the header) as below it (to the buttons).
            // Its row is therefore shorter than the "Keep awake for" row it replaces, and the
            // popup is a little shorter during a timed session.
            progressRow
                .frame(height: 13, alignment: .top)
            warnings
                .padding(.top, -3)
                .padding(.bottom, 4)
            VStack(spacing: 6) {
                ForEach(extendRows.indices, id: \.self) { row in
                    HStack(spacing: 6) {
                        ForEach(extendRows[row], id: \.0) { title, minutes in
                            Button(title) {
                                if let minutes { controller.extend(minutes: minutes) } else { controller.startIndefinite() }
                            }
                            .buttonStyle(ChipStyle())
                        }
                    }
                }
            }
            .frame(height: 62, alignment: .top)
        }
    }

    /// Add time to a running timer; ∞ switches it to no time limit.
    private let extendRows: [[(String, Int?)]] = [
        [("+15m", 15), ("+30m", 30), ("+1h", 60), ("+2h", 120)],
        [("+4h", 240), ("+8h", 480), ("+12h", 720), ("∞", nil)],
    ]

    /// The longest stretch before the end that the progress bar covers.
    static let progressWindow: TimeInterval = 3600

    /// A plain bar for the run-up to the end of a timed session. It covers the last hour only
    /// (or the whole session if that is shorter), so a long session doesn't squeeze its final
    /// stretch into a sliver: with more than an hour to go the bar is simply full, and it starts
    /// draining once the last hour begins. No times are printed here; the status line above
    /// already says how long is left and when it ends.
    private var progressRow: some View {
        GeometryReader { geo in
            let total = controller.endDate.flatMap { end in controller.sessionStart.map { end.timeIntervalSince($0) } } ?? 0
            let window = max(1, min(total, Self.progressWindow))
            let remaining = min(max((controller.remaining ?? 0) / window, 0), 1)
            // The bar shows the colors the session will really go through, at the moments it
            // will: blue until half an hour from the end, then yellow, orange and red (the same
            // shift the menu bar item and the text make, see `DeadlineColor`). Time that has
            // passed is grayed out, and the dot takes the color of the present moment.
            let lowBattery = controller.nearBatteryCutoff
            let now = DeadlineColor.tint(remaining: controller.remaining, from: DeadlineColor.sessionBlue) ?? DeadlineColor.sessionBlue
            let color = lowBattery ? Color.orange : Color(nsColor: now)
            let filled = max(6, geo.size.width * remaining)
            ZStack(alignment: .trailing) {
                Capsule().fill(Color.primary.opacity(0.1))
                Group {
                    if lowBattery {
                        Color.orange
                    } else {
                        LinearGradient(gradient: DeadlineColor.gradient(total: window), startPoint: .leading, endPoint: .trailing)
                    }
                }
                .frame(width: geo.size.width)                      // fixed to the whole window
                .mask(alignment: .trailing) { Capsule().frame(width: filled) }
            }
            // "Now": a glowing dot in the color of that moment, at the boundary between the
            // time that has passed and the time that is left.
            .overlay(alignment: .leading) {
                let diameter: CGFloat = 10
                Circle()
                    .fill(color)
                    .overlay(Circle().fill(Color.white.opacity(0.35)).padding(2.5))
                    .frame(width: diameter, height: diameter)
                    .shadow(color: color.opacity(0.9), radius: 4)
                    .shadow(color: color.opacity(0.6), radius: 8)
                    .offset(x: min(max(geo.size.width - filled - diameter / 2, 0), geo.size.width - diameter))
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 6)
        .padding(.horizontal, 5)      // room for the dot and its glow at either end
    }
}

private extension SettingStatus {
    func notice(for slot: Slot) -> (title: String, message: String) {
        let name = switch slot {
        case .sleepDisabled: "Lid sleep"
        case .chargerPowerMode: "Charger mode"
        case .batteryPowerMode: "Battery mode"
        }
        let reading = slot.reading(value)
        let current: String
        if value == nil { current = "The current value is unknown." }
        else if slot == .sleepDisabled { current = "Lid sleep appears \(reading.lowercased())." }
        else { current = "macOS reports \(reading)." }
        switch owner {
        case .external:
            if !changed && !discrepancy {
                return (name + " managed externally", current + " Nightrise found this setting already in place and will leave it alone.")
            }
            return (name + " changed", current + " Nightrise won’t override this external setting.")
        case .managing:
            return (name + " changed", current + " Nightrise is managing this setting and will restore it.")
        case .restoring:
            return (name + " restore pending", current + " Nightrise will keep checking until it verifies the restore.")
        case .uncertain:
            let action = slot == .sleepDisabled ? "re-enable sleep" : "restore the previous mode"
            return (name + (discrepancy ? " changed" : " unconfirmed"),
                    current + " Nightrise will still \(action) at session end.")
        case .unavailable:
            return (name + " unavailable", current + " Nightrise couldn’t take control of this setting.")
        }
    }
}
