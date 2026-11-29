import SwiftUI
import AppKit

/// The Settings page: session options, general preferences, and Uninstall at the bottom.
struct SettingsPage: View {
    @EnvironmentObject var controller: AwakeController

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { controller.page = .main } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                    Text("Settings").font(.system(size: 15, weight: .semibold))
                }
            }
            .buttonStyle(HighlightButtonStyle())

            VStack(alignment: .leading, spacing: 12) {
                SectionLabel("While Sleepwalk active")
                let lidNeedsSetup = controller.lidClosedMode && !controller.lidClosedAuthorized
                // One banner is enough: High Power only shows its own if the lid row isn't asking.
                let powerBanner = controller.highPowerMode && !controller.powerModeAuthorized && !lidNeedsSetup
                // While a setup banner sits under a row, the banner replaces that row's subtitle.
                SettingRow("Stay awake with lid closed",
                           detail: lidNeedsSetup ? nil : "Closing lid will turn off screen but not sleep",
                           warning: lidNeedsSetup,
                           isOn: $controller.lidClosedMode)
                if lidNeedsSetup { SetupBanner() }
                if BuildOptions.keepDisplayOnAvailable {
                    SettingRow("Keep display on, no auto-lock",
                               detail: "Screen won't sleep or auto-lock while lid is open",
                               isOn: $controller.keepDisplayOn)
                } else {
                    // Built with --no-keep-display-on: shown greyed out and stuck off. Clicking it
                    // briefly explains why instead of doing nothing.
                    SettingRow("Keep display on, no auto-lock",
                               detail: controller.showDisplayLockedNotice
                                   ? "The installer disabled this less secure option"
                                   : "Screen won't sleep or auto-lock while lid is open",
                               locked: true,
                               isOn: .constant(false))
                        .contentShape(Rectangle())
                        .onTapGesture { controller.flashDisplayLockedNotice() }
                }
                if controller.supportsPowerModes {
                    SettingRow("Use High Power mode",
                               detail: powerBanner ? nil : "Will run in High Power mode while Sleepwalk is on",
                               warning: controller.highPowerMode && !controller.powerModeAuthorized,
                               isOn: $controller.highPowerMode)
                    if powerBanner { SetupBanner() }
                }
                if controller.power.hasBattery {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Allow sleep on low battery").font(.system(size: 13))
                                Text("Only applies when unplugged").font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(controller.batteryCutoffPercent == 0 ? "Off" : "Below \(controller.batteryCutoffPercent)%")
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(controller.batteryCutoffPercent == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        }
                        SnapSlider(value: $controller.batteryCutoffPercent, range: 0...50, step: 5)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                SectionLabel("General")
                SettingRow("Show time left in menu bar", isOn: $controller.showCountdownInMenuBar)
                SettingRow("Restore last session on launch", isOn: $controller.restoreSessionOnLaunch)
                SettingRow("Open at login", isOn: Binding(
                    get: { controller.launchAtLoginEnabled }, set: { controller.setLaunchAtLogin($0) }))
            }

            Divider()

            // Low-key housekeeping at the very bottom.
            HStack {
                Spacer()
                Button("Uninstall Sleepwalk") { controller.requestShutdown?() }
                    .buttonStyle(SubtleButtonStyle())
                    .keyboardShortcut("q")
            }
            .font(.system(size: 11))
        }
        .padding(16)
    }
}

/// "Needs one-time admin approval [Approve]", shown directly under a setting that needs it.
struct SetupBanner: View {
    @EnvironmentObject var controller: AwakeController

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center) {
                Image(systemName: "lock.fill").foregroundStyle(.orange)
                Text("Needs one-time admin approval")
                    .font(.system(size: 11))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Approve") { controller.authorizeSystemSettings() }.controlSize(.regular)
            }
            if let err = controller.setupError {
                Text(err).font(.system(size: 11)).foregroundStyle(.red)
            }
        }
        // The button sits the same distance from the banner's top, bottom and right edges.
        .padding(.leading, 10)
        .padding([.trailing, .vertical], 7)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
    }
}

/// A title (and optional one-line detail) with a mini switch on the right.
struct SettingRow: View {
    let title: String
    var detail: String? = nil
    /// On but not actually working yet (needs setup): title grayed, switch orange.
    var warning = false
    /// Unavailable in this build: title grayed, switch disabled.
    var locked = false
    @Binding var isOn: Bool

    init(_ title: String, detail: String? = nil, warning: Bool = false, locked: Bool = false, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        self.warning = warning
        self.locked = locked
        self._isOn = isOn
    }

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                    .foregroundStyle(warning || locked ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                if let detail {
                    // Details are written to fit on one line; never wrap into a ragged second line.
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                }
            }
            Spacer(minLength: 8)
            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .tint(warning ? .orange : nil)
                .disabled(locked)
        }
    }
}
