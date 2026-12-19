#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/test-survey-ui.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir "$tmp/bin"

cat >"$tmp/bin/xcpretty" <<'EOF'
#!/bin/sh
cat
EOF
chmod +x "$tmp/bin/xcpretty"

cat >"$tmp/bin/xcrun" <<'EOF'
#!/bin/sh
set -eu

subcmd="$1"
shift

case "$subcmd" in
    simctl)
        count=0
        if [ -f "$TEST_STATE_DIR/simctl-count" ]; then
            count="$(cat "$TEST_STATE_DIR/simctl-count")"
        fi
        count=$((count + 1))
        printf '%s' "$count" >"$TEST_STATE_DIR/simctl-count"
        printf '%s\n' "$@" >"$TEST_STATE_DIR/simctl-$count"

        if [ "$1" = "list" ]; then
            cat <<'DEVICES'
== Devices ==
-- iOS 17.5 --
    iPhone 16 (11111111-1111-1111-1111-111111111111) (Shutdown)
    iPhone 16 Pro (33333333-3333-3333-3333-333333333333) (Shutdown)
-- iOS 18.2 --
    iPhone 16 (22222222-2222-2222-2222-222222222222) (Shutdown)
    iPhone 16 Pro (44444444-4444-4444-4444-444444444444) (Shutdown)
-- tvOS 18.2 --
    Apple TV (55555555-5555-5555-5555-555555555555) (Shutdown)
DEVICES
        fi
        exit 0
        ;;
    xcodebuild)
        count=0
        if [ -f "$TEST_STATE_DIR/xcodebuild-count" ]; then
            count="$(cat "$TEST_STATE_DIR/xcodebuild-count")"
        fi
        count=$((count + 1))
        printf '%s' "$count" >"$TEST_STATE_DIR/xcodebuild-count"
        printf '%s\n' "$@" >"$TEST_STATE_DIR/xcodebuild-$count"

        prev=""
        bundle_path=""
        for arg in "$@"; do
            case "$prev" in
                -resultBundlePath)
                    bundle_path="$arg"
                    prev=""
                    continue
                    ;;
                -only-testing | -skip-testing)
                    prev=""
                    continue
                    ;;
            esac
            case "$arg" in
                -resultBundlePath | -only-testing | -skip-testing)
                    prev="$arg"
                    ;;
            esac
        done

        if [ -n "$prev" ]; then
            echo "xcodebuild: error: option '$prev' requires at least one argument" >&2
            exit 64
        fi

        if [ -n "$bundle_path" ]; then
            if [ -e "$bundle_path" ]; then
                echo "xcodebuild: error: Existing file at -resultBundlePath \"$bundle_path\"" >&2
                exit 64
            fi
            mkdir -p "$bundle_path"
        fi

        echo "xcodebuild call $count: $1"
        case "$count" in
            1) exit "${TEST_XCODEBUILD_EXIT_1:-0}" ;;
            2)
                echo "Test Case '-[PostHogSurveyUITests.SurveyAutoSubmitUITests testCustomSkipButtonText]' passed (warm-up)."
                exit "${TEST_XCODEBUILD_EXIT_2:-0}"
                ;;
            3)
                echo "Test Case '-[PostHogSurveyUITests.SurveyAutoSubmitUITests testCustomSkipButtonText]' passed (0.1 seconds)."
                exit "${TEST_XCODEBUILD_EXIT_3:-0}"
                ;;
            *) exit 0 ;;
        esac
        ;;
    *)
        echo "unexpected xcrun subcommand: $subcmd" >&2
        exit 1
        ;;
esac
EOF
chmod +x "$tmp/bin/xcrun"

fail() {
    echo "error: $*" >&2
    exit 1
}

assert_has_line() {
    local file="$1" expected="$2"
    grep -Fxq -- "$expected" "$file" || fail "Expected '$expected' in $file, got: $(tr '\n' ' ' <"$file")"
}

assert_lacks_line() {
    local file="$1" unexpected="$2"
    if grep -Fxq -- "$unexpected" "$file"; then
        fail "Did not expect '$unexpected' in $file, got: $(tr '\n' ' ' <"$file")"
    fi
}

assert_first_line() {
    local file="$1" expected="$2" first
    first="$(head -n 1 "$file")"
    [[ "$first" == "$expected" ]] || fail "Expected first line '$expected' in $file, got '$first'"
}

assert_adjacent_lines() {
    local file="$1" first="$2" second="$3"
    awk -v a="$first" -v b="$second" '
        NR > 1 && prev == a && $0 == b { found = 1 }
        { prev = $0 }
        END { exit(found ? 0 : 1) }
    ' "$file" || fail "Expected '$first' followed by '$second' in $file, got: $(tr '\n' ' ' <"$file")"
}

case_num=0
run_case() {
    local expected_exit="$1"
    shift
    case_num=$((case_num + 1))
    state="$tmp/case-$case_num"
    mkdir -p "$state"
    output_file="$state/output"

    local actual_exit=0
    TEST_STATE_DIR="$state" \
        TEST_XCODEBUILD_EXIT_1="${case_exit_1:-0}" \
        TEST_XCODEBUILD_EXIT_2="${case_exit_2:-0}" \
        TEST_XCODEBUILD_EXIT_3="${case_exit_3:-0}" \
        PATH="$tmp/bin:$PATH" \
        "${TEST_BASH:-${BASH:-bash}}" "$script" "$@" >"$output_file" 2>&1 || actual_exit=$?

    case_exit_1=0
    case_exit_2=0
    case_exit_3=0

    if [[ "$actual_exit" -ne "$expected_exit" ]]; then
        fail "Case $case_num: expected exit $expected_exit, got $actual_exit. Output: $(<"$output_file")"
    fi
    if grep -qi 'unbound variable' "$output_file"; then
        fail "Case $case_num: hit unbound variable: $(<"$output_file")"
    fi
}

default_dest="platform=iOS Simulator,id=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

# 1. -resultBundlePath <path> is omitted from build and warm-up, passed only to the final run;
# subcommands and $log contents exclude warm-up output.
bundle1="$tmp/bundle-1.xcresult"
run_case 0 "$default_dest" "$tmp/log-1" -resultBundlePath "$bundle1"
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected 3 xcodebuild calls"
[[ -d "$bundle1" ]] || fail "Expected final run to create $bundle1"
assert_first_line "$state/xcodebuild-1" "build-for-testing"
assert_first_line "$state/xcodebuild-2" "test-without-building"
assert_first_line "$state/xcodebuild-3" "test-without-building"
assert_lacks_line "$state/xcodebuild-1" "-resultBundlePath"
assert_lacks_line "$state/xcodebuild-1" "$bundle1"
assert_lacks_line "$state/xcodebuild-2" "-resultBundlePath"
assert_lacks_line "$state/xcodebuild-2" "$bundle1"
assert_adjacent_lines "$state/xcodebuild-3" "-resultBundlePath" "$bundle1"
assert_has_line "$tmp/log-1" "xcodebuild call 1: build-for-testing"
assert_lacks_line "$tmp/log-1" "xcodebuild call 2: test-without-building"
assert_lacks_line "$tmp/log-1" "Test Case '-[PostHogSurveyUITests.SurveyAutoSubmitUITests testCustomSkipButtonText]' passed (warm-up)."
assert_has_line "$tmp/log-1" "xcodebuild call 3: test-without-building"
assert_has_line "$tmp/log-1" "Test Case '-[PostHogSurveyUITests.SurveyAutoSubmitUITests testCustomSkipButtonText]' passed (0.1 seconds)."

# 2. -resultBundlePath=<path> is omitted from build and warm-up, passed only to the final run.
bundle2="$tmp/bundle-2.xcresult"
run_case 0 "$default_dest" "$tmp/log-2" "-resultBundlePath=$bundle2"
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected 3 xcodebuild calls"
assert_lacks_line "$state/xcodebuild-1" "-resultBundlePath=$bundle2"
assert_lacks_line "$state/xcodebuild-2" "-resultBundlePath=$bundle2"
assert_has_line "$state/xcodebuild-3" "-resultBundlePath=$bundle2"

# 3. Colon and space-separated -only-testing / -skip-testing are omitted from warm-up, passed to final run.
run_case 0 "$default_dest" "$tmp/log-3" \
    -only-testing:PostHogSurveyUITests/SuiteA/testOne \
    -skip-testing:PostHogSurveyUITests/SuiteA/testTwo \
    -only-testing PostHogSurveyUITests/SuiteB/testThree \
    -skip-testing PostHogSurveyUITests/SuiteB/testFour
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected 3 xcodebuild calls"
assert_lacks_line "$state/xcodebuild-2" "-only-testing:PostHogSurveyUITests/SuiteA/testOne"
assert_lacks_line "$state/xcodebuild-2" "-skip-testing:PostHogSurveyUITests/SuiteA/testTwo"
assert_lacks_line "$state/xcodebuild-2" "-only-testing"
assert_lacks_line "$state/xcodebuild-2" "PostHogSurveyUITests/SuiteB/testThree"
assert_lacks_line "$state/xcodebuild-2" "-skip-testing"
assert_lacks_line "$state/xcodebuild-2" "PostHogSurveyUITests/SuiteB/testFour"
assert_has_line "$state/xcodebuild-2" "-only-testing:PostHogSurveyUITests/SurveyAutoSubmitUITests/testCustomSkipButtonText"
for call in 1 3; do
    assert_has_line "$state/xcodebuild-$call" "-only-testing:PostHogSurveyUITests/SuiteA/testOne"
    assert_has_line "$state/xcodebuild-$call" "-skip-testing:PostHogSurveyUITests/SuiteA/testTwo"
    assert_adjacent_lines "$state/xcodebuild-$call" "-only-testing" "PostHogSurveyUITests/SuiteB/testThree"
    assert_adjacent_lines "$state/xcodebuild-$call" "-skip-testing" "PostHogSurveyUITests/SuiteB/testFour"
done

# 4. Other args (including values with spaces) are forwarded to all 3 invocations.
bundle4="$tmp/bundle with spaces.xcresult"
dd_path="$tmp/derived data dir"
run_case 0 "$default_dest" "$tmp/log-4" \
    -derivedDataPath "$dd_path" \
    -resultBundlePath "$bundle4" \
    "CUSTOM_SETTING=hello world"
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected 3 xcodebuild calls"
[[ -d "$bundle4" ]] || fail "Expected final run to create '$bundle4'"
for call in 1 2 3; do
    assert_adjacent_lines "$state/xcodebuild-$call" "-derivedDataPath" "$dd_path"
    assert_has_line "$state/xcodebuild-$call" "CUSTOM_SETTING=hello world"
done
assert_lacks_line "$state/xcodebuild-1" "-resultBundlePath"
assert_lacks_line "$state/xcodebuild-2" "-resultBundlePath"
assert_adjacent_lines "$state/xcodebuild-3" "-resultBundlePath" "$bundle4"

# 5. Zero extra args works cleanly under set -u (including bash 3.2 /bin/bash).
run_case 0 "$default_dest" "$tmp/log-5"
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected 3 xcodebuild calls with zero extra args"
if [[ -x /bin/bash ]]; then
    TEST_BASH=/bin/bash run_case 0 "$default_dest" "$tmp/log-5-bash32"
    [[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected 3 xcodebuild calls under /bin/bash"
fi

# 6. Trailing -resultBundlePath (or selector) with no value does not crash with unbound variable.
run_case 64 "$default_dest" "$tmp/log-6a" -derivedDataPath "$dd_path" -resultBundlePath
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected build and warm-up to succeed before final run rejected trailing -resultBundlePath"
assert_lacks_line "$state/xcodebuild-1" "-resultBundlePath"
assert_lacks_line "$state/xcodebuild-2" "-resultBundlePath"
assert_has_line "$state/xcodebuild-3" "-resultBundlePath"

run_case 64 "$default_dest" "$tmp/log-6b" -only-testing
[[ "$(<"$state/xcodebuild-count")" == "1" ]] || fail "Expected build-for-testing to fail on trailing -only-testing without unbound variable"
assert_has_line "$state/xcodebuild-1" "-only-testing"

# 7. Destination resolution: id=, name=, name=+OS=, and non-simulator destination.
# id= boots directly without listing devices.
run_case 0 "platform=iOS Simulator,id=AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE" "$tmp/log-7a"
[[ "$(<"$state/simctl-count")" == "1" ]] || fail "Expected 1 simctl call for id= destination"
assert_adjacent_lines "$state/simctl-1" "bootstatus" "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"

# name= without OS= picks the newest iOS runtime's matching device.
run_case 0 "platform=iOS Simulator,name=iPhone 16" "$tmp/log-7b"
[[ "$(<"$state/simctl-count")" == "2" ]] || fail "Expected list + bootstatus for name= destination"
assert_has_line "$state/simctl-1" "list"
assert_adjacent_lines "$state/simctl-2" "bootstatus" "22222222-2222-2222-2222-222222222222"

# name= with OS= picks the matching OS runtime's device.
run_case 0 "platform=iOS Simulator,name=iPhone 16,OS=17.5" "$tmp/log-7c"
[[ "$(<"$state/simctl-count")" == "2" ]] || fail "Expected list + bootstatus for name=+OS= destination"
assert_adjacent_lines "$state/simctl-2" "bootstatus" "11111111-1111-1111-1111-111111111111"

# Non-simulator destination skips simctl completely.
run_case 0 "platform=macOS" "$tmp/log-7d"
[[ ! -f "$state/simctl-count" ]] || fail "Did not expect simctl to run for non-simulator destination"
assert_adjacent_lines "$state/xcodebuild-3" "-destination" "platform=macOS"

# 8. Build failure stops immediately; warm-up failure is ignored; final test run failure propagates.
case_exit_1=65
run_case 65 "$default_dest" "$tmp/log-8-build-fail"
[[ "$(<"$state/xcodebuild-count")" == "1" ]] || fail "Expected build failure to stop before warm-up and final run"

case_exit_2=65
run_case 0 "$default_dest" "$tmp/log-8a"
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected final run after warm-up failure"

case_exit_3=65
run_case 65 "$default_dest" "$tmp/log-8b"
[[ "$(<"$state/xcodebuild-count")" == "3" ]] || fail "Expected final run failure to propagate"
assert_lacks_line "$tmp/log-8b" "Test Case '-[PostHogSurveyUITests.SurveyAutoSubmitUITests testCustomSkipButtonText]' passed (warm-up)."

echo 'test-survey-ui tests passed'
