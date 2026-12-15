import SwiftUI
import NightriseCore

extension Slot {
    var label: String {
        switch self {
        case .sleepDisabled: "Lid sleep"
        case .chargerPowerMode: "Charger"
        case .batteryPowerMode: "Battery"
        }
    }

    func reading(_ value: Int?) -> String {
        guard let value else { return "Unknown" }
        if self == .sleepDisabled { return value == 1 ? "Disabled" : "Enabled" }
        switch value {
        case 0: return "Automatic"
        case 1: return "Low Power"
        case 2: return "High Power"
        default: return "Unknown"
        }
    }
}

private extension SettingStatus {
    var manager: String {
        switch owner {
        case .managing: "Nightrise"
        case .restoring: "Restoring"
        case .uncertain: "Unconfirmed"
        case .external: "External"
        case .unavailable: "Unmanaged"
        }
    }
}

/// The live value is separate from the switch, which expresses a preference.
struct ModeSummary: View {
    @EnvironmentObject var controller: AwakeController

    private var visibleSlots: [Slot] {
        Slot.allCases.filter { slot in
            guard let status = controller.settings[slot] else { return false }
            if status.warning || status.value == slot.target { return true }
            guard controller.isActive else { return false }
            switch slot {
            case .sleepDisabled: return true
            case .chargerPowerMode: return controller.supportsPowerModes
            case .batteryPowerMode: return controller.supportsPowerModes && controller.power.hasBattery
            }
        }
    }

    var body: some View {
        Button { controller.page = .settings } label: {
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    if controller.journalError != nil {
                        warning("Can’t save or verify system settings")
                    }
                    if controller.lidClosedMode && !controller.lidClosedAuthorized {
                        warning("Lid-closed mode needs approval")
                    }
                    if controller.highPowerWanted && !controller.powerModeAuthorized {
                        warning("High Power mode needs approval")
                    }
                    if !controller.isActive && !controller.settingWarning && visibleSlots.isEmpty {
                        SummaryRow(icon: "laptopcomputer", text: controller.lidClosedEffective
                                   ? "Will stay awake even with lid closed" : "Will stay awake while lid is open")
                    }
                    ForEach(visibleSlots, id: \.self) { slot in
                        if let status = controller.settings[slot] {
                            HStack(spacing: 5) {
                                Image(systemName: slot == .sleepDisabled ? "laptopcomputer" :
                                        slot == .chargerPowerMode ? "powerplug" : "battery.75percent")
                                    .frame(width: 16)
                                    .foregroundStyle(.secondary)
                                Text(slot.label)
                                Text(slot.reading(status.value)).foregroundStyle(.secondary)
                                Spacer(minLength: 0)
                                Text(status.manager)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(status.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                            }
                            .font(.system(size: 12))
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                        }
                    }
                    if controller.isActive {
                        SummaryRow(icon: "display", text: controller.keepDisplayOn
                                   ? "Display stays on, no auto-lock" : "Display sleeps & locks normally",
                                   dim: !controller.keepDisplayOn)
                        if controller.power.hasBattery {
                            SummaryRow(icon: "battery.25percent", text: controller.batteryCutoffPercent > 0
                                       ? "Allows sleep below \(controller.batteryCutoffPercent)% battery" : "No battery limit",
                                       dim: controller.batteryCutoffPercent == 0)
                        }
                    }
                }
                Spacer(minLength: 4)
                CardChevron()
            }
            .multilineTextAlignment(.leading)
            .padding(10)
        }
        .buttonStyle(CardButtonStyle())
    }

    private func warning(_ text: String) -> some View {
        SummaryRow(icon: "exclamationmark.triangle.fill", text: text, tint: .orange)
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
