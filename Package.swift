// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Sleepwalk",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "Sleepwalk",
            path: "Sources/Sleepwalk",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("ServiceManagement")]
        ),
        // Restores sleep settings if Sleepwalk disappears; see Sources/SleepwalkSleepGuard.
        .executableTarget(
            name: "SleepwalkSleepGuard",
            path: "Sources/SleepwalkSleepGuard"
        ),
    ]
)
