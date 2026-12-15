import Foundation
import SQLite3

/// Nightrise's journal: one SQLite database holding the current claims on system settings, an
/// append-only history of everything Nightrise observed or attempted, one row per app launch, and
/// the raw activity readings, one table per source.
///
/// Readings are stored exactly as the system reported them: cumulative counters stay counters,
/// nothing is averaged or converted before it is written, and anything shown in the app is
/// worked out when the rows are read. Every row carries its own time and boot id, so each table
/// can be read without a join.
///
/// `claims` is the state the app recovers from after a crash; `events` is the record of how it got
/// there. They are written in the same transaction, so they can never disagree.
///
/// A journal can be used from any thread: every use of the database connection takes `lock`.
/// `context` and `onError` are set once, before the journal is handed to another thread.
public final class Journal: @unchecked Sendable {
    public static let schemaVersion: Int32 = 7
    private(set) var counterStartSQL = "counter_start"

    public enum JournalError: Error, CustomStringConvertible {
        /// `open` and `exec` carry SQLite's result code and its message.
        case open(Int32, String), exec(Int32, String), newerSchema(Int64), olderSchema(Int64)
        public var description: String {
            switch self {
            case .newerSchema(let v): return "The journal was written by a newer version of Nightrise (schema \(v))"
            case .olderSchema(let v): return "The journal was written by an older version of Nightrise (schema \(v))"
            case .open(_, let m): return "Couldn't open the journal: \(m)"
            case .exec(_, let m): return "The journal reported an error: \(m)"
            }
        }

        /// A read-only connection was refused because it would have had to create a file.
        var needsWritableFolder: Bool {
            switch self {
            case .open(let code, _), .exec(let code, _): return [SQLITE_CANTOPEN, SQLITE_READONLY].contains(code & 0xff)
            default: return false
            }
        }

        /// True when SQLite found the file itself damaged or not a database. Every other failure
        /// (a busy database, a full disk, a permissions or I/O error) says nothing about the
        /// file's contents and may pass.
        public var isCorruption: Bool {
            switch self {
            case .open(let code, _), .exec(let code, _):
                return [SQLITE_CORRUPT, SQLITE_NOTADB].contains(code & 0xff)   // the low byte is the primary code
            case .newerSchema, .olderSchema:
                return false
            }
        }
    }

    /// A value bound into a statement.
    public enum Value: Sendable {
        case int(Int64), real(Double), text(String), blob(Data), null

        public var double: Double? {
            switch self {
            case .int(let v): return Double(v)
            case .real(let v): return v
            default: return nil
            }
        }
        /// A real is truncated toward zero; one that no `Int` can hold gives nil.
        public var int: Int? {
            switch self {
            case .int(let v): return Int(v)
            case .real(let v): return Int(exactly: v.rounded(.towardZero))
            default: return nil
            }
        }
        public var string: String? { if case .text(let s) = self { return s }; return nil }
        public var data: Data? { if case .blob(let d) = self { return d }; return nil }
        public static func opt(_ v: Data?) -> Value { v.map { .blob($0) } ?? .null }
        public static func opt(_ v: Int?) -> Value { v.map { .int(Int64($0)) } ?? .null }
        public static func opt(_ v: Int64?) -> Value { v.map { .int($0) } ?? .null }
        public static func opt(_ v: Double?) -> Value { v.map { .real($0) } ?? .null }
        public static func opt(_ v: String?) -> Value { v.map { .text($0) } ?? .null }
        public static func opt(_ v: Bool?) -> Value { v.map { .int($0 ? 1 : 0) } ?? .null }
    }

    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()
    public let url: URL
    /// This boot's session id (16 raw bytes; UUIDs are stored as blobs). It is written on the
    /// run and on every event and reading, so a reboot between two rows shows without a join.
    private let bootID = SystemInfo.bootSessionUUID
    /// The row in `runs` for this process; every event and sample points at it.
    public private(set) var runID: Int64 = 0
    /// Called with a description when a write fails, so the app can surface it.
    public var onError: ((String) -> Void)?

    // MARK: Opening

    /// Opens (creating if needed) the journal at `url`. A file that SQLite finds damaged, or a
    /// journal from an unsupported older version, is moved aside once and a fresh one started, so neither can
    /// lock the app out for good. Every other failure is thrown with the file left in place: it
    /// may hold the claims needed to restore settings, and the trouble may pass.
    public static func open(at url: URL) throws -> Journal {
        do {
            return try Journal(url: url)
        } catch let error as JournalError {
            let label: String
            if case .olderSchema = error { label = "old" } else if error.isCorruption { label = "corrupt" } else { throw error }
            let name = "\(url.deletingPathExtension().lastPathComponent).\(label)-\(Int(Date().timeIntervalSince1970))"
            let aside = url.deletingLastPathComponent().appendingPathComponent(name).appendingPathExtension(url.pathExtension)
            guard FileManager.default.fileExists(atPath: url.path),
                  (try? FileManager.default.moveItem(at: url, to: aside)) != nil else { throw error }
            // The write-ahead log goes with it: it can hold the journal's latest writes.
            for suffix in ["-wal", "-shm"] { try? FileManager.default.moveItem(atPath: url.path + suffix, toPath: aside.path + suffix) }
            return try Journal(url: url)
        }
    }

    /// Opens an existing journal for reading only, as another process may while Nightrise
    /// itself writes to it. Nothing is created, upgraded or moved aside.
    public static func openReadOnly(at url: URL) throws -> Journal {
        try Journal(readOnly: url)
    }

    private init(readOnly url: URL) throws {
        self.url = url
        try connect(SQLITE_OPEN_READONLY)
        do {
            let version: Int64
            do {
                version = try queryInt("PRAGMA user_version") ?? 0
            } catch let error as JournalError where error.needsWritableFolder {
                // A write-ahead-log database that nothing else has open has no shared-memory
                // file, and a read-only connection can't create one. With no writer the file
                // can't change, so it is safe to read it as it stands.
                sqlite3_close(db); db = nil
                try connect(SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, name: Self.immutableURI(url))
                version = try queryInt("PRAGMA user_version") ?? 0
            }
            if version == 6 { counterStartSQL = "NULL"; return }
            guard version == Int64(Self.schemaVersion) else {
                throw version > Int64(Self.schemaVersion) ? JournalError.newerSchema(version) : JournalError.olderSchema(version)
            }
        } catch {
            sqlite3_close(db); db = nil
            throw error
        }
    }

    private static func immutableURI(_ url: URL) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#")
        return "file:" + (url.path.addingPercentEncoding(withAllowedCharacters: allowed) ?? url.path) + "?immutable=1"
    }

    private func connect(_ flags: Int32, name: String? = nil) throws {
        let code = sqlite3_open_v2(name ?? url.path, &db, flags | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db); db = nil
            throw JournalError.open(code, msg)
        }
        sqlite3_busy_timeout(db, 3000)
    }

    private init(url: URL) throws {
        self.url = url
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try connect(SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        do {
            // WAL keeps readers (e.g. the sqlite3 command line tool) from blocking the app.
            // fullfsync makes a durable commit actually reach the disk on macOS.
            try exec("PRAGMA journal_mode=WAL")
            try exec("PRAGMA fullfsync=ON")
            try exec("PRAGMA synchronous=FULL")
            try migrate()
        } catch {
            sqlite3_close(db); db = nil
            throw error
        }
    }

    deinit { sqlite3_close(db) }

    public func close() {
        lock.lock(); defer { lock.unlock() }
        sqlite3_close(db); db = nil
    }

    private func migrate() throws {
        let version = try queryInt("PRAGMA user_version") ?? 0
        if version > Int64(Self.schemaVersion) {
            // Written by a newer Nightrise: don't guess at its meaning.
            throw JournalError.newerSchema(version)
        }
        guard version < Int64(Self.schemaVersion) else { return }
        if version == 6 {
            // NULL identifies legacy route counters. Preserve every existing row.
            try exec("BEGIN IMMEDIATE; ALTER TABLE network ADD COLUMN counter_start REAL; PRAGMA user_version=7; COMMIT;")
            return
        }
        // A journal from an earlier version isn't upgraded: `open` moves it aside and starts a
        // fresh one. (Version 0 is a new, empty file.)
        if version >= 1 { throw JournalError.olderSchema(version) }
        try exec(Self.schemaSQL)
    }

    /// The readings tables written through `addRows`.
    public static let readingTables: Set<String> = ["samples", "cpu", "memory", "network", "battery", "power", "system"]

    /// The kernel's memory statistics (`vm_statistics64`), one column per field, in pages or as
    /// cumulative counts.
    public static let memoryColumns = [
        "free_count", "active_count", "inactive_count", "wire_count", "zero_fill_count", "reactivations",
        "pageins", "pageouts", "faults", "cow_faults", "lookups", "hits", "purges", "purgeable_count",
        "speculative_count", "decompressions", "compressions", "swapins", "swapouts", "compressor_page_count",
        "throttled_count", "external_page_count", "internal_page_count", "total_uncompressed_pages_in_compressor",
    ]

    /// An interface's counters and link facts (`if_data64`), one column per field.
    public static let networkColumns = [
        "ibytes", "obytes", "ipackets", "opackets", "ierrors", "oerrors", "iqdrops", "imcasts", "omcasts",
        "collisions", "noproto", "baudrate", "mtu", "flags",
    ]

    /// The power controller's telemetry: its key for each reading, and the column it is stored in.
    public static let powerColumns: [(key: String, column: String)] = [
        ("SystemVoltageIn", "system_voltage_in"), ("SystemCurrentIn", "system_current_in"), ("SystemPowerIn", "system_power_in"),
        ("SystemLoad", "system_load"), ("BatteryPower", "battery_power"),
        ("SystemEnergyConsumed", "system_energy_consumed"), ("WallEnergyEstimate", "wall_energy_estimate"),
        ("AdapterEfficiencyLoss", "adapter_efficiency_loss"), ("SystemEffectiveTotalLoad", "system_effective_total_load"),
        ("AccumulatedSystemEnergyConsumed", "accumulated_system_energy_consumed"),
        ("AccumulatedSystemLoad", "accumulated_system_load"), ("SystemLoadAccumulatorCount", "system_load_accumulator_count"),
        ("AccumulatedSystemPowerIn", "accumulated_system_power_in"), ("SystemPowerInAccumulatorCount", "system_power_in_accumulator_count"),
        ("AccumulatedBatteryPower", "accumulated_battery_power"), ("BatteryPowerAccumulatorCount", "battery_power_accumulator_count"),
        ("AccumulatedBatteryDischarge", "accumulated_battery_discharge"), ("BatteryDischargeAccumulatorCount", "battery_discharge_accumulator_count"),
        ("AccumulatedWallEnergyEstimate", "accumulated_wall_energy_estimate"),
        ("AccumulatedAdapterEfficiencyLoss", "accumulated_adapter_efficiency_loss"), ("AdapterEfficiencyLossAccumulatorCount", "adapter_efficiency_loss_accumulator_count"),
        ("AccumSystemEffectiveTotalLoad", "accum_system_effective_total_load"), ("AccumSystemEffectiveTotalLoadCount", "accum_system_effective_total_load_count"),
        ("PowerTelemetryErrorCount", "power_telemetry_error_count"),
    ]

    /// The whole schema. Each readings table has its own time (`ts`, Unix seconds) and `boot_id`.
    public static let schemaSQL: String = {
        func ints(_ names: [String]) -> String { names.map { "\($0) INTEGER" }.joined(separator: ", ") }
        return """
        BEGIN;
        CREATE TABLE IF NOT EXISTS runs(
            id INTEGER PRIMARY KEY AUTOINCREMENT, started_at REAL NOT NULL, pid INTEGER, proc_start REAL,
            boot_id BLOB, app_version TEXT, app_build TEXT, os_version TEXT, model TEXT, cpu_layout TEXT,
            uid INTEGER, schema INTEGER, exited_at REAL, clean_exit INTEGER NOT NULL DEFAULT 0, page_size INTEGER);
        CREATE TABLE IF NOT EXISTS events(
            id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER NOT NULL, ts REAL NOT NULL, tz INTEGER,
            uptime REAL, kind TEXT NOT NULL, slot TEXT, observed INTEGER, original INTEGER, target INTEGER,
            trigger TEXT, session BLOB, status INTEGER, duration_ms REAL,
            on_ac INTEGER, battery INTEGER, lid_closed INTEGER, detail TEXT,
            session_start TEXT, session_end TEXT, boot_id BLOB);
        CREATE INDEX IF NOT EXISTS events_ts ON events(ts);
        CREATE TABLE IF NOT EXISTS claims(
            slot TEXT PRIMARY KEY, state TEXT NOT NULL, original INTEGER, target INTEGER NOT NULL,
            claimed_at REAL NOT NULL, run_id INTEGER, session BLOB);
        -- One row per reading moment. session, on_ac, lid_closed and power_mode are copies of
        -- what the events say was true at that moment; thermal is a reading.
        CREATE TABLE IF NOT EXISTS samples(
            id INTEGER PRIMARY KEY AUTOINCREMENT, run_id INTEGER NOT NULL, ts REAL NOT NULL, boot_id BLOB,
            uptime REAL, session BLOB, on_ac INTEGER, lid_closed INTEGER, power_mode INTEGER, thermal INTEGER);
        CREATE INDEX IF NOT EXISTS samples_ts ON samples(ts);
        -- ticks: a JSON array with [user, system, idle, nice] for each core, in core order.
        CREATE TABLE IF NOT EXISTS cpu(
            id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, boot_id BLOB, ticks TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS cpu_ts ON cpu(ts);
        CREATE TABLE IF NOT EXISTS memory(
            id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, boot_id BLOB, \(ints(memoryColumns)));
        CREATE INDEX IF NOT EXISTS memory_ts ON memory(ts);
        -- One row per interface, written when its counters changed; once a minute every
        -- interface is written, with snapshot = 1.
        CREATE TABLE IF NOT EXISTS network(
            id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, boot_id BLOB, name TEXT NOT NULL,
            type INTEGER, snapshot INTEGER NOT NULL DEFAULT 0, \(ints(networkColumns)), counter_start REAL);
        CREATE INDEX IF NOT EXISTS network_ts ON network(ts);
        CREATE TABLE IF NOT EXISTS battery(
            id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, boot_id BLOB, update_time INTEGER,
            voltage INTEGER, amperage INTEGER, instant_amperage INTEGER,
            raw_current_capacity INTEGER, raw_max_capacity INTEGER, design_capacity INTEGER, nominal_charge_capacity INTEGER,
            cycle_count INTEGER, is_charging INTEGER, external_connected INTEGER, fully_charged INTEGER,
            percent INTEGER, time_remaining INTEGER);
        CREATE INDEX IF NOT EXISTS battery_ts ON battery(ts);
        CREATE TABLE IF NOT EXISTS power(
            id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, boot_id BLOB, \(ints(powerColumns.map(\.column))));
        CREATE INDEX IF NOT EXISTS power_ts ON power(ts);
        CREATE TABLE IF NOT EXISTS system(
            id INTEGER PRIMARY KEY AUTOINCREMENT, ts REAL NOT NULL, boot_id BLOB,
            swap_total INTEGER, swap_used INTEGER, swap_avail INTEGER, load1 REAL, load5 REAL, load15 REAL,
            idle_s REAL, mem_pressure INTEGER);
        CREATE INDEX IF NOT EXISTS system_ts ON system(ts);
        PRAGMA user_version=\(schemaVersion);
        COMMIT;
        """
    }()

    // MARK: Runs

    public struct RunInfo {
        public var appVersion: String?, appBuild: String?
        public init(appVersion: String? = nil, appBuild: String? = nil) {
            self.appVersion = appVersion; self.appBuild = appBuild
        }
    }

    /// Records this process launch. Returns the ids of earlier runs that never exited cleanly
    /// (a crash, force quit or power loss) and marks them as noticed.
    @discardableResult
    public func beginRun(_ info: RunInfo = RunInfo()) -> [Int64] {
        lock.lock(); defer { lock.unlock() }
        var unclean: [Int64] = [], id: Int64?
        // One transaction, so the runs marked as noticed are exactly the ones returned.
        let committed = transaction(durable: false) {
            do { unclean = try queryInts("SELECT id FROM runs WHERE clean_exit=0 AND exited_at IS NULL") } catch { return report("select") }
            run("UPDATE runs SET exited_at=? WHERE clean_exit=0 AND exited_at IS NULL", [.real(Date().timeIntervalSince1970)], inTransaction: true)
            run("""
                INSERT INTO runs(started_at,pid,proc_start,boot_id,app_version,app_build,os_version,model,cpu_layout,uid,schema,page_size)
                VALUES(?,?,?,?,?,?,?,?,?,?,?,?)
                """,
                [.real(Date().timeIntervalSince1970), .int(Int64(getpid())), .opt(SystemInfo.processStartTime),
                 .opt(bootID), .opt(info.appVersion), .opt(info.appBuild),
                 .text(SystemInfo.osVersion), .opt(SystemInfo.hardwareModel), .opt(SystemInfo.cpuLayout),
                 .int(Int64(getuid())), .int(Int64(Self.schemaVersion)), .int(Int64(SystemInfo.pageSize))],
                inTransaction: true)
            if !failed { id = sqlite3_last_insert_rowid(db) }
        }
        guard committed, let id else { return [] }
        runID = id
        return unclean
    }

    /// Marks this run as having quit normally.
    public func endRun() {
        run("UPDATE runs SET exited_at=?, clean_exit=1 WHERE id=?", [.real(Date().timeIntervalSince1970), .int(runID)], durable: true)
    }

    // MARK: Events

    /// What was true around an event; supplied by the app.
    public struct Context {
        /// The running session's id (a UUID's 16 bytes), if one is running.
        public var session: Data?
        public var onAC: Bool?, battery: Int?, lidClosed: Bool?
        /// The power mode in effect (the charger's or the battery's, whichever is in use):
        /// 0 automatic, 1 low power, 2 high power. Recorded with activity samples.
        public var powerMode: Int?
        public init(session: Data? = nil, onAC: Bool? = nil, battery: Int? = nil, lidClosed: Bool? = nil, powerMode: Int? = nil) {
            self.session = session; self.onAC = onAC; self.battery = battery; self.lidClosed = lidClosed
            self.powerMode = powerMode
        }
    }

    public struct Event {
        public var kind: String
        public var slot: String?, observed: Int?, original: Int?, target: Int?
        public var trigger: String?, status: Int?, durationMs: Double?, detail: String?
        /// For an event that turns stay awake on (a start, an extension or a resume): when the
        /// session began and when it is due to end. The end is nil for an indefinite session;
        /// both are nil for other events. Stored as ISO 8601 text with the local UTC offset,
        /// like 2026-12-01T11:27:33-08:00.
        public var sessionStart: Date?, sessionEnd: Date?
        public init(_ kind: String, slot: String? = nil, observed: Int? = nil, original: Int? = nil, target: Int? = nil,
                    trigger: String? = nil, status: Int? = nil, durationMs: Double? = nil, detail: String? = nil,
                    sessionStart: Date? = nil, sessionEnd: Date? = nil) {
            self.kind = kind; self.slot = slot; self.observed = observed; self.original = original; self.target = target
            self.trigger = trigger; self.status = status; self.durationMs = durationMs; self.detail = detail
            self.sessionStart = sessionStart; self.sessionEnd = sessionEnd
        }
    }

    /// Supplies the context recorded with each event.
    public var context: () -> Context = { Context() }

    /// Appends an event. `durable` forces it to disk before returning; use it for anything a
    /// crash must not lose (an intent to change a system setting). Plain history can wait for
    /// the next durable write.
    public func log(_ e: Event, durable: Bool = false) {
        lock.lock()
        transaction(durable: durable) { insert(e) }
        lock.unlock()
        onEvent?()
    }

    /// Called after each event is appended, on the thread that logged it.
    public var onEvent: (() -> Void)?

    /// A date as ISO 8601 text with the local UTC offset, e.g. 2026-12-01T11:27:33-08:00.
    public static func timestamp(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = .current
        return formatter.string(from: date)
    }

    private func insert(_ e: Event) {
        let c = context()
        run("""
            INSERT INTO events(run_id,ts,tz,uptime,kind,slot,observed,original,target,trigger,session,status,duration_ms,on_ac,battery,lid_closed,detail,session_start,session_end,boot_id)
            VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            [.int(runID), .real(Date().timeIntervalSince1970), .int(Int64(TimeZone.current.secondsFromGMT())),
             .real(SystemInfo.continuousUptime), .text(e.kind), .opt(e.slot), .opt(e.observed), .opt(e.original),
             .opt(e.target), .opt(e.trigger), .opt(c.session), .opt(e.status), .opt(e.durationMs),
             .opt(c.onAC), .opt(c.battery), .opt(c.lidClosed), .opt(e.detail), .opt(e.sessionStart.map(Self.timestamp)), .opt(e.sessionEnd.map(Self.timestamp)), .opt(bootID)],
            inTransaction: true)
    }

    // MARK: Claims

    public struct ClaimRow: Equatable {
        public var slot: String, state: String, original: Int?, target: Int
        public init(slot: String, state: String, original: Int?, target: Int) {
            self.slot = slot; self.state = state; self.original = original; self.target = target
        }
    }

    /// Every claim on record. Throws when they can't be read, because an empty answer would
    /// tell the caller that nothing is held and the originals recorded here would be lost.
    public func claims() throws -> [ClaimRow] {
        lock.lock(); defer { lock.unlock() }
        var out: [ClaimRow] = []
        try query("SELECT slot,state,original,target FROM claims") { s in
            out.append(ClaimRow(slot: String(cString: sqlite3_column_text(s, 0)),
                                state: String(cString: sqlite3_column_text(s, 1)),
                                original: sqlite3_column_type(s, 2) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(s, 2)),
                                target: Int(sqlite3_column_int64(s, 3))))
        }
        return out
    }

    /// Older builds deleted the claim on a stale read even when pmset succeeded.
    /// A later claim-skip or external-end does not undo that write. A restore does.
    func unrestoredOriginal(_ slot: Slot) throws -> Int? {
        lock.lock(); defer { lock.unlock() }
        var original: Int?
        try query("""
            SELECT kind,original,target FROM events WHERE slot=? AND
                (kind='restored' OR (kind='claim-failed' AND status=0)
                 OR (slot!='sleep-disabled' AND kind='relinquish' AND original IS NOT NULL))
            ORDER BY id DESC LIMIT 1
            """, [.text(slot.rawValue)]) { row in
            guard String(cString: sqlite3_column_text(row, 0)) == "claim-failed",
                  sqlite3_column_type(row, 1) == SQLITE_INTEGER,
                  sqlite3_column_int64(row, 2) == slot.target else { return }
            let value = Int(sqlite3_column_int64(row, 1))
            if (0..<slot.target).contains(value) { original = value }
        }
        return original
    }

    /// Writes (or with `row == nil`, removes) a slot's claim together with the event explaining
    /// it, durably and atomically. Returns false if the write failed.
    @discardableResult
    public func setClaim(slot: String, _ row: ClaimRow?, event: Event) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return transaction(durable: true) {
            if let row {
                run("INSERT OR REPLACE INTO claims(slot,state,original,target,claimed_at,run_id,session) VALUES(?,?,?,?,?,?,?)",
                    [.text(slot), .text(row.state), .opt(row.original), .int(Int64(row.target)),
                     .real(Date().timeIntervalSince1970), .int(runID), .opt(context().session)], inTransaction: true)
            } else {
                run("DELETE FROM claims WHERE slot=?", [.text(slot)], inTransaction: true)
            }
            insert(event)
        }
    }

    // MARK: Readings

    /// One row for one of the readings tables: column name to value.
    public struct Row: Sendable {
        public var table: String
        public var columns: [String: Value]
        public init(_ table: String, _ columns: [String: Value]) { self.table = table; self.columns = columns }
    }

    /// Appends readings in one transaction (the once-a-minute batch). The boot id is added to
    /// every row. Not forced to disk: a lost reading is harmless, and flushing the disk every
    /// minute is not.
    public func addRows(_ rows: [Row]) {
        guard !rows.isEmpty else { return }
        lock.lock(); defer { lock.unlock() }
        transaction(durable: false) {
            for row in rows where Self.readingTables.contains(row.table) {
                var cols = row.columns
                if row.table == "samples" { cols["run_id"] = .int(runID) }
                cols["boot_id"] = .opt(bootID)
                let names = cols.keys.sorted()
                run("INSERT INTO \(row.table)(\(names.joined(separator: ","))) VALUES(\(names.map { _ in "?" }.joined(separator: ",")))",
                    names.map { cols[$0]! }, inTransaction: true)
            }
        }
    }

    /// Runs SQL that returns no rows, such as an edit made by hand. For diagnostics and the checks.
    public func execute(_ sql: String) throws {
        lock.lock(); defer { lock.unlock() }
        try exec(sql)
    }

    /// Runs a read-only query and returns every row. For plots and diagnostics, where a failed
    /// read is reported through `onError` and gives no rows.
    public func select(_ sql: String, _ values: [Value] = []) -> [[Value]] {
        lock.lock(); defer { lock.unlock() }
        var out: [[Value]] = []
        do { try rows(sql, values, into: &out) } catch { onError?("\(error)"); return [] }
        return out
    }

    private func rows(_ sql: String, _ values: [Value], into out: inout [[Value]]) throws {
        try query(sql, values) { stmt in
            var row: [Value] = []
            for i in 0..<sqlite3_column_count(stmt) {
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: row.append(.int(sqlite3_column_int64(stmt, i)))
                case SQLITE_FLOAT: row.append(.real(sqlite3_column_double(stmt, i)))
                case SQLITE_TEXT: row.append(.text(String(cString: sqlite3_column_text(stmt, i))))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(stmt, i))
                    row.append(.blob(sqlite3_column_blob(stmt, i).map { Data(bytes: $0, count: count) } ?? Data()))
                default: row.append(.null)
                }
            }
            out.append(row)
        }
    }

    // MARK: Expiry

    public static let retention: TimeInterval = 30 * 24 * 3600
    public static let eventCap = 20_000

    /// Removes events and readings older than the retention period, and the oldest events beyond
    /// the row cap. Claims are never pruned. Returns how many rows went.
    @discardableResult
    public func prune(now: Date = Date(), retention: TimeInterval = Journal.retention, eventCap: Int = Journal.eventCap) -> Int {
        lock.lock(); defer { lock.unlock() }
        let cutoff = now.timeIntervalSince1970 - retention
        var removed = 0
        transaction(durable: false) {
            run("DELETE FROM events WHERE ts < ?", [.real(cutoff)], inTransaction: true); removed += Int(sqlite3_changes(db))
            run("DELETE FROM events WHERE id <= (SELECT id FROM events ORDER BY id DESC LIMIT 1 OFFSET ?)",
                [.int(Int64(eventCap))], inTransaction: true); removed += Int(sqlite3_changes(db))
            for table in Self.readingTables.sorted() {
                run("DELETE FROM \(table) WHERE ts < ?", [.real(cutoff)], inTransaction: true); removed += Int(sqlite3_changes(db))
            }
            // Runs that no event or sample refers to.
            run("""
                DELETE FROM runs WHERE id != ? AND started_at < ?
                  AND id NOT IN (SELECT DISTINCT run_id FROM events) AND id NOT IN (SELECT DISTINCT run_id FROM samples)
                """, [.int(runID), .real(cutoff)], inTransaction: true)
            if removed > 0 { insert(Event("journal-prune", detail: "removed \(removed) rows")) }
        }
        return removed
    }

    // MARK: Reading (tests and diagnostics)

    public func count(_ table: String, where clause: String = "1") -> Int {
        lock.lock(); defer { lock.unlock() }
        return Int((try? queryInt("SELECT COUNT(*) FROM \(table) WHERE \(clause)")) ?? 0)
    }

    public func eventKinds() -> [String] {
        lock.lock(); defer { lock.unlock() }
        var out: [String] = []
        try? query("SELECT kind FROM events ORDER BY id") { out.append(String(cString: sqlite3_column_text($0, 0))) }
        return out
    }

    // MARK: Plumbing

    /// Runs `body` in one transaction. A durable transaction is synced to disk on commit.
    @discardableResult
    private func transaction(durable: Bool, _ body: () -> Void) -> Bool {
        guard db != nil else { return false }
        failed = false
        _ = try? exec("PRAGMA synchronous=\(durable ? "FULL" : "NORMAL")")
        guard (try? exec("BEGIN IMMEDIATE")) != nil else { report("BEGIN"); return false }
        body()
        if failed {
            _ = try? exec("ROLLBACK")
            return false
        }
        guard (try? exec("COMMIT")) != nil else { report("COMMIT"); _ = try? exec("ROLLBACK"); return false }
        return true
    }

    private var failed = false

    private func report(_ what: String) {
        let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "closed"
        failed = true
        onError?("\(what): \(msg)")
    }

    private func exec(_ sql: String) throws {
        guard db != nil else { throw Self.closed }
        var err: UnsafeMutablePointer<CChar>?
        let code = sqlite3_exec(db, sql, nil, nil, &err)
        guard code == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw JournalError.exec(code, msg)
        }
    }

    private static let closed = JournalError.exec(SQLITE_MISUSE, "the journal is closed")

    /// The connection's latest error, for a call that returned `code`.
    private func failure(_ code: Int32) -> JournalError {
        .exec(code, db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown")
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func prepare(_ sql: String, _ values: [Value]) throws -> OpaquePointer {
        guard db != nil else { throw Self.closed }
        var prepared: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &prepared, nil)
        guard code == SQLITE_OK, let stmt = prepared else { throw failure(code) }
        for (i, v) in values.enumerated() {
            let n = Int32(i + 1)
            switch v {
            case .int(let x): sqlite3_bind_int64(stmt, n, x)
            case .real(let x): sqlite3_bind_double(stmt, n, x)
            case .text(let x): sqlite3_bind_text(stmt, n, x, -1, Self.transient)
            case .blob(let x): _ = x.withUnsafeBytes { sqlite3_bind_blob(stmt, n, $0.baseAddress, Int32($0.count), Self.transient) }
            case .null: sqlite3_bind_null(stmt, n)
            }
        }
        return stmt
    }

    /// Runs one statement. Outside a transaction it gets its own.
    private func run(_ sql: String, _ values: [Value] = [], durable: Bool = false, inTransaction: Bool = false) {
        guard db != nil else { return }
        if !inTransaction {
            lock.lock(); defer { lock.unlock() }
            transaction(durable: durable) { run(sql, values, inTransaction: true) }
            return
        }
        guard let stmt = try? prepare(sql, values) else { return report("prepare") }
        defer { sqlite3_finalize(stmt) }
        if sqlite3_step(stmt) != SQLITE_DONE { report("step") }
    }

    /// Calls `row` for each row of a query. Throws unless the query ran to its end, so that a
    /// failed read is never taken for an empty result.
    private func query(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) -> Void) throws {
        let stmt = try prepare(sql, values)
        defer { sqlite3_finalize(stmt) }
        var code = sqlite3_step(stmt)
        while code == SQLITE_ROW {
            row(stmt)
            code = sqlite3_step(stmt)
        }
        guard code == SQLITE_DONE else { throw failure(code) }
    }

    private func queryInts(_ sql: String) throws -> [Int64] {
        var out: [Int64] = []
        try query(sql) { out.append(sqlite3_column_int64($0, 0)) }
        return out
    }

    private func queryInt(_ sql: String) throws -> Int64? {
        try queryInts(sql).first
    }
}
