import Foundation
import IOKit

/// Facts about this Mac and this process: what the journal records with each launch, and what
/// the readings are interpreted with (the page size, the kinds of core, the uptime clock).
public enum SystemInfo {
    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    static func sysctlInt(_ name: String) -> Int? {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return size == 4 ? Int(Int32(truncatingIfNeeded: value)) : Int(value)
    }

    /// Changes on every boot, unlike the boot time (which moves when the clock is adjusted).
    public static var bootSessionID: String? { sysctlString("kern.bootsessionuuid") }

    /// The boot session id as its 16 raw bytes, which is how the journal stores UUIDs.
    public static var bootSessionUUID: Data? {
        guard let text = bootSessionID, let uuid = UUID(uuidString: text) else { return nil }
        return withUnsafeBytes(of: uuid.uuid) { Data($0) }
    }

    public static var hardwareModel: String? { sysctlString("hw.model") }

    public static var osVersion: String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }

    /// The kinds of CPU core and how many of each, e.g. "Performance:8,Efficiency:4".
    public static var cpuLayout: String? {
        guard let levels = sysctlInt("hw.nperflevels"), levels > 0 else {
            return sysctlInt("hw.logicalcpu").map { "cpu:\($0)" }
        }
        return (0..<levels).map { i in
            "\(sysctlString("hw.perflevel\(i).name") ?? "level\(i)"):\(sysctlInt("hw.perflevel\(i).logicalcpu") ?? 0)"
        }.joined(separator: ",")
    }

    /// Bytes per page of memory; memory readings are stored in pages.
    public static let pageSize: Int = {
        var size: vm_size_t = 0
        host_page_size(hostPort, &size)
        return Int(size)
    }()

    /// The port for asking the kernel about this Mac. Each `mach_host_self()` call hands out a
    /// reference the caller owns, so one is taken and kept for the life of the process.
    static let hostPort = mach_host_self()

    /// The kinds of core this Mac has, fastest first, each with the core numbers of that kind
    /// (the order the kernel reports per-core CPU time in). One group named "CPU" when the
    /// kinds can't be told apart.
    public static let coreGroups: [(name: String, cores: [Int])] = {
        let count = sysctlInt("hw.logicalcpu") ?? ProcessInfo.processInfo.processorCount
        var byType: [String: [Int]] = [:]
        for cpu in 0..<count {
            let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/cpus/cpu\(cpu)")
            guard entry != 0 else { continue }
            defer { IOObjectRelease(entry) }
            guard let data = IORegistryEntryCreateCFProperty(entry, "cluster-type" as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? Data else { continue }
            let type = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
            byType[type, default: []].append(cpu)
        }
        guard byType.values.reduce(0, { $0 + $1.count }) == count else { return [("CPU", Array(0..<count))] }
        let levels = (0..<(sysctlInt("hw.nperflevels") ?? 0)).map {
            (name: sysctlString("hw.perflevel\($0).name"), cores: sysctlInt("hw.perflevel\($0).logicalcpu"))
        }
        return coreGroups(clusters: byType, levels: levels)
    }()

    /// Names each cluster of cores after one of the kernel's performance levels and orders them
    /// fastest first. `clusters` maps a cluster type from the device tree to its core numbers;
    /// `levels` are the performance levels in the kernel's order, where level 0 is the fastest.
    ///
    /// The kernel doesn't say which cluster type a level describes. "P" is the fastest type on
    /// every chip and "E" the slowest, so those take the first and the last level. Any other
    /// type takes the remaining level with the same number of cores.
    public static func coreGroups(clusters: [String: [Int]], levels: [(name: String?, cores: Int?)]) -> [(name: String, cores: [Int])] {
        guard clusters.count > 1 else { return [("CPU", clusters.values.flatMap { $0 }.sorted())] }
        let places = max(levels.count, clusters.count)
        // Each type's place in the order, which is also the index of its performance level.
        var place: [String: Int] = [:]
        if clusters["P"] != nil { place["P"] = 0 }
        if clusters["E"] != nil { place["E"] = places - 1 }
        for (type, cores) in clusters.sorted(by: { $0.key < $1.key }) where place[type] == nil {
            let taken = Set(place.values)
            place[type] = levels.indices.first { !taken.contains($0) && levels[$0].cores == cores.count }
        }
        return clusters.sorted { (place[$0.key] ?? places, $0.key) < (place[$1.key] ?? places, $1.key) }.map { type, cores in
            let fallback = type == "P" ? "Performance" : type == "E" ? "Efficiency" : type
            let name = place[type].flatMap { levels.indices.contains($0) ? levels[$0].name : nil }
            return (name ?? fallback, cores)
        }
    }

    /// When this process started (seconds since 1970); with the pid, identifies it uniquely.
    public static var processStartTime: Double? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
        let tv = info.kp_proc.p_starttime
        return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
    }

    /// Seconds since boot that keep counting while the Mac sleeps. Orders events reliably even
    /// when the wall clock jumps.
    public static var continuousUptime: Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000
    }
}
