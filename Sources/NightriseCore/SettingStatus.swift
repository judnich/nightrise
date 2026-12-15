/// Ownership and the last reading are independent. In particular, observing sleep
/// enabled does not release Nightrise from restoring it.
public struct SettingStatus: Equatable {
    public enum Owner { case managing, restoring, uncertain, external, unavailable }
    public let owner: Owner
    public let value: Int?
    public let changed: Bool
    public let discrepancy: Bool
    public let needsAcknowledgment: Bool

    public init(slot: Slot, claim: ClaimEngine.State?, wanted: Bool, value: Int?, changed: Bool,
                discrepancy: Bool = false, acknowledgedExternal: Bool = false) {
        self.needsAcknowledgment = changed || discrepancy || (claim == .external && !acknowledgedExternal)
        self.discrepancy = discrepancy
        self.value = value
        self.changed = changed || claim == .relinquished
        switch claim {
        case .pending, .held:
            if !wanted { owner = .restoring }
            else if claim == .pending || value != slot.target { owner = .uncertain }
            else { owner = .managing }
        case .external, .relinquished: owner = .external
        case nil: owner = wanted ? .unavailable : .external
        }
    }

    public var unresolved: Bool { owner == .uncertain || owner == .restoring || owner == .unavailable }
    public var warning: Bool { needsAcknowledgment || unresolved }
}

/// Keep changes visible across session boundaries until the user sees them.
/// A discrepancy can be a stale read. Only describe confirmed handoffs as external.
public struct SettingMonitor {
    private var acknowledgedExternal = Set<Slot>()
    private var readings: [Slot: Int] = [:]
    private var outside = Set<Slot>()
    private var discrepancies = Set<Slot>()
    private var previous: [Slot: SettingStatus] = [:]

    public init() {}

    public mutating func acknowledge(_ slot: Slot) {
        acknowledgedExternal.insert(slot)
        outside.remove(slot)
        discrepancies.remove(slot)
    }

    public mutating func update(engine: ClaimEngine, wanted: Set<Slot>, relinquished: Set<Slot>) -> [Slot: SettingStatus] {
        outside.formUnion(relinquished)
        for slot in Slot.allCases {
            let value = engine.values[slot]
            let claim = engine.state(of: slot)
            if claim != .external { acknowledgedExternal.remove(slot) }
            let prior = previous[slot]
            if let value {
                if let old = readings[slot], old != value, prior?.owner == .external,
                   engine.claims[slot]?.owned != true {
                    outside.insert(slot)
                }
                readings[slot] = value
            }
            if claim == .relinquished && prior?.owner != .external { outside.insert(slot) }
            if claim == .held && wanted.contains(slot) && value != slot.target && prior?.owner == .managing {
                discrepancies.insert(slot)
            }
            if outside.contains(slot) { discrepancies.remove(slot) }
            previous[slot] = SettingStatus(slot: slot, claim: claim, wanted: wanted.contains(slot),
                                           value: value, changed: outside.contains(slot),
                                           discrepancy: discrepancies.contains(slot),
                                           acknowledgedExternal: acknowledgedExternal.contains(slot))
        }
        return previous
    }
}
