# Sleepwalk

## Why Sleepwalk?

Sleepwalk is a minimalist, modern, native macOS menu bar app that keeps your Mac awake.

- **Just works.** Pick a duration and go. There's no tutorial or setup wizard required.
- **Simple and clean.** A native menu bar app with Liquid Glass that follows your light/dark mode and accent color.
- **Good defaults, more when you want it.** Out of the box your work keeps running while the display sleeps and locks as usual. Settings let you keep the display awake too, use High Power mode, change the low-battery cutoff, etc.

<p>
  <img src="docs/screenshots/off-dark.png" width="300" alt="Sleepwalk panel, off">
  <img src="docs/screenshots/active-dark.png" width="300" alt="Sleepwalk panel during a timed session">
  <img src="docs/screenshots/approval-dark.png" width="300" alt="Sleepwalk settings, asking for one-time admin approval">
  <img src="docs/screenshots/settings-dark.png" width="300" alt="Sleepwalk settings">
</p>

## Install

```bash
git clone https://github.com/judnich/sleepwalk.git && cd sleepwalk && scripts/build-app.sh --install
```

Needs the latest Xcode or its command line tools (macOS 27 SDK). More in [Build](#build).

## Features

- Keep awake for a preset time, a custom duration, until a time of day, or indefinitely
- Stay awake with the lid closed, on battery or plugged in, while the screen turns off
- Optionally keep the display on, switch to High Power mode, or allow sleep on low battery
- Countdown in the menu bar that turns yellow, orange and red near the end

## Details

### Build

```bash
scripts/build-app.sh             # builds build/Sleepwalk.app
scripts/build-app.sh --install   # also installs it to /Applications and opens it
```

There is no prebuilt download yet, so for now Sleepwalk is aimed at developers.

- The build needs the macOS 27 SDK: the latest Xcode, or just its command line tools
  (`xcode-select --install`). Update with Software Update if the build fails on an older one.
- macOS 27 is recommended: it's where Sleepwalk is developed and tested. The code has fallbacks
  back to macOS 13, but they're untested.
- The app is signed ad hoc for the Mac that builds it, so build it on each Mac you want to run it
  on rather than copying the built app between Macs.

Add `--no-keep-display-on` to lock the "Keep display on, no auto-lock" option off, so the screen
always sleeps and locks on its normal schedule. Developer tools are described in
[docs/DEVELOPMENT.md](docs/DEVELOPMENT.md).

### Lid-closed mode

Staying awake with the lid closed needs root, so **Approve** in Settings installs a sudoers rule
at `/etc/sudoers.d/sleepwalk` after an admin prompt. The rule allows only these commands:

```
/usr/bin/pmset -a disablesleep 0|1
/usr/bin/pmset -b|-c powermode 0|1|2
```

The rule lets your user account run those commands without a password, and it stays in place
until you [uninstall](#uninstall).

A Mac that stays awake with the lid closed keeps producing heat, so don't leave a session running
with the laptop in a bag or sleeve.

### Sleep Guard

Lid-closed mode and High Power mode are system settings that stay on even if Sleepwalk stops
running. **Sleepwalk Sleep Guard** is a tiny background helper that macOS runs only while Sleepwalk
has one of them on. If Sleepwalk quits unexpectedly (a crash, a force quit, or the app being
deleted), the Sleep Guard turns normal sleep and your previous power mode back on within about 10
seconds. It never relaunches Sleepwalk or asks for anything.

Sleepwalk installs the Sleep Guard the first time it runs, so macOS shows its usual "background
item added" notice then, and it appears by name in System Settings › General › Login Items.

### Uninstall

**Uninstall Sleepwalk** in Settings asks whether to just close the app or uninstall it. Uninstall
removes everything Sleepwalk installed: the sudoers rule, the Sleep Guard, the "Open at login" item
and its settings. Then delete `/Applications/Sleepwalk.app`.

If you've already deleted the app, remove what's left with:

```bash
sudo rm -f /etc/sudoers.d/sleepwalk; launchctl bootout gui/$(id -u)/com.judnich.sleepwalk.sleepguard; rm -rf ~/Library/LaunchAgents/com.judnich.sleepwalk.sleepguard.plist "$HOME/Library/Application Support/Sleepwalk"; defaults delete com.judnich.sleepwalk
```

## License

[MIT](LICENSE)
