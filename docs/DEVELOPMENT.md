# Development

Build with `scripts/build-app.sh`, or build and install with `scripts/install.sh` (see the
README). The project needs only the Xcode command line tools, so SwiftUI's `@State` macro isn't
available; view state lives in `AwakeController` and other observable objects.

Add `--no-keep-display-on` to either script to lock the "Keep display on, no auto-lock" option
off, so the screen always sleeps and locks on its normal schedule.

The scripts build through `scripts/swift-build.sh`, which is `swift build` with one linker warning
left out: with only the command line tools installed, SwiftPM hands the linker two folders for
test libraries that don't exist. A build should print no other warning.

The package has three targets:

- `NightriseCore`: a library with everything that touches system power settings and the journal,
  and no UI. `Journal` is the SQLite database; `ClaimEngine` is the rule for setting and restoring
  each setting; `PrefsWatcher` and `LidWatcher` subscribe to changes; `ActivitySampler` takes the
  activity readings and builds the 5-second rows.
- `Nightrise`: the app. `AwakeController` decides which settings a session wants and hands that to
  the claim engine. `ActivityStore` runs the sampling and keeps the last two hours in memory;
  `PlotModel` and `ActivityPlot` are the popup's plot (drawn with a SwiftUI `Canvas`, so it needs
  no charting framework). The System Utilization window (the "detail window" in the code) runs
  as an app of its own, so that it has a Dock icon and can be quit without quitting Nightrise.
  It is the same program started from a second bundle that `build-app.sh` nests inside
  `Nightrise.app` (`UtilizationApp`, `Resources/Utilization-Info.plist`), and it only reads the
  journal. A bare `swift run` build has no such bundle and opens the window inside Nightrise.
- `NightriseCoreCheck`: self-checking tests for the core.

## Tests

```bash
scripts/check.sh                 # the claim rule, crash points and journal, against a fake
scripts/check.sh --live          # also prints one real activity sample (read-only)
scripts/check.sh --live-claims   # drives the real battery energy mode end to end
```

The plain run never touches system settings. `--live-claims` needs Nightrise's sudoers rule
(approve lid-closed mode in the app once); it changes the battery energy mode several times and
puts it back. The tests are a plain executable because XCTest and Swift Testing aren't available
with only the command line tools.

## The journal

`~/Library/Application Support/Nightrise/journal.db` holds `claims` (what Nightrise holds right
now), `events` (history), `runs` (one row per launch), and the readings, one table per source.

Readings are stored exactly as the system reports them. Cumulative counters stay counters, nothing
is averaged or converted before it is written, and a reading that looks redundant is kept unless it
is bit for bit what another one gives. Everything shown in the app (percentages, rates, bytes) is
worked out when rows are read, in `ActivityHistory` and `DetailHistory`. If a source is too verbose to store raw, read
it less often; don't summarize it.

| Table | One row per | Written | Holds |
|---|---|---|---|
| `samples` | moment | every 5 s | uptime, session id, and copies of event state (power source, lid, power mode, thermal level) |
| `cpu` | moment | every 5 s | `ticks`: a JSON array with `[user, system, idle, nice]` for each core, in the kernel's core order, counted since boot |
| `memory` | moment | every 5 s | every field of `vm_statistics64`, in pages or as cumulative counts (`runs.page_size` gives bytes) |
| `network` | interface | when it changed, plus snapshots once a minute and on removal | the interface's `if_data64` counters and link facts |
| `battery` | reading | once a minute | voltage, current, raw capacities in mAh, cycle count, flags, the displayed percent |
| `power` | reading | once a minute | the power controller's telemetry, including its cumulative counters (units undocumented) |
| `system` | reading | once a minute | swap, load averages, idle time, memory pressure level |

Every row has its own `ts` (Unix seconds) and `boot_id`, so each table reads without a join, and
all the rows written at one moment share the same `ts`. Counters are only compared between rows
with the same boot id. An event's `session_start` and `session_end` are ISO 8601 text with the
local offset. UUIDs (boot and session ids) are 16-byte blobs; read them with `hex()`.

For example, CPU percent between two `cpu` rows is the change in user + system + nice, divided by
the change in all four. An interface with no row at some moment had the same counters as in its
last row.

On macOS 27.3, `NET_RT_IFLIST2` returned byte counts modulo 4 GiB rounded down to
whole KiB on Wi-Fi, even in the 64-bit fields. The sampler uses `IFMIB_IFALLDATA`
with `IFDATA_GENERAL` instead. To compare physical interfaces, run `netstat -ibn -I en1`
before and after `scripts/check.sh --live`, substituting the active interface name.

`network.counter_start` is the first sample time for an uninterrupted series on that
interface. A new sampler, reappearance, type or link-state change, or decrease in either
byte count starts a new series. All chart resolutions compare only matching series on the
same boot. Legacy rows have a NULL start and remain comparable to one another. Missing
high bits and traffic across legacy wraps cannot be reliably reconstructed.

The schema is in `Journal.swift` (`scripts/check.sh --schema` prints it); bump
`Journal.schemaVersion` when it changes. Version 7 adds `counter_start` to version 6 in place.
Read-only access also works before migration. A journal from an earlier version
is moved aside (`journal.old-<time>.db`) and a fresh one started, as is one SQLite finds damaged
(`journal.corrupt-<time>.db`). Any other failure to open it leaves the file where it is. The debug flags below never
open your own journal; the ones that take `--journal` read the copy you give them.

The cup icon (menu bar, popup, app icon) is drawn in code by `CupIcon` from the path data of
Tabler Icons' "coffee" (MIT; see `THIRD-PARTY-NOTICES.md`). The app icon file,
`Resources/AppIcon.icns`, is generated from the same artwork by `scripts/make-icon.sh`.

## Debug flags

These run the built app in a debug mode and never touch your saved session, settings, journal or
system power settings. With no journal, System Utilization shows a made-up hour of activity.

```bash
APP=build/Nightrise.app/Contents/MacOS/Nightrise
$APP --render-previews /tmp/previews        # every panel state, light and dark, offscreen
$APP --snapshot-panel /tmp/panel            # the real panel and menu bar icon, step by step
$APP --snapshot-transition /tmp/transition  # frames right after switching to Settings
$APP --record-settings /tmp/settings.mov    # screen video of clicking into Settings
$APP --screenshots docs/screenshots         # README screenshots (current appearance only)
$APP --render-plot /tmp/plot                # the popup with its plot, offscreen, without taking focus
$APP --render-detail /tmp/detail --journal /tmp/copy.db   # the detail window, offscreen
```

`--render-detail` always reads a copy of a journal (`sqlite3 journal.db ".backup /tmp/copy.db"`),
and takes three more options: `--range 07:30 08:30` renders only that stretch of today, `--light`
renders in light mode, and `--bench` also times a sideways scroll and reports how many plots were
drawn again (it should be none). `--render-plot` takes `--journal` too.
`--screenshots` takes `--journal /tmp/copy.db --until 08:30` to plot a journal's real hour up to
that time today in place of the made-up one, which is how the README screenshots were taken.

`--record-settings` and `--screenshots` need Screen Recording permission for the app you run them
from. `--screenshots` opens the panel with a real click so the menu bar icon shows as selected: it
clicks for you if that app also has Accessibility permission, and otherwise waits a minute for you
to click the icon. Quit any running copy of Nightrise first, since only one copy runs at a time.
