// Self-checking tests for NightriseCore: `swift run NightriseCoreCheck`.
//
// The checks use a fake backend and a throwaway journal, so on their own they never touch real
// system settings. Pass `--live` to also print one real activity sample and the real slot values
// (read-only). Pass `--live-claims` to also drive the real battery energy mode through a claim,
// an outside change and a crash recovery: that writes real settings with `sudo pmset`, needs
// Nightrise's sudoers rule, and puts the mode back when it is done.

import Foundation
import NightriseCore

// `--schema` prints the journal's schema as SQL and exits (used to set up a database by hand).
if CommandLine.arguments.contains("--schema") {
    print(Journal.schemaSQL)
    exit(0)
}

/// A stand-in session id.
let sessionID = Data((0..<16).map { UInt8($0) })

var failures = 0
var checks = 0
func expect(_ condition: @autoclosure () -> Bool, _ what: String, line: UInt = #line) {
    checks += 1
    if !condition() {
        failures += 1
        print("  FAIL (line \(line)): \(what)")
    }
}
func test(_ name: String, _ body: () -> Void) {
    print("• \(name)")
    body()
}

/// An in-memory stand-in for the system's settings.
final class FakeBackend: SlotBackend {
    var values: [Slot: Int]
    var writes: [(Slot, Int)] = []
    var failWrites = false
    /// Called in the middle of each write, like a timer firing while `pmset` runs.
    var duringWrite: (() -> Void)?
    init(_ values: [Slot: Int] = [.sleepDisabled: 0, .chargerPowerMode: 0, .batteryPowerMode: 0]) { self.values = values }
    var readOverride: [Slot: Int]?
    func read() -> [Slot: Int] { readOverride ?? values }
    func write(_ slot: Slot, _ value: Int) -> WriteResult {
        writes.append((slot, value))
        duringWrite?()
        guard !failWrites else { return WriteResult(ok: false, status: 1, output: "sudo: a password is required") }
        values[slot] = value
        return WriteResult(ok: true)
    }
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("nightrise-check-\(getpid())")
try? FileManager.default.removeItem(at: tmp)
var journalCounter = 0
func freshJournalURL() -> URL {
    journalCounter += 1
    return tmp.appendingPathComponent("j\(journalCounter)/journal.db")
}
func openJournal(_ url: URL) -> Journal {
    let j = try! Journal.open(at: url)
    j.beginRun()
    return j
}

/// Lets main-queue work (notifications, timers) run for a while.
func spin(_ seconds: TimeInterval) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

/// The files beside a journal.
func siblings(of url: URL) -> [String] {
    (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
}

let heldLid = Journal.ClaimRow(slot: Slot.sleepDisabled.rawValue, state: "held", original: 0, target: 1)

let lid: Set<Slot> = [.sleepDisabled]
let all = Set(Slot.allCases)

// MARK: The claim rule

test("claim sets the target and release restores the original") {
    let b = FakeBackend([.sleepDisabled: 0, .chargerPowerMode: 1, .batteryPowerMode: 0])
    let j = openJournal(freshJournalURL())
    let e = try! ClaimEngine(journal: j, backend: b)
    e.reconcile(wanted: all, trigger: "start")
    expect(b.values == [.sleepDisabled: 1, .chargerPowerMode: 2, .batteryPowerMode: 2], "all slots at target")
    expect(Slot.allCases.allSatisfy { e.state(of: $0) == .held }, "all held")
    expect(e.claims[.chargerPowerMode]?.original == 1, "original recorded")
    expect((try? j.claims())?.count == 3, "claims persisted")
    let out = e.reconcile(wanted: [], trigger: "stop")
    expect(b.values == [.sleepDisabled: 0, .chargerPowerMode: 1, .batteryPowerMode: 0], "originals restored (Low stays Low)")
    expect(e.isEmpty && (try? j.claims())?.isEmpty == true, "no claims left")
    expect(out.released == all, "all reported released")
}

test("successful sleep disable survives stale reads, notifications and restart") {
    let url = freshJournalURL()
    let b = FakeBackend()
    do {
        let j = openJournal(url)
        let e = try! ClaimEngine(journal: j, backend: b)
        b.readOverride = [.sleepDisabled: 0]
        e.reconcile(wanted: lid, trigger: "start")
        for _ in 0..<3 {
            e.refresh(trigger: "notification")
            e.reconcile(wanted: lid, trigger: "tick")
        }
        expect(e.state(of: .sleepDisabled) == .held && (try? j.claims()) == [heldLid], "stale zero keeps durable ownership")
        expect(b.writes.count == 1 && !j.eventKinds().contains("claim-failed"), "no duplicate write or false failure")
    }
    let e = try! ClaimEngine(journal: openJournal(url), backend: b)
    e.reconcile(wanted: lid, trigger: "launch")
    b.readOverride = nil
    e.refresh(trigger: "late")
    e.reconcile(wanted: lid, trigger: "late")
    expect(e.state(of: .sleepDisabled) == .held, "late one is ours")
    b.readOverride = [.sleepDisabled: 0]
    e.refresh(trigger: "stale-again")
    e.reconcile(wanted: lid, trigger: "stale-again")
    e.reconcile(wanted: [], trigger: "stop")
    e.now = { Date().addingTimeInterval(2) }
    let out = e.reconcile(wanted: [], trigger: "check")
    expect(out.released == lid && b.writes.map { $0.1 } == [1, 0] && e.isEmpty, "restore even when the last read said zero")
}

test("missing sleep reads retain ownership until a successful restore is observed") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    b.duringWrite = { [weak b] in b?.readOverride = [:] }
    e.reconcile(wanted: lid, trigger: "start")
    expect(e.holdsAnything, "unreadable after disable")
    let out = e.reconcile(wanted: [], trigger: "stop")
    expect(e.holdsAnything && out.released.isEmpty && out.failedRelease.isEmpty, "no false success or password prompt")
    b.readOverride = [.sleepDisabled: 1]
    e.reconcile(wanted: [], trigger: "tick")
    expect(e.holdsAnything && b.writes.count == 2, "stale one after restore keeps ownership without spinning")
    b.readOverride = nil
    expect(e.reconcile(wanted: [], trigger: "tick").released == lid && e.isEmpty, "verified later")
}

test("a failed sleep restore cannot be hidden by a stale zero") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: lid, trigger: "start")
    b.failWrites = true
    b.readOverride = [.sleepDisabled: 0]
    let out = e.reconcile(wanted: [], trigger: "stop")
    expect(e.holdsAnything && out.failedRelease.first?.slot == .sleepDisabled, "still responsible")
    b.values[.sleepDisabled] = 0
    e.restoredWithPassword(lid)
    expect(e.reconcile(wanted: [], trigger: "password-restore").released == lid && e.isEmpty, "verified privileged restore")
}

test("a failed retry invalidates the earlier unconfirmed restore") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    var clock = Date()
    e.now = { clock }
    e.reconcile(wanted: lid, trigger: "start")
    b.readOverride = [.sleepDisabled: 1]
    e.reconcile(wanted: [], trigger: "stop")
    b.values[.sleepDisabled] = 1
    b.failWrites = true
    clock = clock.addingTimeInterval(ClaimEngine.retryDelay + 1)
    let retry = e.reconcile(wanted: [], trigger: "retry")
    expect(retry.failedRelease.first?.slot == .sleepDisabled, "retry failed")
    b.readOverride = [.sleepDisabled: 0]
    let check = e.reconcile(wanted: [], trigger: "notification")
    expect(e.holdsAnything && check.released.isEmpty, "a stale zero cannot confirm a failed retry")
}

test("older successful writes marked failed are recovered even after an external classification") {
    let j = openJournal(freshJournalURL())
    let slot = Slot.sleepDisabled.rawValue
    j.log(.init("claim-failed", slot: slot, observed: 0, original: 0, target: 1, status: 0))
    j.setClaim(slot: slot, .init(slot: slot, state: "external", original: nil, target: 1),
               event: .init("claim-skip", slot: slot, observed: 1, target: 1))
    let b = FakeBackend([.sleepDisabled: 1])
    let e = try! ClaimEngine(journal: j, backend: b)
    expect(e.holdsAnything && (try? j.claims()) == [heldLid], "legacy evidence restores ownership")
    expect(e.reconcile(wanted: [], trigger: "launch").released == lid, "stranded sleep setting repaired")
    b.values[.sleepDisabled] = 1
    let next = try! ClaimEngine(journal: j, backend: b)
    next.reconcile(wanted: [], trigger: "launch")
    expect(next.isEmpty && b.writes.count == 1, "a later restore closes that incident")
}

test("immediate stop before the disable becomes visible catches a late one") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    var clock = Date()
    e.now = { clock }
    b.readOverride = [.sleepDisabled: 0]
    e.reconcile(wanted: lid, trigger: "start")
    e.reconcile(wanted: [], trigger: "stop")
    expect(e.holdsAnything && b.writes.last?.1 == 0, "sent restore but the unchanged zero may be stale")
    b.readOverride = nil
    b.values[.sleepDisabled] = 1
    clock = clock.addingTimeInterval(2)
    let out = e.reconcile(wanted: [], trigger: "sleep-restore-check")
    expect(out.released == lid && b.writes.map { $0.1 } == [1, 0, 0], "undo the late disable")
}

test("a slot already at the target is never touched") {
    let b = FakeBackend([.sleepDisabled: 1, .chargerPowerMode: 2, .batteryPowerMode: 0])
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: all, trigger: "start")
    expect(e.state(of: .sleepDisabled) == .external && e.state(of: .chargerPowerMode) == .external, "external, not held")
    expect(e.state(of: .batteryPowerMode) == .held, "the other slot is still claimed")
    expect(b.writes.count == 1, "only one write")
    e.reconcile(wanted: [], trigger: "stop")
    expect(b.values[.sleepDisabled] == 1 && b.values[.chargerPowerMode] == 2, "left as found")
    expect(b.values[.batteryPowerMode] == 0, "claimed slot restored")
}

test("slots are independent: only wanted ones are claimed") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: [.chargerPowerMode], trigger: "start")
    expect(b.values == [.sleepDisabled: 0, .chargerPowerMode: 2, .batteryPowerMode: 0], "charger only")
    e.reconcile(wanted: [.chargerPowerMode, .sleepDisabled], trigger: "setting")
    expect(b.values[.sleepDisabled] == 1, "a setting turned on mid-session is claimed")
    e.reconcile(wanted: [.sleepDisabled], trigger: "setting")
    expect(b.values[.chargerPowerMode] == 0 && b.values[.sleepDisabled] == 1, "a setting turned off mid-session is released alone")
}

test("an existing claim is never overwritten") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    for _ in 0..<5 { e.reconcile(wanted: lid, trigger: "tick") }
    expect(b.writes.count == 1, "one write for five passes")
    expect(e.claims[.sleepDisabled]?.original == 0, "original is still the real original")
}

test("an outside change relinquishes the slot and is left alone") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: [.chargerPowerMode], trigger: "start")
    b.values[.chargerPowerMode] = 1                 // the user picks Low Power
    expect(e.refresh(trigger: "prefs-notification"), "refresh reports the change")
    let out = e.reconcile(wanted: [.chargerPowerMode], trigger: "prefs-notification")
    expect(e.state(of: .chargerPowerMode) == .relinquished, "relinquished")
    expect(out.changed == [.chargerPowerMode], "change reported")
    expect(b.writes.count == 1, "no fight: nothing written")
    e.reconcile(wanted: [], trigger: "stop")
    expect(b.values[.chargerPowerMode] == 1, "the user's choice stays")
    expect(e.isEmpty, "claim cleared at session end")
}

test("changed away and back to the target still stays (it is the user's choice now)") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: [.chargerPowerMode], trigger: "start")
    let clock = Date()
    e.now = { clock }
    b.values[.chargerPowerMode] = 0; e.refresh(trigger: "n"); e.reconcile(wanted: [.chargerPowerMode], trigger: "n")
    expect(e.holdsAnything, "one original reading might be stale")
    e.now = { clock.addingTimeInterval(2) }
    e.reconcile(wanted: [.chargerPowerMode], trigger: "tick")
    b.values[.chargerPowerMode] = 2; e.refresh(trigger: "n"); e.reconcile(wanted: [.chargerPowerMode], trigger: "n")
    expect(e.state(of: .chargerPowerMode) == .relinquished, "not re-claimed mid-session")
    e.reconcile(wanted: [], trigger: "stop")
    expect(b.values[.chargerPowerMode] == 2, "High stays, because the user set it")
}

test("a slot that was already at the target and then changes is relinquished, not claimed") {
    let b = FakeBackend([.sleepDisabled: 1])
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: lid, trigger: "start")
    b.values[.sleepDisabled] = 0                    // the other app ends its own session
    e.refresh(trigger: "n")
    e.reconcile(wanted: lid, trigger: "n")
    expect(e.state(of: .sleepDisabled) == .relinquished, "relinquished")
    expect(b.writes.isEmpty, "never written")
}

test("the next session starts fresh after a relinquish") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: lid, trigger: "start")
    b.values[.sleepDisabled] = 0; e.refresh(trigger: "n"); e.reconcile(wanted: lid, trigger: "n")
    e.reconcile(wanted: [], trigger: "stop")
    e.reconcile(wanted: lid, trigger: "start")
    expect(e.state(of: .sleepDisabled) == .held && b.values[.sleepDisabled] == 1, "claimed again")
}

test("a slot this Mac doesn't have is never claimed") {
    let b = FakeBackend([.sleepDisabled: 0])        // no power modes
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: all, trigger: "start")
    expect(e.claims.keys.sorted { $0.rawValue < $1.rawValue } == [.sleepDisabled], "only the readable slot")
    expect(b.writes.count == 1, "one write")
}

test("a pass that starts in the middle of another one does nothing") {
    let b = FakeBackend()
    let j = openJournal(freshJournalURL())
    let e = try! ClaimEngine(journal: j, backend: b)
    b.duringWrite = { e.refresh(trigger: "tick"); e.reconcile(wanted: lid, trigger: "tick") }
    e.reconcile(wanted: lid, trigger: "start")
    expect(b.writes.count == 1, "one write, not two")
    expect(e.state(of: .sleepDisabled) == .held, "held")
    expect(j.eventKinds().filter { $0 == "claim-intent" }.count == 1 && !j.eventKinds().contains("recover-drop"), "no nested claim in the journal")
    e.reconcile(wanted: [], trigger: "stop")
    expect(b.writes.count == 2 && b.values[.sleepDisabled] == 0, "one restore")
}

test("an outside change that lands during a write is still journaled") {
    let b = FakeBackend()
    let j = openJournal(freshJournalURL())
    let e = try! ClaimEngine(journal: j, backend: b)
    b.duringWrite = { b.values[.chargerPowerMode] = 1 }
    e.reconcile(wanted: lid, trigger: "start")
    expect(e.values[.chargerPowerMode] == 1, "the read after the write picks it up")
    expect(j.count("events", where: "kind='observe' AND slot='power-mode-charger' AND observed=1 AND trigger='start'") == 1, "and journals it as observed")
    expect(j.count("events", where: "kind='observe' AND slot='sleep-disabled'") == 1, "the engine's own write is recorded by its claim event alone")
}

for mode in [Slot.chargerPowerMode, .batteryPowerMode] {
    let wanted: Set<Slot> = [mode]
    test("\(mode) keeps a stale successful write through restart and verifies the exact original") {
        let j = openJournal(freshJournalURL())
        let b = FakeBackend([mode: 1])
        b.readOverride = [mode: 1]
        var e = try! ClaimEngine(journal: j, backend: b)
        e.reconcile(wanted: wanted, trigger: "start")
        expect(e.claims[mode]?.owned == true && e.claims[mode]?.original == 1, "held original Low Power")
        e = try! ClaimEngine(journal: j, backend: b)
        e.reconcile(wanted: wanted, trigger: "resume")
        expect(e.holdsAnything && b.writes.count == 1, "restart never drops or overwrites pending original")
        e.reconcile(wanted: [], trigger: "stop")
        expect(e.holdsAnything && b.writes.map(\.1) == [2, 1], "explicit restore despite stale original")
        b.readOverride = nil
        b.values[mode] = 2
        e.now = { Date().addingTimeInterval(2) }
        let out = e.reconcile(wanted: [], trigger: "verify")
        expect(out.released == wanted && b.values[mode] == 1 && e.isEmpty, "late apply undone")
        expect(!j.eventKinds().contains("claim-skip"), "never misclassified as external")
    }

    test("\(mode) missing readings, failed restores and distinct outside choices") {
        let b = FakeBackend([mode: 0])
        let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
        b.duringWrite = { [weak b] in b?.readOverride = [:] }
        e.reconcile(wanted: wanted, trigger: "start")
        e.reconcile(wanted: [], trigger: "stop")
        expect(e.holdsAnything, "unreadable profile remains owned")
        b.readOverride = nil
        b.failWrites = true
        b.duringWrite = { [weak b] in b?.readOverride = [mode: 0] }
        let failed = e.reconcile(wanted: [], trigger: "verify")
        expect(e.holdsAnything && failed.failedRelease.count == 1, "failed write plus stale original is not success")
        b.failWrites = false
        b.duringWrite = nil
        b.readOverride = nil
        e.now = { Date().addingTimeInterval(31) }
        b.duringWrite = { [weak b] in b?.readOverride = [mode: 2] }
        e.reconcile(wanted: [], trigger: "retry")
        expect(e.holdsAnything, "successful restore still needs verification")
        b.readOverride = [mode: 1]
        e.reconcile(wanted: [], trigger: "outside")
        expect(e.isEmpty && b.writes.count == 3, "new third mode wins during verification")
    }

    test("\(mode) legacy recovery and late stale notification") {
        let j = openJournal(freshJournalURL())
        j.log(.init("claim-failed", slot: mode.rawValue, observed: 0, original: 0, target: 2, status: 0))
        let b = FakeBackend([mode: 2])
        let e = try! ClaimEngine(journal: j, backend: b)
        e.reconcile(wanted: wanted, trigger: "resume")
        expect(e.state(of: mode) == .held && e.claims[mode]?.original == 0, "adopted old successful write")
        b.readOverride = [mode: 0]
        e.refresh(trigger: "stale")
        e.reconcile(wanted: wanted, trigger: "notification")
        b.readOverride = nil
        e.now = { Date().addingTimeInterval(2) }
        e.reconcile(wanted: wanted, trigger: "tick")
        expect(e.state(of: mode) == .held, "fresh retry rejects transient mismatch")
        e.reconcile(wanted: [], trigger: "stop")
        expect(e.isEmpty && b.values[mode] == 0, "original restored")
        expect((try! ClaimEngine(journal: j, backend: b)).isEmpty, "closed incident stays closed")
    }
}

test("setting indicators separate ownership, observed values and pending restores") {
    for slot in Slot.allCases {
        func status(_ claim: ClaimEngine.State?, _ value: Int?, wanted: Bool = true) -> SettingStatus {
            SettingStatus(slot: slot, claim: claim, wanted: wanted, value: value, changed: false)
        }
        expect(status(.held, slot.target).owner == .managing, "managed only with target present")
        expect(status(.external, slot.target).owner == .external, "pre-existing target labeled external")
        expect(status(.held, 0).owner == .uncertain && status(.held, 0).warning, "discrepancy retains responsibility")
        expect(status(.pending, nil).warning, "unknown read is visible")
        expect(status(.held, slot.target, wanted: false).owner == .restoring, "pending restore even while off")
        expect(status(.relinquished, 0).changed && status(.relinquished, 0).owner == .external, "outside change is explicit")
        expect(status(nil, nil).owner == .unavailable, "no false success when claiming failed")
    }
}

test("warnings survive session stop and acknowledgment never drops responsibility") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    var monitor = SettingMonitor()
    func update(_ wanted: Set<Slot>) -> [Slot: SettingStatus] {
        e.refresh(trigger: "notification")
        let out = e.reconcile(wanted: wanted, trigger: "test")
        return monitor.update(engine: e, wanted: wanted, relinquished: out.relinquished)
    }
    let active: Set<Slot> = [.chargerPowerMode, .sleepDisabled]
    _ = update([])
    expect(update(active).values.allSatisfy { !$0.warning }, "our writes do not warn")
    b.values[.sleepDisabled] = 0
    b.values[.chargerPowerMode] = 1
    let changed = update(active)
    expect(changed[.sleepDisabled]?.owner == .uncertain && changed[.sleepDisabled]?.discrepancy == true,
           "ambiguous sleep reading stays our responsibility")
    expect(changed[.chargerPowerMode]?.changed == true && changed[.chargerPowerMode]?.owner == .external,
           "charger handoff visible independently")
    monitor.acknowledge(.chargerPowerMode)
    expect(update(active)[.sleepDisabled]?.needsAcknowledgment == true, "dismissing one warning preserves the others")
    monitor.acknowledge(.sleepDisabled)
    let seen = update(active)
    expect(seen[.sleepDisabled]?.warning == true && e.holdsAnything, "acknowledgment cannot hide an unresolved restore")
    expect(seen[.chargerPowerMode]?.needsAcknowledgment == false && seen[.chargerPowerMode]?.changed == true,
           "acknowledged handoff remains labeled")
    b.values[.sleepDisabled] = 1
    b.values[.batteryPowerMode] = 1
    expect(update(active)[.batteryPowerMode]?.warning == true, "unmanaged change also warns")
    let off = update([])
    expect(off[.batteryPowerMode]?.warning == true && off[.sleepDisabled]?.warning == false, "only outside change survives stop")
    monitor.acknowledge(.batteryPowerMode)
    expect(update([]).values.allSatisfy { !$0.warning }, "dismissed without changing power")
    expect(b.values[.sleepDisabled] == 0 && b.values[.chargerPowerMode] == 1 && b.values[.batteryPowerMode] == 1,
           "sleep restored and outside choices respected")
    _ = update([.chargerPowerMode])
    b.values[.chargerPowerMode] = 0
    let handoff = update([])
    expect(handoff[.chargerPowerMode]?.warning == true && e.isEmpty, "handoff on the last read is visible after stop")
}

test("pre-existing targets warn independently without claiming them") {
    let b = FakeBackend([.sleepDisabled: 1, .batteryPowerMode: 2, .chargerPowerMode: 2])
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    var monitor = SettingMonitor()
    func update(_ wanted: Set<Slot>) -> [Slot: SettingStatus] {
        let out = e.reconcile(wanted: wanted, trigger: "test")
        return monitor.update(engine: e, wanted: wanted, relinquished: out.relinquished)
    }
    expect(update(all).values.allSatisfy { $0.warning && !$0.changed && $0.owner == .external }, "all three are pre-existing")
    monitor.acknowledge(.sleepDisabled)
    expect(update(all).values.filter { $0.warning }.count == 2, "only the selected notice disappears")
    _ = update([])
    expect(update(all).values.allSatisfy { $0.warning }, "the next session warns again")
    expect(b.writes.isEmpty && !e.holdsAnything, "no changes to external settings")
}

// MARK: Crash points

test("uncertain sleep intent at launch is explicitly undone") {
    let url = freshJournalURL()
    let b = FakeBackend()
    do {
        let j = openJournal(url)
        j.setClaim(slot: Slot.sleepDisabled.rawValue,
                   .init(slot: Slot.sleepDisabled.rawValue, state: "pending", original: 0, target: 1), event: .init("claim-intent"))
    }
    let e = try! ClaimEngine(journal: openJournal(url), backend: b)
    expect(e.state(of: .sleepDisabled) == .pending, "pending claim loaded from disk")
    e.reconcile(wanted: [], trigger: "launch")
    e.now = { Date().addingTimeInterval(2) }
    e.reconcile(wanted: [], trigger: "check")
    expect(e.isEmpty && b.writes.map { $0.1 } == [0], "explicit restore even if the disable never landed")
}

test("crash after the write, before the outcome: restored on next launch") {
    let url = freshJournalURL()
    let b = FakeBackend([.sleepDisabled: 1, .chargerPowerMode: 2, .batteryPowerMode: 0])
    do {
        let j = openJournal(url)
        j.setClaim(slot: Slot.sleepDisabled.rawValue,
                   .init(slot: Slot.sleepDisabled.rawValue, state: "pending", original: 0, target: 1), event: .init("claim-intent"))
        j.setClaim(slot: Slot.chargerPowerMode.rawValue,
                   .init(slot: Slot.chargerPowerMode.rawValue, state: "pending", original: 1, target: 2), event: .init("claim-intent"))
    }
    let e = try! ClaimEngine(journal: openJournal(url), backend: b)
    e.reconcile(wanted: [], trigger: "launch")
    expect(b.values[.sleepDisabled] == 0 && b.values[.chargerPowerMode] == 1, "restored to the recorded originals")
    expect(e.isEmpty, "no claims left")
}

test("crash mid-session, session resumes: claim adopted with no extra write") {
    let url = freshJournalURL()
    let b = FakeBackend()
    do {
        let e = try! ClaimEngine(journal: openJournal(url), backend: b)
        e.reconcile(wanted: lid, trigger: "start")   // then the process dies
    }
    let writesBefore = b.writes.count
    let e = try! ClaimEngine(journal: openJournal(url), backend: b)
    e.reconcile(wanted: lid, trigger: "launch")
    expect(e.state(of: .sleepDisabled) == .held && e.claims[.sleepDisabled]?.original == 0, "still held with the real original")
    expect(b.writes.count == writesBefore, "no restore-then-set flicker")
    e.reconcile(wanted: [], trigger: "stop")
    expect(b.values[.sleepDisabled] == 0, "restored at the end")
}

test("crash, then the user changes the setting before relaunch: their change wins") {
    let url = freshJournalURL()
    let b = FakeBackend()
    do {
        let e = try! ClaimEngine(journal: openJournal(url), backend: b)
        e.reconcile(wanted: [.chargerPowerMode], trigger: "start")
    }
    b.values[.chargerPowerMode] = 1
    let writesBefore = b.writes.count
    let e = try! ClaimEngine(journal: openJournal(url), backend: b)
    e.reconcile(wanted: [], trigger: "launch")
    expect(b.values[.chargerPowerMode] == 1 && b.writes.count == writesBefore, "left as the user set it")
    expect(e.isEmpty, "claim dropped")
}

test("crash mid-restore: repeat the idempotent sleep restore") {
    let url = freshJournalURL()
    let b = FakeBackend()
    do {
        let e = try! ClaimEngine(journal: openJournal(url), backend: b)
        e.reconcile(wanted: lid, trigger: "start")
        b.values[.sleepDisabled] = 0                 // the restore write landed, then the process died
    }
    let writesBefore = b.writes.count
    let e = try! ClaimEngine(journal: openJournal(url), backend: b)
    e.reconcile(wanted: [], trigger: "launch")
    e.now = { Date().addingTimeInterval(2) }
    e.reconcile(wanted: [], trigger: "check")
    expect(e.isEmpty && b.writes.count == writesBefore + 1 && b.writes.last?.1 == 0, "confirmed sleep is enabled")
}

// MARK: Failures

test("a failed sleep disable retains intent and backs off before retrying") {
    let b = FakeBackend()
    b.failWrites = true
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    var clock = Date()
    e.now = { clock }
    e.reconcile(wanted: lid, trigger: "start")
    expect(e.state(of: .sleepDisabled) == .pending, "retain ambiguous sleep write")
    for _ in 0..<10 { e.reconcile(wanted: lid, trigger: "tick") }
    expect(b.writes.count == 1, "not retried on every pass")
    b.failWrites = false
    clock = clock.addingTimeInterval(ClaimEngine.retryDelay + 1)
    e.reconcile(wanted: lid, trigger: "tick")
    expect(e.state(of: .sleepDisabled) == .held, "retried after the delay")
}

test("a failed restore keeps the claim, reports it and is retried after a delay") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    var clock = Date()
    e.now = { clock }
    e.reconcile(wanted: [.chargerPowerMode], trigger: "start")
    b.failWrites = true
    let out = e.reconcile(wanted: [], trigger: "stop")
    expect(out.failedRelease.count == 1 && out.failedRelease.first?.original == 0, "failure reported with the original")
    expect(e.state(of: .chargerPowerMode) == .held && e.holdsAnything, "claim kept for a retry")
    b.failWrites = false
    let writes = b.writes.count
    e.reconcile(wanted: [], trigger: "tick")
    expect(b.writes.count == writes && e.holdsAnything, "not retried on the next pass")
    clock = clock.addingTimeInterval(ClaimEngine.retryDelay + 1)
    let retried = e.reconcile(wanted: [], trigger: "tick")
    expect(retried.released == [.chargerPowerMode] && b.values[.chargerPowerMode] == 0 && e.isEmpty, "restored once the delay has passed")
}

test("a failed restore that the app then makes with a password clears the claim") {
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: openJournal(freshJournalURL()), backend: b)
    e.reconcile(wanted: [.chargerPowerMode], trigger: "start")
    b.failWrites = true
    e.reconcile(wanted: [], trigger: "stop")
    b.values[.chargerPowerMode] = 0
    e.restoredWithPassword([.chargerPowerMode])
    e.refresh(trigger: "password-restore")
    e.reconcile(wanted: [], trigger: "password-restore")
    expect(e.isEmpty && b.writes.count == 2, "claim cleared once the value is back, with no further write")
}

// MARK: Journal

test("every step is journaled, with the run it belongs to") {
    let j = openJournal(freshJournalURL())
    j.context = { .init(session: sessionID, onAC: true, battery: 80, lidClosed: false) }
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: j, backend: b)
    e.reconcile(wanted: lid, trigger: "start")
    e.reconcile(wanted: [], trigger: "stop")
    let kinds = j.eventKinds()
    for k in ["observe", "claim-intent", "claim-applied", "restore-intent", "restored"] {
        expect(kinds.contains(k), "journal has \(k)")
    }
    expect(j.count("events", where: "run_id=\(j.runID) AND session=x'000102030405060708090a0b0c0d0e0f' AND on_ac=1 AND battery=80") == kinds.count, "context on every event")
    expect(j.count("events", where: "ts IS NULL OR uptime IS NULL OR tz IS NULL") == 0, "time on every event")
    expect(j.count("runs", where: "pid=\(getpid()) AND boot_id IS NOT NULL AND proc_start IS NOT NULL") == 1, "run records pid and boot id")
    expect(j.count("runs", where: "typeof(boot_id)='blob' AND length(boot_id)=16") == 1, "the boot id is a 16-byte blob")
    j.addRows(Journal.readingTables.sorted().map { table in
        .init(table, table == "cpu" ? ["ts": .real(1), "ticks": .text("[[1,2,3,4]]")]
                   : table == "network" ? ["ts": .real(1), "name": .text("en0")] : ["ts": .real(1)])
    })
    j.addRows([.init("events", ["ts": .real(1), "run_id": .int(j.runID), "kind": .text("forged")])])
    expect(j.count("events", where: "kind='forged'") == 0, "only the readings tables can be written as readings")
    let boot = "(SELECT boot_id FROM runs WHERE id=\(j.runID))"
    expect(j.count("events", where: "boot_id IS NOT \(boot)") == 0, "every event carries the boot id")
    for table in Journal.readingTables.sorted() {
        expect(j.count(table, where: "boot_id IS \(boot) AND typeof(boot_id)='blob'") == 1, "every \(table) row carries the boot id")
    }
    expect(j.count("runs", where: "page_size > 0") == 1, "the run records the page size")
}

test("an unclean exit is noticed on the next launch; a clean one is not") {
    let url = freshJournalURL()
    do { let j = try! Journal.open(at: url); expect(j.beginRun().isEmpty, "first run sees nothing") }
    do { let j = try! Journal.open(at: url); expect(j.beginRun().count == 1, "second run sees the unclean first"); j.endRun() }
    do { let j = try! Journal.open(at: url); expect(j.beginRun().isEmpty, "third run sees a clean second") }
}

test("expiry removes old rows and respects the cap, but never claims") {
    let j = openJournal(freshJournalURL())
    j.setClaim(slot: "sleep-disabled", .init(slot: "sleep-disabled", state: "held", original: 0, target: 1), event: .init("claim-applied"))
    for i in 0..<50 { j.log(.init("tick", detail: "\(i)")) }
    j.addRows(Journal.readingTables.sorted().map { table in
        var columns: [String: Journal.Value] = ["ts": .real(Date().timeIntervalSince1970)]
        if table == "cpu" { columns["ticks"] = .text("[[1,2,3,4]]") }
        if table == "network" { columns["name"] = .text("en0") }
        return .init(table, columns)
    })
    expect(j.prune(retention: 3600, eventCap: 1000) == 0, "nothing is old yet")
    expect(j.prune(retention: 3600, eventCap: 10) > 0, "cap trims the oldest")
    expect(j.count("events") <= 11, "at most the cap (plus the prune record)")
    let future = Date().addingTimeInterval(7200)
    j.prune(now: future, retention: 3600, eventCap: 1000)
    for table in Journal.readingTables.sorted() { expect(j.count(table) == 0, "old \(table) rows removed") }
    expect((try? j.claims())?.count == 1, "claims untouched")
}

test("a corrupt journal is moved aside and a fresh one started") {
    let url = freshJournalURL()
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(repeating: 0x41, count: 8192).write(to: url)
    let j = try? Journal.open(at: url)
    expect(j != nil, "opens")
    let files = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
    expect(files.contains { $0.hasPrefix("journal.corrupt-") }, "old file kept aside")
}

test("a journal that fails to open for a passing reason is left where it is") {
    let url = freshJournalURL()
    do {
        let j = openJournal(url)
        j.setClaim(slot: heldLid.slot, heldLid, event: .init("claim-applied"))
        j.close()
    }
    chmod(url.path, 0)                              // unreadable: the open fails, the file is sound
    var failure: Error?
    do { _ = try Journal.open(at: url) } catch { failure = error }
    chmod(url.path, 0o644)
    expect((failure as? Journal.JournalError)?.isCorruption == false, "the failure is thrown, and isn't taken for damage")
    expect(siblings(of: url).allSatisfy { !$0.contains(".corrupt-") && !$0.contains(".old-") }, "nothing was moved aside")
    expect((try? Journal.open(at: url).claims()) == [heldLid], "the claim is still there once the journal opens again")
    typealias E = Journal.JournalError
    expect(!E.exec(5, "database is locked").isCorruption && !E.exec(13, "database or disk is full").isCorruption
           && !E.exec(10, "disk I/O error").isCorruption && !E.open(14, "unable to open database file").isCorruption,
           "busy, full, I/O and can't-open errors are not damage")
    expect(E.exec(11, "malformed").isCorruption && E.exec(26, "not a database").isCorruption && E.exec(11 | 1 << 8, "malformed").isCorruption,
           "only SQLite's corrupt and not-a-database codes are, extended codes included")
}

test("a journal from a newer version is refused and left in place") {
    let url = freshJournalURL()
    do {
        let j = openJournal(url)
        j.setClaim(slot: heldLid.slot, heldLid, event: .init("claim-applied"))
        try! j.execute("PRAGMA user_version=99")
        j.close()
    }
    var refused = false
    do { _ = try Journal.open(at: url) } catch Journal.JournalError.newerSchema(let version) { refused = version == 99 } catch {}
    expect(refused, "refused, naming the schema it found")
    expect(siblings(of: url).contains("journal.db") && siblings(of: url).allSatisfy { !$0.contains(".corrupt-") && !$0.contains(".old-") },
           "the file is where it was")
    expect((try? Journal.openReadOnly(at: url)) == nil, "and it isn't read either")
}

test("a journal opened for reading can be read and nothing else") {
    let url = freshJournalURL()
    let j = openJournal(url)
    j.setClaim(slot: heldLid.slot, heldLid, event: .init("claim-applied"))
    let reader = try? Journal.openReadOnly(at: url)
    expect(reader != nil && reader?.count("events") == 1 && (try? reader?.claims()) == [heldLid], "it reads what the writer wrote")
    var errors = 0
    reader?.onError = { _ in errors += 1 }
    reader?.log(.init("tick"))
    expect(errors > 0 && j.count("events") == 1, "a write is refused and reported")
    let missing = freshJournalURL()
    expect((try? Journal.openReadOnly(at: missing)) == nil && !FileManager.default.fileExists(atPath: missing.path), "nothing is created")
    // A copy nobody else has open: no write-ahead log beside it, and a folder that can't be written to.
    reader?.close()
    j.close()
    let folder = url.deletingLastPathComponent().appendingPathComponent("copy-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let copy = folder.appendingPathComponent("journal.db")
    try? FileManager.default.copyItem(at: url, to: copy)
    try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
    let alone = try? Journal.openReadOnly(at: copy)
    expect(alone?.count("events") == 1, "a copy that nothing else has open is read as it stands")
    expect((try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.count == 1, "and nothing is created beside it")
    try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
}

test("claims that can't be read stop the engine, and are never taken for none") {
    let b = FakeBackend([.sleepDisabled: 1])        // at the target, as a held slot is
    let j = openJournal(freshJournalURL())
    j.setClaim(slot: heldLid.slot, heldLid, event: .init("claim-applied"))
    try! j.execute("ALTER TABLE claims RENAME TO claims_away")
    expect((try? j.claims()) == nil, "the failed read throws")
    expect((try? ClaimEngine(journal: j, backend: b)) == nil, "and no engine starts without the claims")
    try! j.execute("ALTER TABLE claims_away RENAME TO claims")
    let e = try! ClaimEngine(journal: j, backend: b)
    e.reconcile(wanted: lid, trigger: "launch")
    expect(e.state(of: .sleepDisabled) == .held && e.claims[.sleepDisabled]?.original == 0, "the held claim and its original survive")
    e.reconcile(wanted: [], trigger: "stop")
    expect(b.values[.sleepDisabled] == 0, "so the original is restored")
    var errors: [String] = []
    j.onError = { errors.append($0) }
    expect(j.select("SELECT 1 UNION ALL SELECT abs(-9223372036854775807 - 1)").isEmpty && errors.count == 1,
           "a query that fails partway is reported and gives no rows")
    j.close()
    expect((try? j.claims()) == nil && (try? ClaimEngine(journal: j, backend: b)) == nil, "a closed journal can't be read either")
}

test("journal values convert to integers without trapping") {
    expect(Journal.Value.int(Int64.max).int == Int.max && Journal.Value.int(Int64.min).int == Int.min, "integers keep every bit")
    expect(Journal.Value.real(2.9).int == 2 && Journal.Value.real(-2.9).int == -2, "a real is truncated toward zero")
    expect(Journal.Value.real(.infinity).int == nil && Journal.Value.real(.nan).int == nil && Journal.Value.real(1e30).int == nil,
           "a real that no integer can hold gives nil")
    expect(Journal.Value.text("7").int == nil && Journal.Value.null.int == nil, "nothing else is a number")
}

test("if the journal can't be written, no system change is made") {
    let j = openJournal(freshJournalURL())
    let b = FakeBackend()
    let e = try! ClaimEngine(journal: j, backend: b)
    j.close()
    e.reconcile(wanted: lid, trigger: "start")
    expect(b.writes.isEmpty && b.values[.sleepDisabled] == 0, "nothing written to the system")
}

// MARK: Small pieces

test("fallback polling backs off from 10 seconds to 5 minutes and resets") {
    var backoff = Backoff()
    let seq = (0..<8).map { _ in backoff.next() }
    expect(seq == [10, 20, 40, 80, 160, 300, 300, 300], "doubling with a ceiling: \(seq)")
    backoff.reset()
    expect(backoff.next() == 10, "reset returns to the minimum")
}

test("without the notification, settings are polled while a claim is held") {
    var polls = 0, needed = true
    let watcher = PrefsWatcher(forcePolling: true, backoff: Backoff(minimum: 0.05, maximum: 0.1)) { trigger in
        if trigger == "poll" { polls += 1 }
    }
    watcher.pollingNeeded = { needed }
    expect(!watcher.isSubscribed, "not subscribed")
    spin(0.2)
    expect(polls == 0, "nothing is polled until the first decision point")
    watcher.kick()
    spin(0.6)
    expect(polls >= 2, "polling repeats (\(polls) polls)")
    needed = false
    spin(0.3)                                       // the poll already scheduled still fires
    let settled = polls
    watcher.kick()
    spin(0.3)
    expect(polls == settled, "and stops once nothing is held")
}

test("only one process can hold the instance lock") {
    let url = tmp.appendingPathComponent("owner.lock")
    var first: InstanceLock? = InstanceLock(at: url)
    expect(first != nil, "first takes it")
    expect(InstanceLock(at: url) == nil, "second is refused")
    first = nil
    expect(InstanceLock(at: url) != nil, "free again once released")
}

test("core kinds are named after the performance levels, fastest first") {
    func groups(_ clusters: [String: [Int]], _ levels: [(name: String?, cores: Int?)]) -> [String] {
        SystemInfo.coreGroups(clusters: clusters, levels: levels).map { "\($0.name) \($0.cores)" }
    }
    expect(groups(["E": [0, 1, 2, 3], "P": [4, 5, 6, 7, 8, 9]], [("Performance", 6), ("Efficiency", 4)])
           == ["Performance [4, 5, 6, 7, 8, 9]", "Efficiency [0, 1, 2, 3]"], "performance and efficiency cores")
    expect(groups(["E": [0, 1, 2, 3], "P": [4, 5, 6, 7]], [("Performance", 4), ("Efficiency", 4)])
           == ["Performance [4, 5, 6, 7]", "Efficiency [0, 1, 2, 3]"], "the same with as many of each")
    expect(groups(["M": [0, 1, 2, 3], "P": [4, 5]], [("Super", 2), ("Performance", 4)])
           == ["Super [4, 5]", "Performance [0, 1, 2, 3]"], "a type the kernel names differently takes the level with its core count")
    expect(groups(["M": [0, 1], "P": [2, 3]], [("Super", 2), ("Performance", 2)])
           == ["Super [2, 3]", "Performance [0, 1]"], "the same with as many of each")
    expect(groups(["E": [0, 1], "P": [2, 3]], []) == ["Performance [2, 3]", "Efficiency [0, 1]"], "plain names when the kernel gives none")
    expect(groups(["P": [1, 0]], [("Performance", 2)]) == ["CPU [0, 1]"], "one kind of core is just the CPU")
}

test("power modes are read from what pmset prints") {
    let custom = """
        Battery Power:
         Sleep On Power Button 1
         lowpowermode         0
         powermode            1
         displaysleep         2
        AC Power:
         Sleep On Power Button 1
         powermode            2
         displaysleep         10
        """
    let modes = SystemPower.parsePowerModes(custom)
    expect(modes?.battery == 1 && modes?.charger == 2, "one mode per power source")
    let desktop = SystemPower.parsePowerModes("AC Power:\n powermode            0\n sleep                1\n")
    expect(desktop != nil && desktop?.battery == nil && desktop?.charger == 0, "a Mac with no battery has only the charger's")
    expect(SystemPower.parsePowerModes("AC Power:\n sleep                1\n") == nil, "no modes on a Mac without them")
}

test("CPU time: raw counters round-trip and difference into percentages") {
    let before: [[UInt32]] = [[100, 50, 800, 0], [10, 10, 480, 0]]
    let after: [[UInt32]] = [[160, 70, 1220, 0], [10, 10, 980, 0]]
    expect(CPUTicks.parse(CPUTicks.json(after)) ?? [] == after, "the JSON form reads back unchanged")
    expect(CPUTicks.json(before) == "[[100,50,800,0],[10,10,480,0]]", "one [user, system, idle, nice] entry per core")
    let d = CPUTicks.delta(from: before, to: after)
    expect(d?.busy ?? [] == [80, 0] && d?.total ?? [] == [500, 500], "busy and all ticks per core")
    expect(ActivityRow(ts: 0, coreBusy: d?.busy, coreTotal: d?.total).cpu == 8, "80 busy of 1000 ticks is 8%")
    expect(CPUTicks.delta(from: before, to: [[1, 1, 1, 1]]) == nil, "a different number of cores isn't compared")
    let wrapped = CPUTicks.delta(from: [[UInt32.max - 9, 0, 0, 0]], to: [[10, 0, 30, 0]])
    expect(wrapped?.busy ?? [] == [20] && wrapped?.total ?? [] == [50], "a counter that wraps still differences correctly")
    expect(CPUTicks.parse("[[1,2,3]]") == nil && CPUTicks.parse("nonsense") == nil, "anything else isn't taken for readings")
}

/// Writes one moment's readings the way the sampler does, for the history checks.
func addMoment(_ j: Journal, ts: Double, ticks: [[UInt32]], interfaces: [(String, Int, Int64, Int64)] = [], snapshot: Bool = false,
               session: Bool = false) {
    var rows: [Journal.Row] = [
        .init("samples", ["ts": .real(ts), "on_ac": .int(1), "lid_closed": .int(0), "thermal": .int(0),
                          "session": session ? .blob(sessionID) : .null]),
        .init("cpu", ["ts": .real(ts), "ticks": .text(CPUTicks.json(ticks))]),
        .init("memory", ["ts": .real(ts), "wire_count": .int(100), "active_count": .int(200), "compressor_page_count": .int(10),
                         "inactive_count": .int(50), "free_count": .int(40)]),
    ]
    for (name, type, received, sent) in interfaces {
        rows.append(.init("network", ["ts": .real(ts), "name": .text(name), "type": .int(Int64(type)),
                                      "snapshot": .int(snapshot ? 1 : 0), "ibytes": .int(received), "obytes": .int(sent)]))
    }
    j.addRows(rows)
}

test("network: native counters cross one or several 4 GiB boundaries without wrapping") {
    let j = openJournal(freshJournalURL())
    let sampler = ActivitySampler()
    let t = 1_800_000_000.0
    let wrap: UInt64 = 1 << 32
    func sample(_ offset: Double, _ rx: UInt64, _ tx: UInt64, link: Int64 = 1) -> ActivityRow? {
        var wifi = NetworkInterface(name: "en1", type: 6, values: [rx, tx])
        wifi.lastChange = link
        sampler.readInterfaces = { [wifi] in [wifi] }
        return sampler.tick(now: Date(timeIntervalSince1970: t + offset), context: .init()).row
    }
    _ = sample(-5, 0, 0)
    _ = sample(0, wrap - 7, wrap - 3)
    let one = sample(5, wrap + 3, wrap + 5)
    expect(one?.netIn == 10 && one?.netOut == 8, "both directions cross 4 GiB")
    let many = sample(60, 4 * wrap + 13, 3 * wrap + 15)
    expect(many?.netIn == Double(3 * wrap + 10) && many?.netOut == Double(2 * wrap + 10), "multiple boundaries between samples")
    expect(sample(65, 1, 100)?.netIn == nil, "a decrease starts a new baseline")
    expect(sample(70, 11, 104)?.netIn == 10, "the next interval is usable")
    expect(sample(75, 8 * wrap, 7 * wrap, link: 2)?.netIn == nil, "a reconnect can increase both counters")
    _ = sample(120, 8 * wrap + 20, 7 * wrap + 10, link: 2)
    j.addRows(sampler.takePending())
    let rows = ActivityHistory.rows(journal: j, start: t, end: t + 180)
    expect(rows.map(\.netIn) == [nil, 10, many?.netIn, nil, 10, nil, 20], "journal and live deltas agree")
    let fine = DetailHistory.load(journal: j, start: t, end: t + 180, columns: 36)
    expect(fine.interfaceIn["en1"]?[1] == 2 && fine.netOut[1] == 1.6 && fine.netIn[13] == nil, "fine detail and reset")
    let wide = DetailHistory.load(journal: j, start: t, end: t + 180, columns: 3)
    let buckets = ActivityHistory.buckets(journal: j, start: t, end: t + 180, bucket: 60)
    let bytes = Double(3 * wrap + 20)
    expect(wide.netIn[1] == bytes / 60 && wide.netIn[2] == nil, "detail snapshots remember intervening resets")
    expect(buckets.count == 3 && buckets[1].netIn == bytes && buckets[2].netIn == nil, "wide history keeps full deltas and skips resets")
}

test("network: schema 6 remains readable and upgrades without a traffic spike") {
    let url = freshJournalURL()
    let old = openJournal(url)
    let t = 1_800_000_000.0
    for i in 0...1 {
        addMoment(old, ts: t + Double(i * 5), ticks: [[0,0,0,0]], interfaces: [("en1", 6, Int64(i * 1024), 0)], snapshot: true)
    }
    try! old.execute("ALTER TABLE network DROP COLUMN counter_start; PRAGMA user_version=6")
    old.close()
    let reader = try! Journal.openReadOnly(at: url)
    expect(ActivityHistory.rows(journal: reader, start: t, end: t + 10).last?.netIn == 1024, "read-only legacy history")
    reader.close()
    let j = openJournal(url)
    addMoment(j, ts: t + 10, ticks: [[0,0,0,0]], interfaces: [("en1", 6, 14_518_053_523, 233_739_451)], snapshot: true)
    try! j.execute("UPDATE network SET counter_start = ts WHERE ts >= \(t + 10)")
    let rows = ActivityHistory.rows(journal: j, start: t, end: t + 15)
    expect(rows.map(\.netIn) == [nil, 1024, nil], "old rows preserved, new source starts fresh")
}

test("history: rows are worked out from the raw readings") {
    let j = openJournal(freshJournalURL())
    let t0 = 1_800_000_000.0
    // Wi-Fi (en0) and a VPN tunnel (utun0, not a physical interface) carrying the same traffic.
    addMoment(j, ts: t0, ticks: [[0, 0, 0, 0]], interfaces: [("en0", 6, 1000, 500), ("utun0", 1, 900, 400)], snapshot: true)
    addMoment(j, ts: t0 + 5, ticks: [[100, 0, 400, 0]], interfaces: [("en0", 6, 6000, 1500), ("utun0", 1, 5900, 1400)])
    addMoment(j, ts: t0 + 10, ticks: [[100, 0, 900, 0]])                        // nothing changed on any interface
    addMoment(j, ts: t0 + 15, ticks: [[350, 0, 1150, 0]], interfaces: [("en0", 6, 6100, 1500)], session: true)
    let rows = ActivityHistory.rows(journal: j, start: t0, end: t0 + 60)
    expect(rows.count == 4, "one row per moment (got \(rows.count))")
    expect(rows.first?.cpu == nil, "the first reading has nothing to compare with")
    expect(rows.dropFirst().map { $0.cpu ?? -1 } == [20, 0, 50], "CPU from neighboring readings")
    expect(rows.dropFirst().map { $0.netIn ?? -1 } == [5000, 0, 100], "traffic on physical interfaces only, zero when nothing was written")
    expect(rows.dropFirst().map { $0.netOut ?? -1 } == [1000, 0, 0] && rows[1].netSeconds == 5, "sent bytes, over the time between moments")
    expect(rows[1].memWired == 100 * (j.select("SELECT page_size FROM runs").first?.first?.double ?? 0), "memory in bytes from page counts")
    expect(rows.map(\.session) == [false, false, false, true] && rows[0].onAC == true, "state copied from the sample")
}

test("history: nothing is compared across a restart or before a snapshot") {
    let j = openJournal(freshJournalURL())
    let t0 = 1_800_000_000.0
    addMoment(j, ts: t0, ticks: [[0, 0, 0, 0]], interfaces: [("en0", 6, 1000, 500)])            // no snapshot yet
    addMoment(j, ts: t0 + 5, ticks: [[100, 0, 400, 0]], interfaces: [("en0", 6, 2000, 600)])
    addMoment(j, ts: t0 + 10, ticks: [[100, 0, 900, 0]], interfaces: [("en0", 6, 2500, 600)], snapshot: true)
    addMoment(j, ts: t0 + 15, ticks: [[100, 0, 1400, 0]], interfaces: [("en0", 6, 2600, 600)])
    try! j.execute("UPDATE cpu SET boot_id = x'00' WHERE ts >= \(t0 + 10)")
    try! j.execute("UPDATE network SET boot_id = x'00' WHERE ts >= \(t0 + 15)")
    try! j.execute("UPDATE samples SET boot_id = x'00' WHERE ts >= \(t0 + 15)")
    let rows = ActivityHistory.rows(journal: j, start: t0, end: t0 + 60)
    expect(rows.map { $0.netIn ?? -1 } == [-1, -1, -1, -1], "no traffic figure until a snapshot, and none across a new boot")
    expect(rows.map { $0.cpu ?? -1 } == [-1, 20, -1, 0], "no CPU figure across a new boot")
    // A moment long after the last: the app wasn't running in between.
    addMoment(j, ts: t0 + 1000, ticks: [[100, 0, 1500, 0]])
    expect(ActivityHistory.rows(journal: j, start: t0 + 900, end: t0 + 1100).first?.cpu == nil, "no figure across a long gap")
}

test("history: wide views take the last reading of each bucket") {
    let j = openJournal(freshJournalURL())
    let t0 = 1_800_000_000.0                       // a multiple of 60
    for minute in 0..<4 {
        for step in 0..<12 {
            let n = UInt32(minute * 12 + step + 1)
            let traffic = Int64(n) * 1000
            // Busy a tenth of the time in the first two minutes, half of it after that.
            let busy = minute < 2 ? n * 50 : 1200 + (n - 24) * 250
            addMoment(j, ts: t0 + Double(minute) * 60 + Double(step) * 5 + 2, ticks: [[busy, 0, n * 500 - busy, 0]],
                      interfaces: [("en0", 6, traffic, traffic / 2)], snapshot: step == 0)
        }
    }
    let rows = ActivityHistory.buckets(journal: j, start: t0 + 60, end: t0 + 240, bucket: 60)
    expect(rows.count == 3, "one row per bucket in range (got \(rows.count))")
    expect(rows.map { ($0.cpu ?? -1).rounded() } == [10, 50, 50], "CPU between the last readings of neighboring buckets")
    expect(rows.map { $0.netSeconds ?? -1 } == [60, 60, 60] && rows.map { $0.netIn ?? -1 } == [12000, 12000, 12000],
           "traffic between the last snapshots of neighboring buckets")
    expect(rows.allSatisfy { $0.memActive != nil && $0.onAC == true }, "memory and state per bucket")
}

test("detail: every signal for a range, one value per column") {
    let j = openJournal(freshJournalURL())
    let t0 = 1_800_000_000.0
    // Each reading: 20% user and 10% system on the one core; 1000 bytes down and 200 up per 5 s on Wi-Fi.
    for step in 0..<24 {
        let n = UInt32(step)
        addMoment(j, ts: t0 + Double(step) * 5 + 1, ticks: [[n * 100, n * 50, n * 350, 0]],
                  interfaces: [("en0", 6, Int64(n) * 1000, Int64(n) * 200), ("utun0", 1, Int64(n) * 900, 0)], snapshot: step % 12 == 0,
                  session: step >= 12)
    }
    j.addRows([.init("power", ["ts": .real(t0 + 1), "system_load": .int(24_000), "system_power_in": .int(30_000),
                               "system_voltage_in": .int(20_000), "system_current_in": .int(1_500)]),
               .init("battery", ["ts": .real(t0 + 1), "percent": .int(80), "voltage": .int(12_000), "amperage": .int(-500)])])
    j.log(.init("session-start", trigger: "user"))
    let fine = DetailHistory.load(journal: j, start: t0, end: t0 + 120, columns: 600)
    expect(fine.bucket == 5 && fine.count == 24, "never finer than the readings (got \(fine.bucket)s, \(fine.count) columns)")
    expect(fine.cpuUser[0] == nil && fine.cpuUser[5] == 20 && fine.cpuSystem[5] == 10 && fine.cpu(5) == 30, "user and system shares of CPU time")
    expect(fine.cores[5] ?? [] == [30], "each core's own percent busy")
    expect(fine.netIn[5] == 200 && fine.netOut[5] == 40 && fine.interfaces == ["en0"], "rates per second on physical interfaces, by name")
    expect(fine.systemLoad[0] == 24 && fine.voltageIn[0] == 20 && fine.batteryWatts(0) == -6, "power in watts; the battery's from its volts and amps")
    expect(fine.session[5] == false && fine.session[20] == true && fine.recorded.allSatisfy { $0 }, "state per column")
    expect(fine.column(at: t0 + 27) == 5 && fine.time(5) == t0 + 27.5, "columns on a fixed grid of time")
    expect(fine.powerSources(0).map { $0.adapter + $0.battery } == 24, "the adapter's and the battery's parts add up to the system's draw")
    var mixed = DetailSeries()
    mixed.systemLoad = [60, 60, 60, 60]; mixed.powerIn = [0, 61.3, 30, 0]
    mixed.batteryVoltage = [12, 12, 12, 12]; mixed.batteryCurrent = [-4.8, -0.05, -2.5, 0]; mixed.onAC = [false, true, true, true]
    expect(mixed.powerSources(0)! == (0, 60) && mixed.powerSources(1)! == (60, 0) && mixed.powerSources(3)! == (60, 0),
           "one source takes the whole draw, however its own reading differs")
    expect(mixed.powerSources(2)! == (30, 30), "both sources share the draw in proportion to their readings")
    // A reading a minute: an hour on battery losing 10%, half an hour charging, then on battery again.
    var drain = DetailSeries()
    drain.bucket = 60; drain.count = 121
    drain.recorded = [Bool](repeating: true, count: 121)
    drain.onAC = (0..<121).map { $0 > 60 && $0 < 90 }
    drain.batteryFull = [Double?](repeating: 5000, count: 121)
    drain.batteryCharge = (0..<121).map { (i: Int) -> Double? in
        let minutes = Double(i)
        if i <= 60 { return 4000 - minutes * 500 / 60 }
        if i < 90 { return 3500 + (minutes - 60) * 20 }
        return 4080 - (minutes - 90) * 500 / 60
    }
    drain.batteryPercent = drain.batteryCharge.map { $0.map { ($0 / 50).rounded() } }
    drain.batteryCurrent = drain.onAC.map { $0 == true ? 2 : -1 }
    expect(abs((drain.batteryRate(charging: false) ?? 0) - 10) < 0.01, "the drain rate counts only the time on battery (got \(drain.batteryRate(charging: false) ?? -1))")
    expect(abs((drain.batteryRate(charging: true) ?? 0) - 24) < 0.01, "the charge rate counts only the time on the charger")
    let charged = drain.slice(start: 0, end: 80 * 60)
    expect(charged.endsOnAC == true && abs((charged.chargeRemaining ?? 0) - 22.4 / 24 * 3600) < 60, "a series that ends on the charger counts up to full")
    var mislabeled = drain
    mislabeled.onAC = [Bool?](repeating: false, count: 121)
    expect(abs((mislabeled.batteryRate(charging: false) ?? 0) - 10) < 0.01, "readings taken while charge flows in are never drain evidence")
    mislabeled.onAC = [Bool?](repeating: true, count: 121)
    expect(abs((mislabeled.batteryRate(charging: true) ?? 0) - 24) < 0.01, "nor are readings taken while it flows out charge evidence")
    // The forecast: a reading counts by what the Mac was doing and how long ago.
    func reading(_ watts: Double, age: Double = 0, session: Bool = true, onAC: Bool? = false) -> BatteryForecast.Reading {
        .init(age: age, watts: watts, session: session, onAC: onAC)
    }
    let w = { BatteryForecast.weight(of: $0) }
    expect(w(reading(1)) > w(reading(1, onAC: true)) && w(reading(1, onAC: true)) > w(reading(1, session: false))
           && w(reading(1, session: false)) > w(reading(1, session: false, onAC: true)), "a session counts above none, and battery above the charger")
    expect(w(reading(1, age: 2 * 3600)) == 0.25 && w(reading(1, age: 6 * 3600)) == 0.0625, "older readings count for less, gently")
    expect(BatteryForecast.watts(from: (0..<4).map { _ in reading(20) }) == nil, "a few readings are nothing to go by")
    expect(BatteryForecast.watts(from: (0..<5).map { _ in reading(20) } + [reading(-40)]) == 20, "a negative draw is a glitch")
    let mixed10 = (0..<10).map { _ in reading(10) } + (0..<10).map { _ in reading(50, session: false, onAC: true) }
    expect(abs((BatteryForecast.watts(from: mixed10) ?? 0) - (10 + 50 * 0.1) / 1.1) < 1e-9, "the average leans toward the readings that count most")
    var timed = brief4()
    func brief4() -> DetailSeries {
        // Readings 55 seconds apart land in neighboring columns; the rate goes by their own times.
        var s = DetailSeries()
        s.bucket = 60; s.count = 8
        s.recorded = [Bool](repeating: true, count: 8); s.onAC = [Bool?](repeating: false, count: 8)
        s.batteryPercent = [Double?](repeating: 50, count: 8); s.batteryFull = [Double?](repeating: 6000, count: 8)
        s.batteryCurrent = [Double?](repeating: -1, count: 8)
        s.batteryCharge = (0..<8).map { 3000 - Double($0) * 55 }
        s.batteryTime = (0..<8).map { Double($0) * 55 }
        return s
    }
    expect(abs((timed.batteryRate(charging: false) ?? 0) - 60) < 0.01, "elapsed time is the readings' own, not the columns'")
    timed.batteryTime = (0..<8).map { Double($0) * 40 }
    expect(timed.batteryRate(charging: false) == nil, "so seven readings 40 seconds apart are under five minutes")
    let brief = drain.slice(start: 0, end: 4 * 60)
    expect(brief.batteryRate(charging: false) == nil, "under five minutes on battery is no evidence")
    drain.batteryCharge = [Double?](repeating: nil, count: 121)
    expect(abs((drain.batteryRate(charging: false) ?? 0) - 10) < 0.7, "whole percents do when there is no charge in mAh")
    drain.onAC = [Bool?](repeating: true, count: 121)
    expect(drain.batteryRate(charging: false) == nil, "no drain estimate without time on battery")
    var sparse = DetailSeries()
    sparse.bucket = 5; sparse.count = 40
    sparse.recorded = (0..<40).map { [0, 2, 3, 38].contains($0) }
    let held = sparse.heldColumns()
    expect(held[1] == 0 && held[2] == 2 && held[4] == nil && held[37] == nil && held[38] == 38,
           "a state holds over a missed column but not over a long silence")
    let part = fine.slice(start: t0 + 25, end: t0 + 150)
    expect(part.count == 25 && part.cpuUser[0] == 20 && part.netIn[0] == 200 && part.time(0) == t0 + 27.5, "a slice keeps its columns on the same grid")
    expect(part.recorded[18] && !part.recorded[19] && part.cpuUser[24] == nil, "a slice is empty past what was loaded")
    let wide = DetailHistory.load(journal: j, start: t0, end: t0 + 120, columns: 2)
    expect(wide.bucket == 60 && wide.count == 2, "wider columns for fewer of them")
    expect(wide.cpu(1) == 30 && wide.netIn[1] == 200, "the same figures from the last reading of each column")
    expect(DetailHistory.bucket(forSpan: 30 * 86400, columns: 800) == 3600, "a month in hourly columns")
    expect(DetailHistory.load(journal: j, start: Date().timeIntervalSince1970 - 60, end: Date().timeIntervalSince1970 + 60, columns: 400).events.contains { $0.kind == "session-start" },
           "events in the range")
}

test("detail: sleeps are clipped to the range, and a crowded range keeps its newest events") {
    let j = openJournal(freshJournalURL())
    let t0 = 1_800_000_000.0
    // Asleep twice before the range (the second time into it), and once inside it with no wake recorded.
    let times = [("sleep", t0 - 500), ("wake", t0 - 400), ("sleep", t0 - 100), ("wake", t0 + 50), ("sleep", t0 + 200)]
    for (index, event) in times.enumerated() {
        j.log(.init(event.0))
        try! j.execute("UPDATE events SET ts = \(event.1) WHERE id = \(index + 1)")
    }
    addMoment(j, ts: t0 + 200.5, ticks: [[0, 0, 0, 0]])     // a reading already under way as the Mac went down
    addMoment(j, ts: t0 + 260, ticks: [[1, 0, 1, 0]])
    let s = DetailHistory.load(journal: j, start: t0, end: t0 + 300, columns: 60)
    expect(s.sleeps.map { [$0.start, $0.end] } == [[t0, t0 + 50], [t0 + 200, t0 + 260]],
           "one sleep reaching into the range, one ending at the next reading (got \(s.sleeps))")
    expect(s.events.map(\.kind) == ["wake", "sleep"], "the events inside the range")
    try! j.execute("""
        INSERT INTO events(run_id, ts, kind) WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i <= \(DetailHistory.maxEvents))
        SELECT \(j.runID), \(t0 + 1000) + i, 'lid' FROM n
        """)
    let crowded = DetailHistory.load(journal: j, start: t0 + 1000, end: t0 + 10_000, columns: 60).events
    expect(crowded.count == DetailHistory.maxEvents && crowded.first?.ts == t0 + 1002 && crowded.last?.ts == t0 + 1001 + Double(DetailHistory.maxEvents),
           "one more than the limit drops the oldest, and the rest stay oldest first")
}

test("a row a minute long always takes the minute's readings") {
    let sampler = ActivitySampler()
    sampler.rowInterval = 60                        // as in Low Power Mode
    let ctx = Journal.Context()
    let t = Date()
    _ = sampler.tick(now: t, context: ctx)
    let first = sampler.tick(now: t.addingTimeInterval(60), context: ctx)
    expect(first.row != nil && first.minute, "the first row takes them")
    let tooEarly = sampler.tick(now: t.addingTimeInterval(110), context: ctx)
    expect(tooEarly.row == nil && !tooEarly.minute, "no row before its time")
    let early = sampler.tick(now: t.addingTimeInterval(114.5), context: ctx)   // 54.5 s on: early, within a timer's leeway
    expect(early.row != nil && early.minute, "a row that closes a little early takes them too")
}

test("the detail summary counts the time each reading stands for") {
    /// Two minutes of 5-second columns, with a reading in the given columns.
    func series(readings: [Int]) -> DetailSeries {
        var s = DetailSeries()
        s.bucket = 5; s.count = 24; s.firstBucket = 360_000_000
        s.start = 1_800_000_000; s.end = s.start + 120
        s.recorded = (0..<24).map { readings.contains($0) }
        return s
    }
    func near(_ a: Double?, _ b: Double) -> Bool { a.map { abs($0 - b) < 1e-9 } ?? false }
    func values(_ value: Double, at columns: [Int]) -> [Double?] { (0..<24).map { columns.contains($0) ? value : nil } }
    let all = Array(0..<24)

    // A reading in every column.
    var dense = series(readings: all)
    dense.systemLoad = values(36, at: all); dense.netIn = values(100, at: all)
    dense.session = (0..<24).map { $0 < 12 }
    expect(near(dense.energy, 1.2), "36 W for two minutes is 1.2 Wh")
    expect(near(dense.bytes(at: dense.netIn), 12_000), "100 bytes a second for two minutes")
    expect(dense.seconds(on: dense.session) == 60, "a state on in half the columns")

    // Power read once a minute among readings every 5 seconds.
    var minutely = series(readings: all)
    minutely.systemLoad = values(36, at: [0, 12])
    expect(near(minutely.energy, 0.65), "a power reading counts for the minute before it, within the series")
    expect(near(minutely.average(of: minutely.systemLoad), 36), "an average takes the readings alone")
    expect(minutely.powerSpans().map(\.columns) == [0...0, 1...12], "each power reading reaches back to the one before")
    expect(minutely.lastReading(in: minutely.systemLoad, at: 11) == 0 && minutely.lastReading(in: minutely.systemLoad, at: 12) == 12,
           "the latest reading at or before a column")

    // Low Power Mode: every reading a minute apart.
    var slow = series(readings: [0, 12])
    slow.systemLoad = values(36, at: [0, 12]); slow.netIn = values(100, at: [0, 12])
    slow.session = (0..<24).map { [0, 12].contains($0) ? true : nil }
    slow.lidClosed = (0..<24).map { $0 == 0 ? true : $0 == 12 ? false : nil }
    expect(near(slow.energy, 0.65), "energy from readings a minute apart")
    expect(near(slow.bytes(at: slow.netIn), 6_500), "a rate counts for every column back to the reading before it")
    expect(slow.seconds(on: slow.session) == 65 && slow.seconds(on: slow.lidClosed) == 60, "a state holds until the next reading")
    var late = series(readings: [3])
    late.netIn = values(100, at: [3])
    expect(near(late.bytes(at: late.netIn), 2_000), "the first rate counts from the start of the series")

    // A long silence between readings is counted as silence.
    var broken = series(readings: [0, 1, 23])
    broken.bucket = 60
    broken.systemLoad = values(60, at: [0, 23]); broken.netIn = values(100, at: [1, 23])
    broken.session = (0..<24).map { [0, 1, 23].contains($0) ? true : nil }
    expect(near(broken.energy, 2), "after a gap a power reading counts for one minute")
    expect(near(broken.bytes(at: broken.netIn), 12_000), "after a gap a rate counts for its own column")
    expect(broken.seconds(on: broken.session) == 180, "a state doesn't hold across a long silence")

    // Hourly columns, each with an averaged reading.
    var hourly = series(readings: all)
    hourly.bucket = 3600
    hourly.systemLoad = values(10, at: all)
    expect(near(hourly.energy, 240) && hourly.reach == 1 && hourly.columnsPerMinute == 1, "wide columns count once each")
    expect(dense.reach == 30 && dense.columnsPerMinute == 12, "how many 5-second columns a reading can stand for")

    let empty = series(readings: [])
    var unread = empty
    unread.systemLoad = values(0, at: []); unread.netIn = values(0, at: [])
    expect(unread.energy == nil && unread.bytes(at: unread.netIn) == nil && unread.average(of: unread.systemLoad) == nil,
           "no figure without a reading")
    expect(empty.columns(from: empty.start + 10, to: empty.start + 31) == 2..<7, "the columns that cover a stretch of time")
    expect(empty.columns(from: empty.start - 50, to: empty.start + 500) == 0..<24 && empty.columns(from: empty.end + 5, to: empty.end + 50).isEmpty,
           "columns stay within the series")
}

test("the activity sampler queues raw readings and batches them for one write") {
    let sampler = ActivitySampler()
    sampler.rowInterval = 5
    let ctx = Journal.Context(session: sessionID, onAC: true, battery: 77, lidClosed: false)
    var t = Date()
    var rows: [ActivityRow] = []
    var readings = 0, minutes = 0
    for _ in 0..<12 {                      // twelve one-second ticks, as with the popup open
        Thread.sleep(forTimeInterval: 0.04)   // let real CPU time pass, so every reading has a delta
        t = t.addingTimeInterval(1)
        let r = sampler.tick(now: t, context: ctx)
        if r.reading.cpu != nil { readings += 1 }
        if let row = r.row { rows.append(row) }
        if r.minute { minutes += 1 }
    }
    expect(readings == 12, "a live reading on every tick")
    expect(rows.count == 2 && minutes == 1, "one row per five seconds, and the first also takes the minute's readings")
    expect(rows[0].cpu == nil && rows[1].cpu != nil, "CPU needs two readings")
    expect(rows.allSatisfy { $0.session && $0.onAC == true && $0.memWired != nil }, "rows carry memory and state")
    expect(rows[0].swapUsed != nil && rows[0].battery != nil, "the minute's row has the slow readings")
    expect(rows[1].swapUsed == nil && rows[1].battery == nil && rows[1].systemMilliwatts == nil && rows[1].memPressure == nil,
           "and the row after it has none of them")
    let pending = sampler.takePending()
    expect(!pending.isEmpty && sampler.takePending().isEmpty, "readings wait in memory until taken, once")
    func count(_ table: String) -> Int { pending.filter { $0.table == table }.count }
    expect(count("samples") == 2 && count("cpu") == 2 && count("memory") == 2 && count("system") == 1, "one row per source per moment")
    let network = pending.filter { $0.table == "network" }
    let snapshot = network.filter { $0.columns["snapshot"]?.int == 1 }
    expect(!snapshot.isEmpty && Set(snapshot.compactMap { $0.columns["ts"]?.double }).count == 1,
           "every interface is written once as a snapshot")
    expect(network.count < snapshot.count * 2, "after that, only interfaces that changed")
    let ticks = pending.first { $0.table == "cpu" }?.columns["ticks"]?.string.flatMap(CPUTicks.parse)
    expect(ticks?.count == ProcessInfo.processInfo.processorCount, "raw counters for every core")
    let j = openJournal(freshJournalURL())
    j.addRows(pending)
    expect(j.count("cpu") == 2 && j.count("samples", where: "run_id=\(j.runID) AND typeof(session)='blob'") == 2, "stored as read")
    let read = ActivityHistory.rows(journal: j, start: t.timeIntervalSince1970 - 60, end: t.timeIntervalSince1970 + 1)
    expect(read.count == 2 && read[1].cpu != nil && read[1].cpu == rows[1].cpu, "history gives the same figures back")
    expect(SystemInfo.coreGroups.reduce(0) { $0 + $1.cores.count } == ProcessInfo.processInfo.processorCount, "every core belongs to one kind")
    if CommandLine.arguments.contains("--live") {
        print("  core kinds: \(SystemInfo.coreGroups.map { "\($0.name) \($0.cores)" })")
        for row in pending where row.table != "network" && row.table != "memory" {
            print("  \(row.table): " + row.columns.keys.sorted().map { "\($0)=\(row.columns[$0]!)" }.joined(separator: " ").prefix(400))
        }
        print("  network snapshot: \(snapshot.compactMap { $0.columns["name"]?.string })")
        print("  adapter: \(ActivitySampler.adapterDetails() ?? "none")")
        for row in snapshot where row.columns["type"]?.int.map(NetworkInterface.isPhysical) == true {
            if let name = row.columns["name"]?.string, let rx = row.columns["ibytes"]?.int, let tx = row.columns["obytes"]?.int {
                print("  \(name) bytes in/out: \(rx) / \(tx)")
            }
        }
        print("  live slots: \(SystemPower.shared.read())")
    }
}

test("a journal from an older version is moved aside and a fresh one started") {
    let url = freshJournalURL()
    do {
        let j = openJournal(url)
        j.addRows([.init("samples", ["ts": .real(1)])])
        try! j.execute("PRAGMA user_version=1")
        j.close()
    }
    let j = try? Journal.open(at: url)
    expect(j != nil, "opens")
    expect(j?.count("samples") == 0, "the new journal is empty")
    let kept = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
    expect(kept.contains { $0.hasPrefix("journal.old-") }, "the old one is kept beside it")
}

test("a session start records when the session began and when it ends") {
    let j = openJournal(freshJournalURL())
    let begin = Date(timeIntervalSince1970: 1_800_000_000), end = begin.addingTimeInterval(3600)
    j.log(.init("session-start", trigger: "user", sessionStart: begin, sessionEnd: end))
    j.log(.init("session-start", trigger: "user", sessionStart: begin))
    expect(j.count("events", where: "session_start = '\(Journal.timestamp(begin))' AND session_end = '\(Journal.timestamp(end))'") == 1, "a timed start records both")
    expect(j.count("events", where: "session_start IS NOT NULL AND session_end IS NULL") == 1, "an indefinite start records no end")
    expect(j.count("events", where: "CAST(strftime('%s', session_end) AS INTEGER) = 1800003600") == 1, "SQLite can read the text back as a time")
}

// MARK: Live (real system settings; opt-in)

if CommandLine.arguments.contains("--live-claims") {
    test("LIVE: the real battery energy mode is claimed, relinquished and recovered") {
        let slot = Slot.batteryPowerMode
        let backend = SystemPower.shared
        guard let start = backend.read()[slot], start != slot.target else {
            print("  skipped: no battery energy mode on this Mac, or it is already High")
            return
        }
        guard SystemPower.sudoPmset(slot.pmsetArguments(start)).ok else {
            print("  skipped: Nightrise's sudoers rule isn't installed")
            return
        }
        defer { _ = SystemPower.sudoPmset(slot.pmsetArguments(start)) }
        let url = freshJournalURL()
        var engine = try! ClaimEngine(journal: openJournal(url), backend: backend)
        var wanted: Set<Slot> = [slot]
        var notifications = 0
        let watcher = PrefsWatcher { trigger in
            notifications += 1
            engine.refresh(trigger: trigger)
            engine.reconcile(wanted: wanted, trigger: trigger)
        }
        expect(watcher.isSubscribed, "subscribed to the power settings notification")
        expect(LidWatcher(onEvent: {}).isSubscribed, "subscribed to the lid event")

        engine.reconcile(wanted: wanted, trigger: "start")
        expect(engine.state(of: slot) == .held && backend.read()[slot] == slot.target, "claimed: now High")
        spin(1.0)
        expect(notifications >= 1, "our own write was notified")
        expect(engine.state(of: slot) == .held, "and did not look like an outside change")

        let other = start == 1 ? 0 : 1
        _ = SystemPower.sudoPmset(slot.pmsetArguments(other))     // someone else changes it
        spin(1.5)
        expect(engine.state(of: slot) == .relinquished, "outside change noticed from the notification alone")
        wanted = []
        engine.reconcile(wanted: wanted, trigger: "stop")
        expect(backend.read()[slot] == other && engine.isEmpty, "left as the outside change set it")

        // Crash recovery: claim, lose the process state, come back with only the journal.
        _ = SystemPower.sudoPmset(slot.pmsetArguments(start))
        spin(0.5)
        wanted = [slot]
        engine.refresh(trigger: "start")
        engine.reconcile(wanted: wanted, trigger: "start")
        expect(backend.read()[slot] == slot.target, "claimed again")
        wanted = []
        engine = try! ClaimEngine(journal: openJournal(url), backend: backend)   // the "next launch"
        engine.reconcile(wanted: wanted, trigger: "launch")
        expect(backend.read()[slot] == start && engine.isEmpty, "restored from the journal to \(start)")
        spin(0.5)
        _ = watcher
    }
}

try? FileManager.default.removeItem(at: tmp)
print(failures == 0 ? "\nAll \(checks) checks passed." : "\n\(failures) of \(checks) checks FAILED.")
exit(failures == 0 ? 0 : 1)
