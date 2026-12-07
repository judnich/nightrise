#!/usr/bin/env bash
# Builds Nightrise with SwiftPM and wraps it in an ad-hoc signed Nightrise.app.
#
#   scripts/build-app.sh                      # -> build/Nightrise.app
#   scripts/build-app.sh --install            # also installs to /Applications and opens it
#                                             # (scripts/install.sh is a shortcut for this)
#   scripts/build-app.sh --no-keep-display-on # lock "Keep display on, no auto-lock" off
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
source "$ROOT/scripts/toolchain.sh"

INSTALL=0
SWIFT_FLAGS=()
for arg in "$@"; do
    case "$arg" in
        --install) INSTALL=1 ;;
        --no-keep-display-on) SWIFT_FLAGS+=(-Xswiftc -DNO_KEEP_DISPLAY_ON) ;;
        *) echo "Unknown option: $arg" >&2; exit 1 ;;
    esac
done

"$ROOT/scripts/swift-build.sh" -c release --product Nightrise ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"}
BIN="$(swift build -c release ${SWIFT_FLAGS[@]+"${SWIFT_FLAGS[@]}"} --show-bin-path)/Nightrise"

# Ad-hoc signs a bundle. codesign reports on success too (it replaces the signature the linker
# made), so its output is only shown when it fails.
sign() {
    local log
    if ! log="$(codesign --force --sign - "$1" 2>&1)"; then
        echo "$log" >&2
        exit 1
    fi
}

APP="$ROOT/build/Nightrise.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Nightrise"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/THIRD-PARTY-NOTICES.md" "$APP/Contents/Resources/THIRD-PARTY-NOTICES.md"

# The System Utilization window is the same program in a second, nested bundle, so that it runs
# as its own app: in the Dock and the app switcher, and quit on its own.
HELPER="$APP/Contents/Helpers/Nightrise · System Utilization.app"
mkdir -p "$HELPER/Contents/MacOS" "$HELPER/Contents/Resources"
cp "$BIN" "$HELPER/Contents/MacOS/NightriseUtilization"
cp "$ROOT/Resources/Utilization-Info.plist" "$HELPER/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$HELPER/Contents/Resources/AppIcon.icns"
sign "$HELPER"
sign "$APP"

echo "Built $APP"

if [[ $INSTALL == 1 ]]; then
    DEST=/Applications/Nightrise.app
    STAGED=/Applications/.Nightrise.app.installing
    VERB=Installed
    [[ -d "$DEST" ]] && VERB=Upgraded

    # Put the new copy next to the old one first, so that a failure here (no permission, a full
    # disk) leaves the installed app untouched and still running.
    rm -rf "$STAGED"
    if ! cp -R "$APP" "$STAGED"; then
        rm -rf "$STAGED"
        echo "Couldn't write to /Applications. Nothing was changed; the build is at $APP." >&2
        exit 1
    fi

    # A normal quit (SIGTERM) lets a running copy restore sleep settings before it's replaced;
    # wait (up to 30 s) for it to finish, in case it asks for a password on the way out. A
    # session that was running resumes by itself when the new copy opens.
    if pkill -x Nightrise 2>/dev/null; then
        for _ in $(seq 60); do pgrep -x Nightrise >/dev/null || break; sleep 0.5; done
        if pgrep -x Nightrise >/dev/null; then
            rm -rf "$STAGED"
            echo "Nightrise is still running and didn't quit. Quit it, then run this again." >&2
            echo "Nothing was changed; the build is at $APP." >&2
            exit 1
        fi
    fi

    pkill -x NightriseUtilization 2>/dev/null || true
    rm -rf "$DEST"
    mv "$STAGED" "$DEST"
    echo "$VERB $DEST"
    open "$DEST"
fi
