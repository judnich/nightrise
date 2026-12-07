# Sourced by the other scripts: makes sure the build uses a toolchain that has the macOS 27 SDK.
#
# The selected one (xcode-select -p) is used when it has it. When it doesn't (an older Xcode is
# selected, say, while newer command line tools are installed next to it), the first installed
# toolchain that does is used for this run, by setting DEVELOPER_DIR. Nothing on the Mac changes.

NIGHTRISE_MIN_SDK=27

# The major version of the macOS SDK of the toolchain in $1 (the selected one if empty), or 0.
nightrise_sdk_major() {
    local version
    version="$(DEVELOPER_DIR="${1:-${DEVELOPER_DIR:-}}" xcrun --sdk macosx --show-sdk-version 2>/dev/null)" || version=0
    version="${version%%.*}"
    [[ "$version" =~ ^[0-9]+$ ]] || version=0
    echo "$version"
}

if (( $(nightrise_sdk_major) < NIGHTRISE_MIN_SDK )); then
    nightrise_found=""
    for nightrise_dir in /Library/Developer/CommandLineTools /Applications/Xcode*.app/Contents/Developer; do
        [[ -d "$nightrise_dir" ]] || continue
        if (( $(nightrise_sdk_major "$nightrise_dir") >= NIGHTRISE_MIN_SDK )); then
            nightrise_found="$nightrise_dir"
            break
        fi
    done
    if [[ -z "$nightrise_found" ]]; then
        echo "Nightrise needs the macOS $NIGHTRISE_MIN_SDK SDK, and no installed Xcode or command line tools have it." >&2
        echo "Selected: $(xcode-select -p 2>/dev/null || echo none) (macOS $(nightrise_sdk_major) SDK)." >&2
        echo "Update Xcode, or install the latest command line tools: xcode-select --install" >&2
        exit 1
    fi
    export DEVELOPER_DIR="$nightrise_found"
    unset nightrise_found
fi
unset nightrise_dir
