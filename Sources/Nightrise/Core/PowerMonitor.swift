import Foundation
import IOKit.ps

/// Observes the power source (AC vs battery) and battery level.
final class PowerMonitor: ObservableObject {
    @Published private(set) var isOnACPower: Bool = true
    @Published private(set) var batteryPercent: Int? = nil
    @Published private(set) var hasBattery: Bool = false

    private var runLoopSource: CFRunLoopSource?

    init() {
        refresh()
        let context = Unmanaged.passUnretained(self).toOpaque()
        if let source = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<PowerMonitor>.fromOpaque(ctx).takeUnretainedValue()
            monitor.refresh()
        }, context)?.takeRetainedValue() {
            runLoopSource = source
            // Common modes, so updates also arrive while menus or drags are tracking.
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
    }

    deinit {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
    }

    /// Debug/preview: pin the reported power state (nil clears the override).
    var debugOverride: (onAC: Bool, percent: Int)? = nil { didSet { refresh() } }

    func refresh() {
        if let o = debugOverride {
            update(onAC: o.onAC, percent: o.percent, hasBattery: true)
            return
        }
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return }
        let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String?
        let onAC = (type ?? kIOPMACPowerKey) == kIOPMACPowerKey

        var percent: Int? = nil
        var foundBattery = false
        if let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for source in list {
                guard let desc = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                      (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
                foundBattery = true
                if let cur = desc[kIOPSCurrentCapacityKey] as? Int,
                   let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0 {
                    percent = Int((Double(cur) / Double(max) * 100).rounded())
                }
            }
        }
        update(onAC: onAC, percent: percent, hasBattery: foundBattery)
    }

    /// Publish only what changed, so an unchanged notification doesn't re-render the app.
    private func update(onAC: Bool, percent: Int?, hasBattery battery: Bool) {
        if isOnACPower != onAC { isOnACPower = onAC }
        if batteryPercent != percent { batteryPercent = percent }
        if hasBattery != battery { hasBattery = battery }
    }
}
