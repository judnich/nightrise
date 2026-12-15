import Foundation

/// Decides when Nightrise sets, leaves alone, and restores each system setting ("slot").
///
/// Leave a pre-existing target alone. Before changing a setting, journal the original.
/// Power modes are relinquished on an outside change. Sleep is deliberately asymmetric:
/// once we may have disabled sleep, even a read of zero can be stale. Keep the original
/// through crashes and explicitly enable sleep on release before forgetting the claim.
public final class ClaimEngine {
    public enum State: String {
        /// Intent recorded; the write may or may not have happened.
        case pending
        /// Nightrise set the slot and will restore `original`.
        case held
        /// Already at the target when wanted: not Nightrise's to restore.
        case external
        /// Changed by something else while wanted; left alone until no longer wanted.
        case relinquished
    }

    public struct Claim: Equatable {
        public var state: State, original: Int?, target: Int
        public var owned: Bool { state == .held || state == .pending }
    }

    public struct Outcome {
        /// Slots whose claim state changed.
        public var changed: Set<Slot> = []
        /// Slots restored to their original value in this pass.
        public var released: Set<Slot> = []
        /// Slots that should have been restored but the write failed: (slot, original).
        public var failedRelease: [(slot: Slot, original: Int)] = []
    }

    /// After a failed write, wait this long before trying that slot again.
    public static let retryDelay: TimeInterval = 30

    public private(set) var claims: [Slot: Claim] = [:]
    /// Last values read from the system.
    public private(set) var values: [Slot: Int] = [:]
    private var hasRead = false
    /// True while a pass is running. A write can take a moment; anything that calls back in
    /// during it (a timer, a notification) must not start a second pass halfway through the first.
    private var busy = false
    private var retryAfter: [Slot: Date] = [:]
    // A successful restore can take time to appear in the registry. On restart we
    // conservatively issue the idempotent restore again instead of trusting an old zero.
    private var verifySleepAfter: Date?
    private var sleepRestoreSent: Bool { verifySleepAfter != nil }
    private var sleepApplyRetry: Date?
    private let journal: Journal
    private let backend: SlotBackend
    public var now: () -> Date = { Date() }

    /// Throws when the journal's claims can't be read: starting without them would treat held
    /// slots as unclaimed and overwrite the originals on record.
    public init(journal: Journal, backend: SlotBackend) throws {
        self.journal = journal
        self.backend = backend
        for row in try journal.claims() {
            guard let slot = Slot(rawValue: row.slot), let state = State(rawValue: row.state) else { continue }
            claims[slot] = Claim(state: state, original: row.original, target: row.target)
        }
        if claims[.sleepDisabled]?.owned != true, try journal.hasUnrestoredSleepWrite() {
            let slot = Slot.sleepDisabled
            let recovered = Claim(state: .held, original: 0, target: slot.target)
            // The original event itself remains durable if the journal is temporarily unwritable.
            claims[slot] = recovered
            set(slot, recovered, .init("recover-adopt", slot: slot.rawValue, original: 0, target: slot.target,
                                       trigger: "legacy-sleep-readback"))
        }
    }

    public func state(of slot: Slot) -> State? { claims[slot]?.state }

    /// True while Nightrise has a change of its own to undo.
    public var holdsAnything: Bool {
        claims.values.contains(where: \.owned)
    }

    public var isEmpty: Bool { claims.isEmpty }

    /// Forget any write backoff, e.g. after the user re-approves the admin rule.
    public func clearRetryDelays() { retryAfter.removeAll(); sleepApplyRetry = nil }

    /// Called only after the administrator-authorized restore command succeeded.
    public func sleepRestoredWithPassword() {
        verifySleepAfter = now()
    }

    // MARK: Observing

    /// Re-reads every slot. Returns true if any value differs from the last read. Journals each
    /// change (and every value on the first read).
    @discardableResult
    public func refresh(trigger: String) -> Bool {
        guard !busy else { return false }
        return read(trigger: trigger)
    }

    /// `written` is the slot the engine has just set, if any: its new value is recorded by the
    /// event for that write, so only the other slots are journaled as observed.
    private func read(trigger: String, afterWriting written: Slot? = nil) -> Bool {
        let fresh = backend.read()
        var changed = false
        for slot in Slot.allCases where slot != written && (fresh[slot] != values[slot] || !hasRead) {
            if hasRead { changed = true }
            journal.log(.init("observe", slot: slot.rawValue, observed: fresh[slot], target: claims[slot]?.target, trigger: trigger))
        }
        values = fresh
        hasRead = true
        return changed
    }

    // MARK: Reconciling

    /// Brings the claims in line with `wanted` (the slots the current session and settings call
    /// for; empty when no session is active). Cheap when there is nothing to do: it only touches
    /// the system when a slot has to be read fresh, set or restored.
    @discardableResult
    public func reconcile(wanted: Set<Slot>, trigger: String) -> Outcome {
        var outcome = Outcome()
        guard !busy else { return outcome }
        busy = true
        defer { busy = false }
        if !hasRead { _ = read(trigger: trigger) }
        // A write is a decision point, so the slots are read fresh before one is made.
        if Slot.allCases.contains(where: { needsWrite($0, wanted.contains($0)) }) { _ = read(trigger: trigger) }
        for slot in Slot.allCases {
            let before = claims[slot]
            step(slot, want: wanted.contains(slot), trigger: trigger, outcome: &outcome)
            if claims[slot] != before { outcome.changed.insert(slot) }
        }
        return outcome
    }

    private func canAttempt(_ slot: Slot) -> Bool {
        guard let until = retryAfter[slot] else { return true }
        return now() >= until
    }

    /// Whether `step` might write to the system for this slot, going by the cached values. A
    /// wanted slot with no claim always counts, even at its target, because the decision to
    /// claim it or leave it alone should rest on a fresh read.
    private func needsWrite(_ slot: Slot, _ want: Bool) -> Bool {
        if slot == .sleepDisabled, let claim = claims[slot], claim.owned {
            return sleepRestoreSent || (want ? claim.state == .pending && canRetryDisable : canAttempt(slot))
        }
        guard let current = values[slot], canAttempt(slot) else { return false }
        switch claims[slot]?.state {
        case nil: return want
        case .pending, .held: return !want && current == claims[slot]!.target
        case .external, .relinquished: return false
        }
    }

    private func step(_ slot: Slot, want: Bool, trigger: String, outcome: inout Outcome) {
        if slot == .sleepDisabled, let claim = claims[slot], claim.owned {
            reconcileOwnedSleep(claim, want: want, trigger: trigger, outcome: &outcome)
            return
        }
        // A slot this Mac doesn't have (or that can't be read) is never claimed, and a claim on
        // one can't be judged: leave it until it can be read.
        guard let current = values[slot] else { return }

        // First settle a write that a crash interrupted.
        if let claim = claims[slot], claim.state == .pending {
            if current == claim.target {
                set(slot, Claim(state: .held, original: claim.original, target: claim.target),
                    .init("recover-adopt", slot: slot.rawValue, observed: current, original: claim.original, target: claim.target, trigger: trigger))
            } else {
                set(slot, nil, .init("recover-drop", slot: slot.rawValue, observed: current, original: claim.original, target: claim.target, trigger: trigger))
            }
        }

        guard let claim = claims[slot] else {
            guard want, canAttempt(slot) else { return }
            let target = slot.target
            if current == target {
                if !set(slot, Claim(state: .external, original: nil, target: target),
                        .init("claim-skip", slot: slot.rawValue, observed: current, target: target, trigger: trigger)) {
                    retryAfter[slot] = now().addingTimeInterval(Self.retryDelay)   // journal trouble: don't spin
                }
            } else {
                apply(slot, original: current, target: target, trigger: trigger)
            }
            return
        }

        switch claim.state {
        case .pending:
            return   // only if the journal write above failed; try again next pass
        case .held:
            if current != claim.target {
                // Something else changed it: it is no longer ours to restore.
                set(slot, want ? Claim(state: .relinquished, original: nil, target: claim.target) : nil,
                    .init("relinquish", slot: slot.rawValue, observed: current, original: claim.original, target: claim.target, trigger: trigger))
            } else if !want, canAttempt(slot) {
                release(slot, claim, trigger: trigger, outcome: &outcome)
            }
        case .external:
            if !want {
                set(slot, nil, .init("external-end", slot: slot.rawValue, observed: current, target: claim.target, trigger: trigger))
            } else if current != claim.target {
                set(slot, Claim(state: .relinquished, original: nil, target: claim.target),
                    .init("relinquish", slot: slot.rawValue, observed: current, target: claim.target, trigger: trigger))
            }
        case .relinquished:
            if !want {
                set(slot, nil, .init("relinquish-end", slot: slot.rawValue, observed: current, target: claim.target, trigger: trigger))
            }
        }
    }

    private var canRetryDisable: Bool { sleepApplyRetry.map { now() >= $0 } ?? true }

    private func reconcileOwnedSleep(_ claim: Claim, want: Bool, trigger: String, outcome: inout Outcome) {
        let slot = Slot.sleepDisabled
        if !want {
            sleepApplyRetry = nil  // a failed disable must never delay enabling sleep
            if let until = verifySleepAfter, now() < until { return }
            if sleepRestoreSent && values[slot] == claim.original {
                finishSleepRestore(trigger: trigger, outcome: &outcome)
            } else if canAttempt(slot) {
                release(slot, claim, trigger: trigger, outcome: &outcome)
            }
            return
        }

        retryAfter[slot] = nil
        // A late zero (even after an earlier one) is never proof that we lost ownership.
        guard claim.state == .pending || sleepRestoreSent else { return }
        if !sleepRestoreSent && values[slot] == claim.target {
            sleepApplyRetry = nil
            set(slot, Claim(state: .held, original: claim.original, target: claim.target),
                .init("recover-adopt", slot: slot.rawValue, observed: claim.target, original: claim.original,
                      target: claim.target, trigger: trigger))
        } else if let original = claim.original, canRetryDisable {
            // Reuse the durable original, including if a new session overlaps a restore.
            writeTarget(slot, original: original, target: claim.target, trigger: trigger)
        }
    }

    private func finishSleepRestore(trigger: String, outcome: inout Outcome, result: WriteResult? = nil) {
        let slot = Slot.sleepDisabled
        if set(slot, nil, .init("restored", slot: slot.rawValue, observed: values[slot],
                                original: claims[slot]?.original, target: slot.target, trigger: trigger,
                                status: result.map { Int($0.status) }, durationMs: result?.durationMs)) {
            verifySleepAfter = nil
            retryAfter[slot] = nil
            outcome.released.insert(slot)
        }
    }

    private func apply(_ slot: Slot, original: Int, target: Int, trigger: String) {
        // Record the intent first. If the journal can't take it, don't touch the system: we
        // could not promise to undo the change.
        guard set(slot, Claim(state: .pending, original: original, target: target),
                  .init("claim-intent", slot: slot.rawValue, observed: original, original: original, target: target, trigger: trigger)) else {
            retryAfter[slot] = now().addingTimeInterval(Self.retryDelay)
            return
        }
        writeTarget(slot, original: original, target: target, trigger: trigger)
    }

    private func writeTarget(_ slot: Slot, original: Int, target: Int, trigger: String) {
        let result = backend.write(slot, target)
        _ = read(trigger: trigger, afterWriting: slot)
        let after = values[slot]
        if slot == .sleepDisabled {
            verifySleepAfter = nil
            sleepApplyRetry = nil
            if !result.ok && after != target {
                // Even an unsuccessful command may have partially applied. Retain intent.
                set(slot, Claim(state: .pending, original: original, target: target),
                    .init("claim-unconfirmed", slot: slot.rawValue, observed: after, original: original, target: target,
                          trigger: trigger, status: Int(result.status), durationMs: result.durationMs, detail: Self.trim(result.output)))
                sleepApplyRetry = now().addingTimeInterval(Self.retryDelay)
                return
            }
        }
        if after == target || (slot == .sleepDisabled && result.ok) {
            set(slot, Claim(state: .held, original: original, target: target),
                .init("claim-applied", slot: slot.rawValue, observed: after, original: original, target: target, trigger: trigger,
                      status: Int(result.status), durationMs: result.durationMs))
        } else {
            set(slot, nil, .init("claim-failed", slot: slot.rawValue, observed: after, original: original, target: target, trigger: trigger,
                                 status: Int(result.status), durationMs: result.durationMs, detail: Self.trim(result.output)))
            retryAfter[slot] = now().addingTimeInterval(Self.retryDelay)
        }
    }

    private func release(_ slot: Slot, _ claim: Claim, trigger: String, outcome: inout Outcome) {
        guard let original = claim.original else {
            set(slot, nil, .init("release-drop", slot: slot.rawValue, target: claim.target, trigger: trigger))
            return
        }
        let before = values[slot]
        journal.log(.init("restore-intent", slot: slot.rawValue, observed: values[slot], original: original, target: claim.target, trigger: trigger), durable: true)
        // Only the latest restore attempt can be confirmed by a subsequent read.
        if slot == .sleepDisabled { verifySleepAfter = nil }
        let result = backend.write(slot, original)
        _ = read(trigger: trigger, afterWriting: slot)
        let after = values[slot]
        if slot == .sleepDisabled && result.ok {
            verifySleepAfter = now()
            if before == claim.target && after == original {
                finishSleepRestore(trigger: trigger, outcome: &outcome, result: result)
            } else {
                // Two identical zeros can both predate a delayed disable. Keep the
                // durable claim through a later check, even if we quit in between.
                if after == original { verifySleepAfter = now().addingTimeInterval(1) }
                retryAfter[slot] = after == original ? verifySleepAfter : now().addingTimeInterval(Self.retryDelay)
                journal.log(.init("restore-unconfirmed", slot: slot.rawValue, observed: after, original: original,
                                  target: claim.target, trigger: trigger, status: Int(result.status), durationMs: result.durationMs))
            }
        } else if slot != .sleepDisabled && after != claim.target {
            set(slot, nil, .init("restored", slot: slot.rawValue, observed: after, original: original, target: claim.target, trigger: trigger,
                                 status: Int(result.status), durationMs: result.durationMs))
            outcome.released.insert(slot)
        } else {
            journal.log(.init("restore-failed", slot: slot.rawValue, observed: after, original: original, target: claim.target, trigger: trigger,
                              status: Int(result.status), durationMs: result.durationMs, detail: Self.trim(result.output)))
            retryAfter[slot] = now().addingTimeInterval(Self.retryDelay)
            outcome.failedRelease.append((slot, original))
        }
    }

    // MARK: Plumbing

    /// Updates a claim in the journal and, only if that succeeded, in memory.
    @discardableResult
    private func set(_ slot: Slot, _ claim: Claim?, _ event: Journal.Event) -> Bool {
        let row = claim.map { Journal.ClaimRow(slot: slot.rawValue, state: $0.state.rawValue, original: $0.original, target: $0.target) }
        guard journal.setClaim(slot: slot.rawValue, row, event: event) else { return false }
        claims[slot] = claim
        return true
    }

    private static func trim(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(300))
    }
}
