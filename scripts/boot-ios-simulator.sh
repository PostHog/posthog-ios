#!/usr/bin/env bash
# Resolves and boots an iOS Simulator, waits for it to be ready, and prints its UDID on stdout.
# Prints nothing (and exits 0) for a non-simulator destination so callers can pass it through.
# Boot logs go to stderr so callers can capture stdout directly.
#
# usage: boot-ios-simulator.sh [destination]
set -euo pipefail

destination="${1:-}"

if [[ -n "$destination" && "$destination" != *"platform=iOS Simulator"* ]]; then
    exit 0
fi

udid="$(sed -nE 's/^(.*,)?id=([^,]+).*$/\2/p' <<< "$destination")"
if [[ -z "$udid" ]]; then
    name="$(sed -nE 's/^(.*,)?name=([^,]+).*$/\2/p' <<< "$destination")"
    os="$(sed -nE 's/^(.*,)?OS=([^,]+).*$/\2/p' <<< "$destination")"
    if [[ -n "$name" ]]; then
        # Without an OS, xcodebuild picks the newest runtime; simctl lists runtimes oldest first.
        udid="$(xcrun simctl list devices available | awk -v name="$name" -v os="$os" '
            /^-- / { m = $2 == "iOS" && (os == "" || os == "latest" || $3 == os || index(os, $3 ".") == 1); next }
            m { sub(/^ +/, ""); id = substr($0, length(name) + 3, 36); if (index($0, name " (") == 1 && id ~ /^[0-9A-F-]+$/) u = id }
            END { print u }
        ')"
    else
        # simctl lists runtimes oldest first; pick the first iPhone in the newest non-empty iOS runtime.
        udid="$(xcrun simctl list devices available | awk '
            /^-- / { m = $2 == "iOS"; picked = 0; next }
            m && !picked && /^[[:space:]]*iPhone/ {
                if (match($0, /[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}/)) {
                    u = substr($0, RSTART, RLENGTH)
                    picked = 1
                }
            }
            END { print u }
        ')"
    fi
fi

if [[ -z "$udid" ]]; then
    if [[ -z "$destination" ]]; then
        echo "No available iPhone simulator found; install one via Xcode or 'xcrun simctl create'." >&2
        exit 1
    fi
    echo "warning: no simulator matches '$destination'; xcodebuild will boot it." >&2
    exit 0
fi

xcrun simctl bootstatus "$udid" -b >&2
echo "$udid"
