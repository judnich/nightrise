#!/usr/bin/env bash
# Regenerates Resources/AppIcon.icns: the steaming cup in warm cream on a muted dusk
# gradient, drawn by the app's own code (CupIcon) so the icon and the app always match.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
source "$ROOT/scripts/toolchain.sh"
scripts/swift-build.sh --product Nightrise
"$(swift build --show-bin-path)/Nightrise" --write-icon "$ROOT/Resources/AppIcon.icns"
