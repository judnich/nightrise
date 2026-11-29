import Foundation
import IOKit.pwr_mgt

/// Thin RAII-style wrapper around an IOKit power management assertion.
final class PowerAssertion {
    enum Kind {
        /// Keeps the system awake but lets the display sleep.
        case system
        /// Keeps both the system and the display awake.
        case display

        var assertionType: String {
            switch self {
            case .system: return kIOPMAssertionTypePreventUserIdleSystemSleep as String
            case .display: return kIOPMAssertionTypePreventUserIdleDisplaySleep as String
            }
        }
    }

    let kind: Kind
    private var id: IOPMAssertionID = 0

    init?(kind: Kind, reason: String) {
        self.kind = kind
        let result = IOPMAssertionCreateWithName(
            kind.assertionType as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &id
        )
        guard result == kIOReturnSuccess else { return nil }
    }

    deinit {
        IOPMAssertionRelease(id)
    }
}
