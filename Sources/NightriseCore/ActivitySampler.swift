import Foundation
import IOKit
import IOKit.pwr_mgt
import CoreGraphics

/// What the Mac was doing over one interval, worked out from the raw readings for the plot. It
/// is never stored: the journal holds the readings themselves, and rows like this are derived
/// from them, either as they are taken or when history is read back (`ActivityHistory`).
public struct ActivityRow {
    public var ts: Double                 // seconds since 1970: the end of the row's interval, or the middle of a bucket
    /// CPU time over the interval, per core in the kernel's core order: ticks spent busy, and
    /// all ticks. Kept as tick counts so that rows can be added together exactly.
    public var coreBusy: [UInt32]?, coreTotal: [UInt32]?
    // Memory, in bytes.
    public var memWired: Double?, memActive: Double?, memCompressed: Double?, memInactive: Double?, memFree: Double?
    public var swapUsed: Double?          // once a minute
    public var memPressure: Int?          // once a minute: 1 normal, 2 warning, 4 critical
    public var thermal: Int               // ProcessInfo.ThermalState raw value: 0 nominal ... 3 critical
    public var onAC: Bool?
    public var lidClosed: Bool?
    public var session: Bool
    public var systemMilliwatts: Double?
    public var battery: Double?
    public var powerMode: Int?            // 0 automatic, 1 low power, 2 high power; nil if unknown
    /// Bytes received and sent on the physical network interfaces over `netSeconds`.
    public var netIn: Double?, netOut: Double?, netSeconds: Double?

    public init(ts: Double, coreBusy: [UInt32]? = nil, coreTotal: [UInt32]? = nil,
                memWired: Double? = nil, memActive: Double? = nil, memCompressed: Double? = nil,
                memInactive: Double? = nil, memFree: Double? = nil, swapUsed: Double? = nil, memPressure: Int? = nil,
                thermal: Int = 0, onAC: Bool? = nil, lidClosed: Bool? = nil, session: Bool = false,
                systemMilliwatts: Double? = nil, battery: Double? = nil, powerMode: Int? = nil,
                netIn: Double? = nil, netOut: Double? = nil, netSeconds: Double? = nil) {
        self.ts = ts; self.coreBusy = coreBusy; self.coreTotal = coreTotal
        self.memWired = memWired; self.memActive = memActive; self.memCompressed = memCompressed
        self.memInactive = memInactive; self.memFree = memFree; self.swapUsed = swapUsed; self.memPressure = memPressure
        self.thermal = thermal; self.onAC = onAC; self.lidClosed = lidClosed
        self.session = session; self.systemMilliwatts = systemMilliwatts; self.battery = battery
        self.powerMode = powerMode
        self.netIn = netIn; self.netOut = netOut; self.netSeconds = netSeconds
    }

    /// Percent of all cores' time spent busy over the interval.
    public var cpu: Double? {
        guard let coreBusy, let coreTotal else { return nil }
        let total = coreTotal.reduce(UInt64(0)) { $0 + UInt64($1) }
        guard total > 0 else { return nil }
        return Double(coreBusy.reduce(UInt64(0)) { $0 + UInt64($1) }) / Double(total) * 100
    }
}

/// The kernel's per-core CPU time counters: for each core, ticks spent in user, system, idle and
/// nice, counted since boot. Every tick goes to exactly one of the four, so the four differences
/// between two readings add up to all the time that passed on that core.
public enum CPUTicks {
    /// As stored in the journal: a JSON array with `[user, system, idle, nice]` for each core.
    public static func json(_ ticks: [[UInt32]]) -> String {
        "[" + ticks.map { "[" + $0.map(String.init).joined(separator: ",") + "]" }.joined(separator: ",") + "]"
    }

    public static func parse(_ json: String) -> [[UInt32]]? {
        guard let any = try? JSONSerialization.jsonObject(with: Data(json.utf8)), let cores = any as? [[NSNumber]],
              !cores.isEmpty, cores.allSatisfy({ $0.count == 4 }) else { return nil }
        return cores.map { $0.map(\.uint32Value) }
    }

    /// Ticks spent busy (user, system and nice) and all ticks, per core, between two readings.
    /// Nil when the two don't describe the same set of cores. The counters are 32 bits wide and
    /// wrap; the subtraction wraps with them.
    public static func delta(from before: [[UInt32]], to after: [[UInt32]]) -> (busy: [UInt32], total: [UInt32])? {
        guard before.count == after.count, !after.isEmpty else { return nil }
        var busy: [UInt32] = [], total: [UInt32] = []
        for (b, a) in zip(before, after) {
            guard b.count == 4, a.count == 4 else { return nil }
            let d = zip(a, b).map { $0 &- $1 }
            let all = d.reduce(UInt32(0), &+)
            total.append(all)
            busy.append(all &- d[2])
        }
        return (busy, total)
    }
}

/// One network interface as the kernel reports it: its counters since boot and link facts.
public struct NetworkInterface: Equatable {
    public var name: String
    /// The interface type (`IFT_*`): 6 is Ethernet, which Wi-Fi also reports.
    public var type: Int
    /// In the order of `Journal.networkColumns`.
    public var values: [UInt64]

    public init(name: String, type: Int, values: [UInt64]) { self.name = name; self.type = type; self.values = values }

    // The kernel's last interface state change, in microseconds.
    package var lastChange: Int64 = 0

    public var bytesIn: UInt64 { values[0] }
    public var bytesOut: UInt64 { values[1] }

    /// Wi-Fi, Ethernet and cellular: the interfaces traffic actually leaves the Mac on. A VPN
    /// tunnel's traffic also crosses one of these, so counting only these counts it once.
    public static func isPhysical(type: Int) -> Bool { physicalTypes.contains(type) }
    public var isPhysical: Bool { Self.isPhysical(type: type) }

    /// The types that count as physical: 6 is Ethernet and Wi-Fi, 255 is cellular.
    static let physicalTypes: Set<Int> = [6, 255]
    /// The same types as an SQL list, for `type IN (...)`.
    static let physicalTypesSQL = "(" + physicalTypes.sorted().map(String.init).joined(separator: ", ") + ")"
}

/// Takes readings of what the Mac is doing and queues them, unprocessed, for the journal's
/// readings tables. Alongside, it works out an `ActivityRow` for the plot.
///
/// `tick` is called every few seconds (every second while the popup is open). Every
/// `rowInterval` seconds it reads CPU time, memory and the network interfaces; about once a
/// minute it also reads the battery, power telemetry and a few system figures, and writes every
/// interface as a snapshot. Rows wait in memory until `takePending`, which keeps disk writes to
/// one a minute.
///
/// Every reading is an in-process call: nothing is spawned. Some values come from sources Apple
/// doesn't document (power telemetry); any reading that isn't available is simply left out.
public final class ActivitySampler {
    /// How long one row covers. 5 seconds normally; a minute in Low Power Mode.
    public var rowInterval: TimeInterval = 5

    private var liveTicks: [[UInt32]]?       // at the previous tick, for the live readout
    private var rowTicks: [[UInt32]]?        // at the previous row
    private var rowStart: Double?
    private var lastRowTime: Double?
    private var lastMinute: Double = 0
    private var lastInterfaces: [String: (reading: NetworkInterface, start: Double)] = [:]
    package var readInterfaces = ActivitySampler.networkInterfaces
    private var pending: [Journal.Row] = []

    /// The once-a-minute readings are due this long after the last ones.
    static let minuteInterval: TimeInterval = 60
    /// A tick that lands a little early still counts as on time, because timers have leeway: a
    /// row closes, and the minute's readings are taken, once this share of the interval has
    /// passed. Both use the same share, so a row a minute long always takes the minute's readings.
    static let earlyShare = 0.9

    /// When the row being measured is due to close.
    public var nextRowDue: Double? { rowStart.map { $0 + rowInterval } }

    public init() { liveTicks = Self.cpuTicks() }   // so the first live reading has something to compare with

    /// The latest instantaneous readings, for a live readout.
    public struct Reading {
        public var cpu: Double?
        public init(cpu: Double? = nil) { self.cpu = cpu }
    }

    /// Takes the fast readings. Returns the live readout, plus a row when one has just
    /// completed; `minute` is true when that row also took the once-a-minute readings, which is
    /// the moment to write what is pending.
    public func tick(now: Date = Date(), context: Journal.Context) -> (reading: Reading, row: ActivityRow?, minute: Bool) {
        let t = now.timeIntervalSince1970
        if rowStart == nil { rowStart = t }
        let ticks = Self.cpuTicks()
        var reading = Reading()
        if let ticks, let before = liveTicks, let d = CPUTicks.delta(from: before, to: ticks) {
            reading.cpu = ActivityRow(ts: t, coreBusy: d.busy, coreTotal: d.total).cpu
        }
        liveTicks = ticks
        guard let start = rowStart, t - start >= rowInterval * Self.earlyShare else { return (reading, nil, false) }
        let minute = t - lastMinute >= Self.minuteInterval * Self.earlyShare

        var row = ActivityRow(ts: t, thermal: ProcessInfo.processInfo.thermalState.rawValue,
                              onAC: context.onAC, lidClosed: context.lidClosed, session: context.session != nil,
                              powerMode: context.powerMode)
        pending.append(.init("samples", [
            "ts": .real(t), "uptime": .real(SystemInfo.continuousUptime), "session": .opt(context.session),
            "on_ac": .opt(context.onAC), "lid_closed": .opt(context.lidClosed), "power_mode": .opt(context.powerMode),
            "thermal": .int(Int64(row.thermal)),
        ]))

        if let ticks {
            pending.append(.init("cpu", ["ts": .real(t), "ticks": .text(CPUTicks.json(ticks))]))
            if let before = rowTicks, let d = CPUTicks.delta(from: before, to: ticks) {
                row.coreBusy = d.busy; row.coreTotal = d.total
            }
        }
        rowTicks = ticks

        if let memory = Self.memoryStatistics() {
            var cols: [String: Journal.Value] = ["ts": .real(t)]
            for (name, value) in zip(Journal.memoryColumns, memory) { cols[name] = .int(Int64(clamping: value)) }
            pending.append(.init("memory", cols))
            let page = Double(SystemInfo.pageSize)
            func bytes(_ column: String) -> Double { Double(memory[Journal.memoryColumns.firstIndex(of: column)!]) * page }
            row.memWired = bytes("wire_count"); row.memActive = bytes("active_count")
            row.memCompressed = bytes("compressor_page_count"); row.memInactive = bytes("inactive_count")
            row.memFree = bytes("free_count")
        }

        // Network: an interface is written when anything about it changed since the last look,
        // and every interface is written on the minute, marked as a snapshot.
        let interfaces = readInterfaces()
        var current: [String: (reading: NetworkInterface, start: Double)] = [:]
        // A snapshot also tells history when an interface disappears.
        let snapshot = minute || lastInterfaces.isEmpty || !Set(lastInterfaces.keys).isSubset(of: interfaces.map(\.name))
        var received: UInt64 = 0, sent: UInt64 = 0, comparable = false
        for interface in interfaces {
            let previous = lastInterfaces[interface.name]
            let start: Double
            if let (before, since) = previous, before.type == interface.type, before.lastChange == interface.lastChange,
               interface.bytesIn >= before.bytesIn, interface.bytesOut >= before.bytesOut {
                start = since
                if interface.isPhysical {
                    received += interface.bytesIn - before.bytesIn
                    sent += interface.bytesOut - before.bytesOut
                    comparable = true
                }
            } else {
                // Never infer a wrap from a decrease. Keep the boundary even in minute snapshots.
                start = t
            }
            current[interface.name] = (interface, start)
            if snapshot || previous?.reading != interface {
                var cols: [String: Journal.Value] = ["ts": .real(t), "name": .text(interface.name),
                                                     "type": .int(Int64(interface.type)), "snapshot": .int(snapshot ? 1 : 0),
                                                     "counter_start": .real(start)]
                for (name, value) in zip(Journal.networkColumns, interface.values) { cols[name] = .int(Int64(clamping: value)) }
                pending.append(.init("network", cols))
            }
        }
        if comparable, let last = lastRowTime, t > last {
            row.netIn = Double(received); row.netOut = Double(sent); row.netSeconds = t - last
        }
        lastInterfaces = current

        if minute {
            lastMinute = t
            if let properties = Self.batteryProperties() {
                let battery = Self.batteryColumns(properties)
                var cols = battery
                cols["ts"] = .real(t)
                pending.append(.init("battery", cols))
                row.battery = battery["percent"]?.double
                var power = Self.powerColumns(properties)
                if !power.isEmpty {
                    row.systemMilliwatts = power["system_load"]?.double
                    power["ts"] = .real(t)
                    pending.append(.init("power", power))
                }
            }
            if row.battery == nil { row.battery = context.battery.map(Double.init) }
            var system: [String: Journal.Value] = ["ts": .real(t), "idle_s": .opt(Self.idleSeconds())]
            if let swap = Self.swapUsage() {
                system["swap_total"] = .int(swap.total); system["swap_used"] = .int(swap.used); system["swap_avail"] = .int(swap.available)
                row.swapUsed = Double(swap.used)
            }
            var load = [Double](repeating: 0, count: 3)
            if getloadavg(&load, 3) == 3 {
                system["load1"] = .real(load[0]); system["load5"] = .real(load[1]); system["load15"] = .real(load[2])
            }
            let pressure = SystemInfo.sysctlInt("kern.memorystatus_vm_pressure_level")
            system["mem_pressure"] = .opt(pressure)
            row.memPressure = pressure
            pending.append(.init("system", system))
        }

        rowStart = t
        lastRowTime = t
        return (reading, row, minute)
    }

    /// The rows queued since the last call, ready for `Journal.addRows`.
    public func takePending() -> [Journal.Row] {
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    // MARK: CPU

    /// The kernel's tick counters for each core: `[user, system, idle, nice]`.
    static func cpuTicks() -> [[UInt32]]? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(SystemInfo.hostPort, PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return nil }
        defer { vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(infoCount) * vm_size_t(MemoryLayout<integer_t>.size)) }
        let states = Int(CPU_STATE_MAX)
        let order = [Int(CPU_STATE_USER), Int(CPU_STATE_SYSTEM), Int(CPU_STATE_IDLE), Int(CPU_STATE_NICE)]
        return (0..<Int(count)).map { cpu in order.map { UInt32(bitPattern: info[cpu * states + $0]) } }
    }

    // MARK: Memory

    /// The kernel's memory statistics, in the order of `Journal.memoryColumns`.
    static func memoryStatistics() -> [UInt64]? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(SystemInfo.hostPort, HOST_VM_INFO64, $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return [UInt64(stats.free_count), UInt64(stats.active_count), UInt64(stats.inactive_count), UInt64(stats.wire_count),
                stats.zero_fill_count, stats.reactivations, stats.pageins, stats.pageouts, stats.faults, stats.cow_faults,
                stats.lookups, stats.hits, stats.purges, UInt64(stats.purgeable_count), UInt64(stats.speculative_count),
                stats.decompressions, stats.compressions, stats.swapins, stats.swapouts, UInt64(stats.compressor_page_count),
                UInt64(stats.throttled_count), UInt64(stats.external_page_count), UInt64(stats.internal_page_count),
                stats.total_uncompressed_pages_in_compressor]
    }

    static func swapUsage() -> (total: Int64, used: Int64, available: Int64)? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return (Int64(clamping: usage.xsu_total), Int64(clamping: usage.xsu_used), Int64(clamping: usage.xsu_avail))
    }

    // MARK: Battery and power (IO registry; the telemetry is undocumented and optional)

    /// Everything the battery service reports. Nil on a Mac with no battery.
    static func batteryProperties() -> [String: Any]? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
        return props?.takeRetainedValue() as? [String: Any]
    }

    /// A number or a boolean (which reads as 1 or 0) from the registry.
    private static func integer(_ any: Any?) -> Journal.Value {
        (any as? NSNumber).map { .int($0.int64Value) } ?? .null
    }

    /// The battery's own readings, as columns of the `battery` table.
    static func batteryColumns(_ p: [String: Any]) -> [String: Journal.Value] {
        let data = p["BatteryData"] as? [String: Any]
        return [
            "update_time": integer(p["UpdateTime"]), "voltage": integer(p["Voltage"]),
            "amperage": integer(p["Amperage"]), "instant_amperage": integer(p["InstantAmperage"]),
            "raw_current_capacity": integer(p["AppleRawCurrentCapacity"] ?? data?["AppleRawCurrentCapacity"]),
            "raw_max_capacity": integer(p["AppleRawMaxCapacity"] ?? data?["AppleRawMaxCapacity"]),
            "design_capacity": integer(p["DesignCapacity"] ?? data?["DesignCapacity"]),
            "nominal_charge_capacity": integer(p["NominalChargeCapacity"] ?? data?["NominalChargeCapacity"]),
            "cycle_count": integer(p["CycleCount"]), "is_charging": integer(p["IsCharging"]),
            "external_connected": integer(p["ExternalConnected"]), "fully_charged": integer(p["FullyCharged"]),
            "percent": integer(p["CurrentCapacity"]), "time_remaining": integer(p["TimeRemaining"]),
        ]
    }

    /// The power controller's telemetry, as columns of the `power` table. Empty if there is none.
    static func powerColumns(_ p: [String: Any]) -> [String: Journal.Value] {
        guard let telemetry = p["PowerTelemetryData"] as? [String: Any] else { return [:] }
        var cols: [String: Journal.Value] = [:]
        for (key, column) in Journal.powerColumns { cols[column] = integer(telemetry[key]) }
        return cols
    }

    /// The connected power adapter as JSON (name, rated watts, negotiated voltage and current),
    /// for the event logged when one is plugged in. Nil when none is connected.
    public static func adapterDetails() -> String? {
        guard let details = batteryProperties()?["AdapterDetails"] as? [String: Any], !details.isEmpty else { return nil }
        var out: [String: Any] = [:]
        for key in ["Name", "Description", "Manufacturer", "Model", "Watts", "AdapterVoltage", "Current", "IsWireless"] {
            if let value = details[key], value is NSNumber || value is String { out[key] = value }
        }
        guard !out.isEmpty, let data = try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Input and network

    /// Seconds since the last keyboard or mouse input.
    static func idleSeconds() -> Double? {
        guard let any = CGEventType(rawValue: ~0) else { return nil }
        let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any)
        return s.isFinite && s >= 0 ? s : nil
    }

    /// Every network interface except loopback, with its counters since boot.
    static func networkInterfaces() -> [NetworkInterface] {
        // NET_RT_IFLIST2 can return only the low 32 bits rounded down to KiB,
        // even though its if_data64 fields are eight bytes wide (macOS 27.3).
        var mib: [Int32] = [CTL_NET, PF_LINK, NETLINK_GENERIC, IFMIB_IFALLDATA, 0, IFDATA_GENERAL]
        let stride = MemoryLayout<ifmibdata>.stride
        var size = 0
        guard sysctl(&mib, 6, nil, &size, nil, 0) == 0, size > 0, size % stride == 0 else { return [] }
        var records = Array(repeating: ifmibdata(), count: size / stride)
        guard sysctl(&mib, 6, &records, &size, nil, 0) == 0, size % stride == 0 else { return [] }
        return records.prefix(size / stride).compactMap { record in
            let d = record.ifmd_data
            let name = withUnsafeBytes(of: record.ifmd_name) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard !name.isEmpty, d.ifi_type != UInt8(IFT_LOOP) else { return nil }
            var interface = NetworkInterface(name: name, type: Int(d.ifi_type), values: [
                d.ifi_ibytes, d.ifi_obytes, d.ifi_ipackets, d.ifi_opackets, d.ifi_ierrors, d.ifi_oerrors,
                d.ifi_iqdrops, d.ifi_imcasts, d.ifi_omcasts, d.ifi_collisions, d.ifi_noproto,
                d.ifi_baudrate, UInt64(d.ifi_mtu), UInt64(record.ifmd_flags),
            ])
            interface.lastChange = Int64(d.ifi_lastchange.tv_sec) * 1_000_000 + Int64(d.ifi_lastchange.tv_usec)
            return interface
        }
    }
}
