import SwiftUI
import AppKit

/// Root of the drop-down panel: shows the main page or Settings.
struct PanelView: View {
    static let width: CGFloat = 320
    @EnvironmentObject var controller: AwakeController

    var body: some View {
        VStack(spacing: 0) {
            switch controller.page {
            case .main: MainPage()
            case .settings: SettingsPage()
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
            if controller.nearBatteryCutoff { batteryWarning }
            // Only this section changes when toggling, with a crossfade, and both variants have the
            // same height so the panel never resizes. An indefinite session shows the same picker
            // as Off (picking one sets that limit from now); a timed session shows the timer.
            ZStack(alignment: .topLeading) {
                if controller.endDate != nil {
                    timerControls.transition(.opacity)
                } else {
                    startControls.transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.22), value: controller.endDate != nil)
            ModeSummary()
        }
        .padding(16)
    }

    private var batteryWarning: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "battery.25percent")
                .font(.system(size: 15))
                .foregroundStyle(.orange)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text("Battery at \(controller.power.batteryPercent ?? 0)%")
                    .font(.system(size: 12, weight: .semibold))
                Text("Sleepwalk turns off below \(controller.batteryCutoffPercent)% and your Mac can sleep. Plug in to keep it going.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9).fill(Color.orange.opacity(0.12)))
    }

    private var header: some View {
        HStack(spacing: 12) {
            StatusBadge(active: controller.isActive)
            VStack(alignment: .leading, spacing: 1) {
                titleText
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { controller.isActive },
                set: { $0 ? controller.startLastMode() : controller.stop() }
            ))
            .toggleStyle(.switch)
            .labelsHidden()
        }
    }

    /// "Sleepwalk Active" / "Sleepwalk Off": the app name plus a colored status word.
    /// Two separate Texts, not `Text + Text`: concatenated Text rendered stale glyphs
    /// ("Active Active") in the live panel when the status changed.
    private var titleText: some View {
        // Spacing 0 plus a real space character: exactly one word space between the words.
        HStack(spacing: 0) {
            Text("Sleepwalk ")
            Text(controller.isActive ? "Active" : "Off")
                .foregroundStyle(!controller.isActive ? Color.secondary : controller.nearBatteryCutoff ? Color.orange : Color.primary)
                .id(controller.isActive)
        }
    }

    private var subtitle: String {
        guard controller.isActive else { return controller.lastEndReason ?? "Your Mac sleeps normally" }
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

    /// A timed session: progress bar plus extend chips. Mirrors `startControls` exactly (a 24pt top
    /// row and two 28pt chip rows): the bar sits where "Keep awake for" is, and the extend chips
    /// fill the same 4x2 grid as the presets.
    private var timerControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            progressRow
                .frame(height: 24)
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

    private var progressRow: some View {
        HStack(spacing: 8) {
            Text(controller.sessionStart.map { AwakeController.timeFormatter.string(from: $0) } ?? "")
                .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
            GeometryReader { geo in
                let remaining = 1 - (controller.elapsedFraction ?? 0)
                // Drains from the left: starts full, gray grows in from the left as time passes.
                ZStack(alignment: .trailing) {
                    Capsule().fill(Color.primary.opacity(0.1))
                    Capsule()
                        .fill(controller.nearBatteryCutoff ? Color.orange : Color.accentColor)
                        .frame(width: max(6, geo.size.width * remaining))
                }
            }
            .frame(height: 6)
            Text(controller.endDate.map { AwakeController.timeFormatter.string(from: $0) } ?? "")
                .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}
