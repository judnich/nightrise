import SwiftUI
import AppKit

/// The Settings page: options for Stay Awake, System Utilization and the menu bar, with
/// Remove Nightrise at the bottom.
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
                SectionLabel("Stay Awake")
                let lidNeedsSetup = controller.lidClosedMode && !controller.lidClosedAuthorized
                // One banner is enough: High Power only shows its own if the lid row isn't asking.
                let powerNeedsSetup = controller.highPowerWanted && !controller.powerModeAuthorized
                let powerBanner = powerNeedsSetup && !lidNeedsSetup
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
                    // Built with --no-keep-display-on: shown grayed out and stuck off. Clicking it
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
                    // Two independent switches: either, both or neither.
                    let showBattery = controller.power.hasBattery
                    SettingRow("High Power on charger",
                               detail: powerBanner && !showBattery ? nil : "Runs in High Power mode while plugged in",
                               warning: controller.highPowerOnCharger && !controller.powerModeAuthorized,
                               isOn: $controller.highPowerOnCharger)
                    if showBattery {
                        SettingRow("High Power on battery",
                                   detail: powerBanner ? nil : "Runs in High Power mode while unplugged",
                                   warning: controller.highPowerOnBattery && !controller.powerModeAuthorized,
                                   isOn: $controller.highPowerOnBattery)
                    }
                    if powerBanner { SetupBanner() }
                }
                if controller.power.hasBattery {
                    let cutoff = controller.batteryCutoffPercent == 0 ? "Off" : "Below \(controller.batteryCutoffPercent)%"
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Allow sleep on low battery").font(.system(size: 13))
                                Text("Only applies when unplugged").font(.system(size: 11)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(cutoff)
                                .font(.system(size: 12, weight: .semibold, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(controller.batteryCutoffPercent == 0 ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                        }
                        SnapSlider(value: $controller.batteryCutoffPercent, range: 0...50, step: 5,
                                   label: "Allow sleep on low battery", valueText: cutoff)
                    }
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                SectionLabel("System Utilization")
                SettingRow("Show in popup", isOn: $controller.showActivityPlot)
                RetentionRow(store: controller.activity)
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                SectionLabel("Menu bar")
                SettingRow("Show time left", isOn: $controller.showCountdownInMenuBar)
            }

            Divider()

            // Low-key housekeeping at the very bottom.
            HStack {
                Spacer()
                Button("Remove Nightrise") { controller.requestShutdown?() }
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

/// Replaces the whole panel while Nightrise isn't set to open at login.
///
/// Nightrise turns "Open at login" on when first installed and has no switch for it. If the user
/// later switches it off in System Settings, this explains why it matters and asks them to turn it
/// back on (or uninstall). Nothing else in the panel is reachable until they do.
struct LoginItemPage: View {
    @EnvironmentObject var controller: AwakeController

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(.orange)
                Text("Nightrise must open at login")
                    .font(.system(size: 15, weight: .semibold))
            }
            // Why it matters, dimmed; what Nightrise needs because of it, at full brightness.
            Text("macOS won't restore the ability of your Mac to sleep if it loses power or crashes after sleep is disabled system-wide by an app.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            // What Nightrise needs. Once the button has been clicked and macOS wants the switch
            // flipped by hand, this becomes where to find it: macOS lists Nightrise in Login Items
            // with its switch under the background activity heading.
            VStack(alignment: .leading, spacing: 4) {
                if controller.loginItemNeedsSystemSettings {
                    Text("Enable background activity for Nightrise")
                    Text("in System Settings → General → Login Items")
                } else {
                    Text("To use Nightrise safely, it has to open at login to correctly manage sleep and power.")
                }
            }
            .font(.system(size: 13))
            .fixedSize(horizontal: false, vertical: true)
            // The one thing to take away sits in the same soft orange as the app's other
            // "needs your attention" banners.
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 9).fill(Color.orange.opacity(0.14)))

            Button { controller.turnOnLoginItem() } label: {
                Text("Approve System Settings")
                    .frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)

            HStack {
                Text("Don't want it to open at login?")
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Remove Nightrise") { controller.requestShutdown?() }
                    .buttonStyle(SubtleButtonStyle())
            }
            .font(.system(size: 11))
        }
        .padding(16)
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
            Toggle(title, isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .tint(warning ? .orange : nil)
                .disabled(locked)
        }
    }
}
