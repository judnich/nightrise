/// Compile-time options, set by `scripts/build-app.sh` flags.
enum BuildOptions {
    /// "Keep display on, no auto-lock" is available. Building with `--no-keep-display-on`
    /// (`-DNO_KEEP_DISPLAY_ON`) locks it: the Settings toggle is grayed out and stuck off (clicking
    /// explains why), so the screen always sleeps and locks on the user's normal schedule.
    #if NO_KEEP_DISPLAY_ON
    static let keepDisplayOnAvailable = false
    #else
    static let keepDisplayOnAvailable = true
    #endif
}
