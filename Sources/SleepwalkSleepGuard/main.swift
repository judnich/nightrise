// Sleepwalk Sleep Guard
//
// A tiny dead-man's switch, run by launchd only while Sleepwalk's marker file exists (at most every
// 10 seconds). If the Sleepwalk process that wrote the marker is gone (crash, `kill -9`, the app was
// deleted), it puts the system settings back with the passwordless `sudo pmset` rule and removes
// the marker. It never prompts and never relaunches anything.
//
// Marker format, one line: "<pid> <sleepDisabled 0|1> <batteryMode 0-2|-> <chargerMode 0-2|->"

import Foundation

let marker = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Sleepwalk/held")

guard let text = try? String(contentsOf: marker, encoding: .utf8) else { exit(0) }
let fields = text.split(whereSeparator: \.isWhitespace).map(String.init)
guard fields.count == 4, let pid = Int32(fields[0]) else {
    try? FileManager.default.removeItem(at: marker)   // unreadable: nothing we can safely act on
    exit(0)
}

/// True if `pid` is a running Sleepwalk process (not a reused pid of some other program).
func isSleepwalk(_ pid: Int32) -> Bool {
    guard kill(pid, 0) == 0 || errno == EPERM else { return false }
    var path = [CChar](repeating: 0, count: 4096)
    guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
    return URL(fileURLWithPath: String(cString: path)).lastPathComponent == "Sleepwalk"
}

if isSleepwalk(pid) { exit(0) }   // still running: it manages its own settings

/// Runs `sudo -n /usr/bin/pmset <args>`; true on success.
func pmset(_ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
    p.arguments = ["-n", "/usr/bin/pmset"] + args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

var ok = true
if fields[1] == "1" { ok = pmset(["-a", "disablesleep", "0"]) && ok }
for (flag, value) in [("-b", fields[2]), ("-c", fields[3])] {
    if let mode = Int(value), (0...2).contains(mode) { ok = pmset([flag, "powermode", String(mode)]) && ok }
}
if ok { try? FileManager.default.removeItem(at: marker) }   // otherwise launchd retries later
exit(0)
