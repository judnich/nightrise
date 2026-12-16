# Nightrise

Nightrise is a minimalist native macOS menu bar app that keeps your Mac awake and plots utilization.

- **Just works.** Pick a duration and go. There's no tutorial or setup wizard required.
- **Simple and clean.** A native menu bar app with Liquid Glass that follows your light/dark mode.
- **Good defaults.** Activating "Stay awake" allows the display to sleep and lock normally by default. Settings let you keep the display awake too, use High Power mode, change the low-battery cutoff, etc.
- **Safe and reliable.** It restores the settings it changes and recovers by itself after a crash or a power loss.
- **System utilization at a glance.** Plots CPU, memory, network, power draw, heat, battery, and lid state over time.

<p>
  <img src="docs/screenshots/off-dark.png" width="300" alt="Nightrise popup with stay awake off, showing system utilization">
  <img src="docs/screenshots/active-dark.png" width="300" alt="Nightrise popup during a timed session">
  <img src="docs/screenshots/approval-dark.png" width="300" alt="Nightrise settings, asking for one-time admin approval">
  <img src="docs/screenshots/settings-dark.png" width="300" alt="Nightrise settings">
</p>

<p>
  <img src="docs/screenshots/utilization-dark.png" width="900" alt="The System Utilization window showing an hour of CPU, memory, network, power, battery and state history">
</p>

## Install

```bash
git clone https://github.com/judnich/nightrise.git && cd nightrise && scripts/install.sh
```

Needs the macOS 27 SDK: the latest Xcode, or just its command line tools. There is no prebuilt
download yet, and the app is signed for the Mac that builds it.

## Features

**Stay Awake**

- Stay awake for a preset time, a custom duration, until a time of day, or indefinitely
- Works with the lid closed, on battery or plugged in
- Optional: keep the display on, use High Power mode (set separately for charger and battery),
  allow sleep on low battery
- Switching it off and on again resumes the same end time
- The menu bar cup steams while a session is running and shows a countdown, which turns yellow,
  orange and red over the last half hour
- With “Show time left” on, unlimited sessions show ∞ beside the cup. On battery, the bright
  part of ∞ shows the remaining charge and turns yellow, orange, then red as the battery drains.
  The low-battery warning still takes priority near the configured cutoff.
- Warns when the battery is projected to run out before the timer does, going by recent power use

**System Utilization**

- Plots CPU per core, memory, network traffic, power draw (colored by heat) and battery level over time
- Shows when the lid was closed, when a session was running, and the power mode
- Opens on the last hour, with pinch to zoom and scroll to go back in time
- Hover to read the values at that time
- Estimates how long until the battery is flat or fully charged
- Click the System Utilization header to hide or show the plot
- Click the plot to open a full window with more detail: user and system CPU time, a heat map of
  every core, memory paging, traffic by interface, power drawn from the adapter and the battery,
  and load
- Recorded whenever Nightrise is running and kept for 7, 30 or 90 days

## Details

### Lid-closed mode

Staying awake with the lid closed needs root, so **Approve** in Settings installs a sudoers rule
at `/etc/sudoers.d/nightrise` that lets your account run these commands without a password:

```
/usr/bin/pmset -a disablesleep 0|1
/usr/bin/pmset -b|-c powermode 0|1|2
```

A Mac that stays awake with the lid closed still produces heat, so don't leave a session running
with the laptop in a bag or sleeve.

### System settings

Lid-closed mode and High Power mode are system settings. For each one:

- When a session starts, Nightrise records the current value and changes it, unless it already
  has the wanted value.
- When the session ends, Nightrise restores the recorded value.
- Nightrise keeps the original power mode through delayed or missing readings, including across
  restarts. If it confirms a different power mode was chosen elsewhere, it leaves that choice alone.
- Once Nightrise attempts to disable sleep, it keeps responsibility for enabling sleep again.
  macOS can briefly report an old value after a change. Even if another app changes the flag
  in the meantime, Nightrise explicitly enables sleep at the end and checks the result.

The main popup shows what macOS reports for lid sleep, charger power mode and battery power
mode, along with who manages each one. An orange menu bar icon flags changes. The popup
stacks a separate warning for each outside change, pre-existing target or unconfirmed setting.
You can dismiss individual notices. Pending restores stay visible until verified.

Each change is written to a journal before it is made, so that after a crash or power loss the
next launch can restore the settings and resume the session.

Nightrise always opens at login so that this recovery can happen. If you turn its login item off
in System Settings, it stops changing system settings and asks you to turn it back on or
uninstall.

### Data

All data is stored locally in `~/Library/Application Support/Nightrise/journal.db` (SQLite).
System Utilization is read every 5 seconds and written once a minute as raw readings (the system's
own counters), which takes about 1 GB for 30 days of history.

## Uninstall

**Remove Nightrise** in Settings quits the app and offers to do more: remove it from your login
items, delete the app (which also removes the sudoers rule), and delete all data (the recorded
history and the settings). Anything you leave unticked stays, so history survives a reinstall
unless you choose to delete it.

If you already deleted the app by hand, run the following. The `rm -rf` line deletes the recorded
history; leave it out to keep it.

```bash
sudo pmset -a disablesleep 0
sudo rm -f /etc/sudoers.d/nightrise
rm -rf "$HOME/Library/Application Support/Nightrise"
defaults delete com.judnich.nightrise
defaults delete com.judnich.nightrise.utilization
```

## License

[MIT](LICENSE). The cup icon is adapted from [Tabler Icons](https://tabler.io/icons) (MIT); see
[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).

Developer notes: [docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).
