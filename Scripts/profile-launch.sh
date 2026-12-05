#!/bin/bash
# Records a cold launch of the release build with Time Profiler and Points of Interest
# (the `com.umbra.launch` signposts from IDELaunchSignposts), then opens the trace.
#
#   Scripts/profile-launch.sh [seconds] [-- extra Umbra arguments]
#
# Seconds defaults to 15. Pass `-- --session-dir <empty folder>` for a clean profile instead of
# your own session. Traces go to build/launch-traces/.
set -euo pipefail

cd "$(dirname "$0")/.."

seconds=15
if [[ $# -gt 0 && "$1" != "--" ]]; then
    seconds="$1"
    shift
fi
[[ $# -gt 0 && "$1" == "--" ]] && shift

swift build -c release --package-path Umbra
binary="$(swift build -c release --package-path Umbra --show-bin-path)/Umbra"

# Instruments can only attach to a binary that allows it.
entitlements="$(mktemp -t umbra-profile).plist"
trap 'rm -f "$entitlements"' EXIT
cat > "$entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>com.apple.security.get-task-allow</key><true/>
</dict></plist>
PLIST
codesign --force --sign - --entitlements "$entitlements" "$binary"

out="build/launch-traces"
mkdir -p "$out"
trace="$out/launch-$(date +%Y%m%d-%H%M%S).trace"

echo "Recording $seconds s -> $trace"
xctrace record \
    --instrument 'Time Profiler' \
    --instrument 'Points of Interest' \
    --time-limit "${seconds}s" \
    --output "$trace" \
    --launch -- "$binary" "$@"

echo "In Instruments, filter Points of Interest by subsystem com.umbra.launch."
open "$trace"
