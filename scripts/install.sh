#!/usr/bin/env bash
# Builds Nightrise, installs it to /Applications and opens it.
#
#   scripts/install.sh
#   scripts/install.sh --no-keep-display-on   # options are passed on to build-app.sh
#
# To build without installing, use scripts/build-app.sh.
set -euo pipefail
exec "$(cd "$(dirname "$0")" && pwd)/build-app.sh" --install "$@"
