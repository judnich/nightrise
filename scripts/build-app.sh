#!/usr/bin/env bash
# Builds Sleepwalk with SwiftPM and wraps it in an ad-hoc signed Sleepwalk.app.
#
#   scripts/build-app.sh                      # -> build/Sleepwalk.app
#   scripts/build-app.sh --install            # also installs to /Applications and opens it
#   scripts/build-app.sh --no-keep-display-on # lock "Keep display on, no auto-lock" off
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

INSTALL=0
SWIFT_FLAGS=()
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --no-keep-display-on) SWIFT_FLAGS+=(-Xswiftc -DNO_KEEP_DISPLAY_ON) ;;
        *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
done

swift build -c release ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}   # builds the app and the sleep guard
BIN="$(swift build -c release ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)/Sleepwalk"

APP="$ROOT/build/Sleepwalk.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Sleepwalk"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
# The sleep guard helper; the app copies it out of the bundle when it installs the agent.
mkdir -p "$APP/Contents/Helpers"
cp "$(dirname "$BIN")/SleepwalkSleepGuard" "$APP/Contents/Helpers/Sleepwalk Sleep Guard"
codesign --force --sign - --identifier com.judnich.sleepwalk.sleepguard "$APP/Contents/Helpers/Sleepwalk Sleep Guard" >/dev/null
codesign --force --sign - "$APP" >/dev/null

echo "Built $APP"

if [[ $INSTALL == 1 ]]; then
    # A normal quit (SIGTERM) lets a running copy restore sleep settings before it's replaced;
    # wait (up to 30 s) for it to finish, in case it asks for a password on the way out.
    if pkill -x Sleepwalk 2>/dev/null; then
        for _ in $(seq 60); do pgrep -x Sleepwalk >/dev/null || break; sleep 0.5; done
    fi
    rm -rf /Applications/Sleepwalk.app
    cp -R "$APP" /Applications/
    echo "Installed /Applications/Sleepwalk.app"
    open /Applications/Sleepwalk.app
fi
