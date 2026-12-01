import SwiftUI

enum DetailLane: String, CaseIterable {
    case cpu, cores, memory, memoryActivity, network, power, battery, load, state, events

    /// The lanes the window shows, top to bottom. The events lane is left out for the time
    /// being; its drawing and readout are kept so that adding it back is this one line.
    static let shown: [DetailLane] = allCases.filter { $0 != .events }

    var title: String {
        switch self {
        case .cpu: return "CPU"
        case .cores: return "Cores"
        case .memory: return "Memory"
        case .memoryActivity: return "Memory activity"
        case .network: return "Network"
        case .power: return "Power"
        case .battery: return "Battery"
        case .load: return "Load"
        case .state: return "State"
        case .events: return "Events"
        }
    }

    var symbol: String {
        switch self {
        case .cpu: return "cpu"
        case .cores: return "square.grid.3x3"
        case .memory: return "memorychip"
        case .memoryActivity: return "arrow.left.arrow.right"
        case .network: return "arrow.up.arrow.down"
        case .power: return "bolt"
        case .battery: return "battery.75percent"
        case .load: return "gauge.with.dots.needle.50percent"
        case .state: return "switch.2"
        case .events: return "flag"
        }
    }

    /// Height at normal scale.
    var height: CGFloat {
        switch self {
        case .cpu: return 72
        case .memory: return 118
        case .network: return 84
        case .cores: return max(72, CGFloat(ProcessInfo.processInfo.processorCount) * 6 + 4)
        case .power: return 84
        case .battery: return 70
        case .memoryActivity: return 72
        case .load: return 60
        case .state: return CGFloat(DetailStateRow.allCases.count + 1) * DetailMetrics.stateRowPitch
        case .events: return 40
        }
    }

    /// The least height that still fits the lane's title and readout beside it.
    var minimumHeight: CGFloat {
        switch self {
        case .memory: return 100
        case .network, .power: return 84
        case .battery: return 68
        case .cpu, .cores, .memoryActivity: return 70
        case .load: return 42
        case .state, .events: return height
        }
    }

    /// Whether the lane stretches when the window is tall.
    var stretches: Bool { self != .state && self != .events }
}

/// The strips of the State lane, from the top down.
enum DetailStateRow: Int, CaseIterable {
    case powerSource, lid, stayAwake, powerMode, heat

    var title: String {
        switch self {
        case .powerSource: return "Power source"
        case .lid: return "Lid"
        case .stayAwake: return "Stay Awake"
        case .powerMode: return "Power mode"
        case .heat: return "Heat"
        }
    }
}

/// The window's fixed measurements.
enum DetailMetrics {
    static let windowTitle = "Nightrise · System Utilization"
    static let minimumSize = CGSize(width: 1140, height: 520)
    static let titleBarHeight: CGFloat = 28
    static let headerWidth: CGFloat = 236
    static let padding: CGFloat = 18
    /// The space above and below the column of lanes.
    static let lanesTop: CGFloat = 10
    static let lanesBottom: CGFloat = 2
    static let laneGap: CGFloat = 6
    static let collapsedHeight: CGFloat = 24
    static let stateRowPitch: CGFloat = 15
    static let stateRowHeight: CGFloat = 10
}
