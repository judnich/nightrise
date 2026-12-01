// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Nightrise",
    platforms: [.macOS(.v13)],
    targets: [
        // Everything that touches system power settings and the journal; no UI. Unit tested.
        .target(
            name: "NightriseCore",
            path: "Sources/NightriseCore",
            linkerSettings: [.linkedFramework("IOKit"), .linkedLibrary("sqlite3")]
        ),
        .executableTarget(
            name: "Nightrise",
            dependencies: ["NightriseCore"],
            path: "Sources/Nightrise",
            linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("ServiceManagement")]
        ),
        // Self-checking tests for the core (`swift run NightriseCoreCheck`). A plain executable,
        // because XCTest and Swift Testing aren't available with only the command line tools.
        .executableTarget(
            name: "NightriseCoreCheck",
            dependencies: ["NightriseCore"],
            path: "Sources/NightriseCoreCheck"
        ),
    ]
)
