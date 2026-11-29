import SwiftUI

/// At-a-glance description of what "awake" means with the current settings. Click to edit.
struct ModeSummary: View {
    @EnvironmentObject var controller: AwakeController

    struct Line: Identifiable {
        enum State: Int { case warning, core, on, off }   // display order
        let id: String
        let icon: String
        let text: String
        let state: State
    }

    /// Warnings first, then the always-on core effect, then enabled features, then disabled ones.
    private var lines: [Line] {
        var out: [Line] = []
        if controller.lidClosedEffective {
            // One line covers both: open or closed, it stays awake.
            out.append(Line(id: "core", icon: "laptopcomputer", text: "Stays awake, even with lid closed", state: .core))
        } else {
            // What a session always does; never dimmed.
            out.append(Line(id: "core", icon: "cup.and.saucer", text: "Stays awake while lid is open", state: .core))
            if controller.lidClosedMode {
                out.append(Line(id: "lid", icon: "exclamationmark.triangle.fill", text: "Lid-closed mode needs approval", state: .warning))
            } else {
                out.append(Line(id: "lid", icon: "laptopcomputer", text: "Sleeps when lid closes", state: .off))
            }
        }
        // Shown in every build (keepDisplayOn is always false without the feature).
        out.append(Line(id: "display", icon: "display",
                        text: controller.keepDisplayOn ? "Display stays on, no auto-lock" : "Display sleeps & locks normally",
                        state: controller.keepDisplayOn ? .on : .off))
        if controller.power.hasBattery {
            out.append(Line(id: "battery", icon: "battery.25",
                            text: controller.batteryCutoffPercent > 0 ? "Allows sleep below \(controller.batteryCutoffPercent)% battery" : "No battery limit",
                            state: controller.batteryCutoffPercent > 0 ? .on : .off))
        }
        if controller.highPowerMode && controller.supportsPowerModes {
            out.append(controller.powerModeAuthorized
                ? Line(id: "power", icon: "gauge.with.dots.needle.67percent", text: "Switches to High Power mode", state: .on)
                : Line(id: "power", icon: "exclamationmark.triangle.fill", text: "High Power mode needs approval", state: .warning))
        }
        return out.enumerated()
            .sorted { ($0.element.state.rawValue, $0.offset) < ($1.element.state.rawValue, $1.offset) }
            .map(\.element)
    }

    var body: some View {
        Button { controller.page = .settings } label: {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(lines) { line in
                        SummaryRow(icon: line.icon, text: line.text,
                                   tint: line.state == .warning ? .orange : nil,
                                   dim: line.state == .off)
                    }
                }
                Spacer()
                CardChevron()
            }
            .padding(10)
        }
        .buttonStyle(CardButtonStyle())
    }
}

struct CardChevron: View {
    @Environment(\.cardHovered) private var hovered
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(hovered ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
            .offset(x: hovered ? 1.5 : 0)
    }
}

struct SummaryRow: View {
    let icon: String
    let text: String
    var tint: Color? = nil
    var dim = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .frame(width: 16)
                .foregroundStyle(tint ?? .secondary)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(dim ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .minimumScaleFactor(0.85)   // never wrap; shrink slightly instead
        }
    }
}
