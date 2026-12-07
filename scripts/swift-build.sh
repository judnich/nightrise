#!/usr/bin/env bash
# `swift build` with one linker warning left out, because it isn't about this project: with only
# the Command Line Tools installed, SwiftPM hands the linker two folders for test libraries that
# don't exist there. Every other warning and error is shown. Arguments are passed on.
set -euo pipefail
source "$(dirname "$0")/toolchain.sh"

swift build "$@" 2> >(grep -v "ld: warning: search path '/Library/Developer/CommandLineTools/Developer/" >&2 || true)
