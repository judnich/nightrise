#!/usr/bin/env bash
# Runs the core's self-checking tests. Arguments are passed on (for example --live or --schema).
set -euo pipefail

cd "$(dirname "$0")/.."
source scripts/toolchain.sh
# The build is only worth showing when it fails.
if ! log="$(scripts/swift-build.sh --product NightriseCoreCheck 2>&1)"; then
    echo "$log" >&2
    exit 1
fi
exec "$(swift build --show-bin-path)/NightriseCoreCheck" "$@"
