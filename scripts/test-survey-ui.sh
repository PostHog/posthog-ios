#!/usr/bin/env bash
# Runs the survey UI tests on a simulator that has booted and launched the test host once.
#
# On a fresh CI simulator the first app launches can stall for over a minute, which fails whichever
# tests run first. Booting before the build and launching once in a separate warm-up run absorbs
# that stall. The warm-up's result is ignored; every test still runs, once, in the real run.
#
# usage: test-survey-ui.sh <destination> <log> [xcodebuild args...]
set -euo pipefail

destination="${1:?usage: $0 <destination> <log> [xcodebuild args...]}"
log="${2:?usage: $0 <destination> <log> [xcodebuild args...]}"
shift 2

destination_field() {
    sed -nE "s/^(.*,)?$1=([^,]+).*$/\2/p" <<< "$destination"
}

# Without an OS, xcodebuild picks the newest runtime; simctl lists runtimes oldest first.
simulator_udid() {
    local id
    id="$(destination_field id)"
    if [[ -n "$id" ]]; then
        echo "$id"
        return
    fi
    xcrun simctl list devices available | awk -v name="$(destination_field name)" -v os="$(destination_field OS)" '
        /^-- / { matches = $2 == "iOS" && (os == "" || os == "latest" || $3 == os || index(os, $3 ".") == 1); next }
        matches {
            sub(/^ +/, "")
            id = substr($0, length(name) + 3, 36)
            if (index($0, name " (") == 1 && id ~ /^[0-9A-F-]+$/) udid = id
        }
        END { print udid }
    '
}

if [[ "$destination" == *"platform=iOS Simulator"* ]]; then
    udid="$(simulator_udid)"
    if [[ -n "$udid" ]]; then
        xcrun simctl bootstatus "$udid" -b
    else
        echo "warning: no simulator matches '$destination'; xcodebuild will boot it." >&2
    fi
fi

# xcodebuild fails when -resultBundlePath already exists, so reserve it for the real run.
# The warm-up picks its own test, so a caller's selectors must not widen it.
build_args=()
warm_up_args=()
skip_next=""
for arg in "$@"; do
    if [[ "$skip_next" == "both" ]]; then
        skip_next=""
        continue
    elif [[ "$skip_next" == "warm_up" ]]; then
        build_args+=("$arg")
        skip_next=""
        continue
    fi
    case "$arg" in
        -resultBundlePath)
            skip_next="both"
            ;;
        -resultBundlePath=*)
            ;;
        -only-testing | -skip-testing)
            build_args+=("$arg")
            skip_next="warm_up"
            ;;
        -only-testing:* | -skip-testing:*)
            build_args+=("$arg")
            ;;
        *)
            build_args+=("$arg")
            warm_up_args+=("$arg")
            ;;
    esac
done

run_xcodebuild() {
    xcrun xcodebuild "$1" -project PostHog.xcodeproj -scheme PostHogSurveyUI \
        -destination "$destination" -parallel-testing-enabled NO "${@:2}" 2>&1
}

run_xcodebuild build-for-testing ${build_args[@]+"${build_args[@]}"} | tee "$log" | xcpretty

echo "Warming up the survey test host"
run_xcodebuild test-without-building ${warm_up_args[@]+"${warm_up_args[@]}"} \
    -only-testing:PostHogSurveyUITests/SurveyAutoSubmitUITests/testCustomSkipButtonText | xcpretty || true

run_xcodebuild test-without-building "$@" | tee -a "$log" | xcpretty
