#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
UPLOAD_SCRIPT="${ROOT_DIR}/build-tools/upload-symbols.sh"
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

PRE_RELEASE_HOG_VERSION="0.3.0"
HOG_EXIT_SUCCESS=0
HOG_EXIT_NEEDS_PERSON=3

fail() {
    echo "error: $*" >&2
    exit 1
}

assert_file_contains_line() {
    local file="$1"
    local expected="$2"
    grep -Fxq -- "$expected" "$file" || fail "Expected '$expected' in $file"
}

# Fails unless the script printed the line exactly once.
assert_output_has_line_once() {
    local expected="$1"
    local count

    count=$(printf '%s\n' "$OUTPUT" | grep -Fxc -- "$expected" || true)
    [ "$count" = "1" ] || fail "Expected '$expected' once in the output, found it $count times: $OUTPUT"
}

assert_output_lacks() {
    local unexpected="$1"

    if [[ "$OUTPUT" == *"$unexpected"* ]]; then
        fail "Did not expect '$unexpected' in the output: $OUTPUT"
    fi
}

legacy_variable_warning() {
    echo "warning: [PostHog] $1 is a posthog-cli variable. hog reads it as $2 for you, but a future major release will stop reading it. Rename it to $2. Migration guide: https://posthog.com/docs/cli/migrating"
}

oidc_hint() {
    echo "warning: [PostHog] This build runs in $1, which can upload with the job's OIDC token instead of a personal API key. Run \`hog ci setup --scope error_tracking:write\` once in the repository, then remove the key. Migration guide: https://posthog.com/docs/cli/migrating"
}

POSTHOG_CLI_DEPRECATION="warning: [PostHog] posthog-cli is deprecated and replaced by hog, PostHog's new CLI. Install hog to keep uploading: https://posthog.com/docs/cli/migrating"
SETUP_HOG_SENTENCE="In GitHub Actions, install hog with the PostHog/setup-hog action, and the job can upload with its OIDC token instead of a personal API key."

assert_file_does_not_contain_line() {
    local file="$1"
    local unexpected="$2"
    if grep -Fxq -- "$unexpected" "$file"; then
        fail "Did not expect '$unexpected' in $file"
    fi
}

create_fixture() {
    local name="$1"
    FIXTURE_DIR="${TEMP_DIR}/${name}"
    HOME_DIR="${FIXTURE_DIR}/home"
    FAKE_BIN="${FIXTURE_DIR}/bin"
    SRC_ROOT="${FIXTURE_DIR}/source"
    DSYM_FOLDER="${FIXTURE_DIR}/dSYMs"
    DSYM_NAME="ExampleApp.app.dSYM"
    EXECUTABLE_NAME="ExampleApp"
    MAIN_DWARF="${DSYM_FOLDER}/${DSYM_NAME}/Contents/Resources/DWARF/${EXECUTABLE_NAME}"
    TARGET_BUILD_DIR="${FIXTURE_DIR}/build"
    EXECUTABLE_PATH="ExampleApp.app/ExampleApp"
    APP_EXECUTABLE="${TARGET_BUILD_DIR}/${EXECUTABLE_PATH}"
    CLI_ARGS_FILE="${FIXTURE_DIR}/cli-args"
    CLI_ENV_FILE="${FIXTURE_DIR}/cli-env"
    CLI_NAME_FILE="${FIXTURE_DIR}/cli-name"
    CLI_DOTENV_FILE="${FIXTURE_DIR}/cli-dotenv"
    CLI_PATH_FILE="${FIXTURE_DIR}/cli-path"
    HOG_PATH="${HOME_DIR}/.local/bin/hog"
    DWARFDUMP_ATTEMPTS="${FIXTURE_DIR}/dwarfdump-attempts"
    LSOF_ATTEMPTS="${FIXTURE_DIR}/lsof-attempts"
    XCRUN_MARKER="${FIXTURE_DIR}/xcrun-ran"
    HOG_VERSION_MARKER="${FIXTURE_DIR}/hog-version-ran"
    TEST_CONFIGURATION="Release"
    TEST_DEBUG_INFORMATION_FORMAT="dwarf-with-dsym"
    TEST_DSYM_TIMEOUT="60"
    TEST_APP_VERSION=""
    TEST_BUILD_NUMBER=""
    TEST_VERSION_MAJOR=""
    TEST_VERSION_MINOR=""
    TEST_BUILD_PREFIX=""
    TEST_INFOPLIST_PREPROCESS="NO"
    TEST_INFOPLIST_PATH=""
    TEST_CLI_VERSION="0.10.0"
    TEST_HOG_EXIT="$HOG_EXIT_SUCCESS"
    TEST_BASH_XTRACE=""

    mkdir -p "$HOME_DIR/.posthog" "$FAKE_BIN" "$SRC_ROOT/Config" "$(dirname "$MAIN_DWARF")" "$(dirname "$APP_EXECUTABLE")"
    printf 'dwarf' > "$MAIN_DWARF"
    printf 'executable' > "$APP_EXECUTABLE"

    cat > "$HOME_DIR/.posthog/posthog-cli" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "posthog-cli $TEST_CLI_VERSION"
    exit 0
fi
printf 'posthog-cli' > "$TEST_CLI_NAME_FILE"
printf '%s' "$0" > "$TEST_CLI_PATH_FILE"
printf '%s\n' "$@" > "$TEST_CLI_ARGS_FILE"
EOF
    chmod +x "$HOME_DIR/.posthog/posthog-cli"

    cat > "$FAKE_BIN/sleep" <<'EOF'
#!/bin/sh
exit 0
EOF
    chmod +x "$FAKE_BIN/sleep"

    cat > "$FAKE_BIN/lsof" <<'EOF'
#!/bin/sh
exit 1
EOF
    chmod +x "$FAKE_BIN/lsof"

    cat > "$FAKE_BIN/xcrun" <<'EOF'
#!/bin/sh
printf 'UUID: CURRENT-UUID (arm64) %s\n' "$3"
EOF
    chmod +x "$FAKE_BIN/xcrun"
}

# Installs a fake hog where the install script puts it. It records its arguments and HOG_ variables.
# It reports a pre-release version and records that it was asked, so a version check would show.
install_fake_hog() {
    local path="${1:-$HOG_PATH}"
    mkdir -p "$(dirname "$path")"
    cat > "$path" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then
    touch "$TEST_HOG_VERSION_MARKER"
    echo "hog $TEST_PRE_RELEASE_HOG_VERSION"
    exit 0
fi
printf 'hog' > "$TEST_CLI_NAME_FILE"
printf '%s' "$0" > "$TEST_CLI_PATH_FILE"
printf '%s\n' "$@" > "$TEST_CLI_ARGS_FILE"
env | grep '^HOG_' | sort > "$TEST_CLI_ENV_FILE"
if [ -n "$HOG_DOTENV_FILE" ]; then
    cat "$HOG_DOTENV_FILE" > "$TEST_CLI_DOTENV_FILE"
fi
# Stands in for Ctrl-C, which reaches the script and hog together.
if [ "${TEST_HOG_INTERRUPT:-}" = "1" ]; then
    kill -INT "$PPID"
    kill -INT $$
fi
exit "$TEST_HOG_EXIT"
EOF
    chmod +x "$path"
}

# An optional fourth argument sets CFBundleIdentifier.
write_plist() {
    local path="$1"
    local release_version="$2"
    local build_version="$3"
    local bundle_identifier="${4:-}"
    local identifier_entry=""

    if [ -n "$bundle_identifier" ]; then
        identifier_entry="<key>CFBundleIdentifier</key><string>${bundle_identifier}</string>"
    fi

    cat > "$path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    ${identifier_entry}
    <key>CFBundleShortVersionString</key>
    <string>${release_version}</string>
    <key>CFBundleVersion</key>
    <string>${build_version}</string>
</dict>
</plist>
EOF
}

# Extra NAME=value arguments are passed to the script's environment. TEST_DEFAULT_SEARCH_PATH=1 leaves
# POSTHOG_CLI_SEARCH_PATH unset, so the script adds its default folders to PATH.
run_upload() {
    local search_path=(POSTHOG_CLI_SEARCH_PATH=)

    if [ -n "${TEST_DEFAULT_SEARCH_PATH:-}" ]; then
        search_path=(-u POSTHOG_CLI_SEARCH_PATH)
    fi

    set +e
    OUTPUT=$(env \
        -u HOG_PERSONAL_API_KEY -u HOG_PROJECT_ID -u HOG_HOST -u HOG_INSTALL_DIR -u HOG_DRY_RUN \
        -u POSTHOG_CLI_API_KEY -u POSTHOG_CLI_TOKEN -u POSTHOG_CLI_PROJECT_ID -u POSTHOG_CLI_ENV_ID \
        -u POSTHOG_CLI_HOST -u POSTHOG_CLI_INSTALL_DIR -u POSTHOG_CLI_DRY_RUN \
        -u DEPOT_JOB_URL -u GITHUB_ACTIONS -u GITLAB_CI -u CI_SERVER_URL \
        -u HOG_DOTENV_FILE -u POSTHOG_CLI_DOTENV_FILE \
        -u HOG_RATE_LIMIT -u HOG_UPLOAD_CONCURRENCY -u HOG_RELEASE_MODE -u HOG_HOME \
        -u POSTHOG_CLIENT_RATE_LIMIT -u POSTHOG_CLI_SOURCEMAP_UPLOAD_CONCURRENCY \
        -u POSTHOG_RELEASE_MODE -u POSTHOG_HOME \
        "${search_path[@]}" \
        HOME="$HOME_DIR" \
        PATH="$FAKE_BIN:/usr/bin:/bin" \
        CONFIGURATION="$TEST_CONFIGURATION" \
        DEBUG_INFORMATION_FORMAT="$TEST_DEBUG_INFORMATION_FORMAT" \
        POSTHOG_DSYM_TIMEOUT="$TEST_DSYM_TIMEOUT" \
        POSTHOG_LSOF_PATH="$FAKE_BIN/lsof" \
        DWARF_DSYM_FOLDER_PATH="$DSYM_FOLDER" \
        DWARF_DSYM_FILE_NAME="$DSYM_NAME" \
        EXECUTABLE_NAME="$EXECUTABLE_NAME" \
        TARGET_BUILD_DIR="$TARGET_BUILD_DIR" \
        EXECUTABLE_PATH="$EXECUTABLE_PATH" \
        SRCROOT="$SRC_ROOT" \
        INFOPLIST_FILE="$TEST_INFOPLIST_FILE" \
        INFOPLIST_PREPROCESS="$TEST_INFOPLIST_PREPROCESS" \
        INFOPLIST_PATH="$TEST_INFOPLIST_PATH" \
        PRODUCT_BUNDLE_IDENTIFIER="com.example.app" \
        MARKETING_VERSION="1.0" \
        CURRENT_PROJECT_VERSION="1" \
        APP_VERSION="$TEST_APP_VERSION" \
        BUILD_NUMBER="$TEST_BUILD_NUMBER" \
        VERSION_MAJOR="$TEST_VERSION_MAJOR" \
        VERSION_MINOR="$TEST_VERSION_MINOR" \
        BUILD_PREFIX="$TEST_BUILD_PREFIX" \
        TEST_CLI_ARGS_FILE="$CLI_ARGS_FILE" \
        TEST_DWARFDUMP_ATTEMPTS="$DWARFDUMP_ATTEMPTS" \
        TEST_LSOF_ATTEMPTS="$LSOF_ATTEMPTS" \
        TEST_XCRUN_MARKER="$XCRUN_MARKER" \
        TEST_CLI_VERSION="$TEST_CLI_VERSION" \
        TEST_CLI_ENV_FILE="$CLI_ENV_FILE" \
        TEST_CLI_NAME_FILE="$CLI_NAME_FILE" \
        TEST_CLI_DOTENV_FILE="$CLI_DOTENV_FILE" \
        TEST_CLI_PATH_FILE="$CLI_PATH_FILE" \
        TEST_HOG_VERSION_MARKER="$HOG_VERSION_MARKER" \
        TEST_PRE_RELEASE_HOG_VERSION="$PRE_RELEASE_HOG_VERSION" \
        TEST_HOG_EXIT="$TEST_HOG_EXIT" \
        "$@" \
        "${TEST_SHELL:-bash}" ${TEST_BASH_XTRACE:+-x} "$UPLOAD_SCRIPT" 2>&1)
    STATUS=$?
    set -e
}

test_waits_for_current_dsym_and_uses_source_plist_versions() {
    create_fixture "ready"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    cat > "$FAKE_BIN/xcrun" <<'EOF'
#!/bin/sh
case "$3" in
    *.dSYM/*)
        attempts=$(cat "$TEST_DWARFDUMP_ATTEMPTS" 2>/dev/null || printf 0)
        attempts=$((attempts + 1))
        printf '%s' "$attempts" > "$TEST_DWARFDUMP_ATTEMPTS"
        if [ "$attempts" -lt 3 ]; then
            printf 'UUID: OLD-UUID (arm64) %s\n' "$3"
        else
            printf 'UUID: CURRENT-UUID (arm64) %s\n' "$3"
        fi
        ;;
    *) printf 'UUID: CURRENT-UUID (arm64) %s\n' "$3" ;;
esac
EOF
    chmod +x "$FAKE_BIN/xcrun"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$DWARFDUMP_ATTEMPTS")" = "3" ] || fail "Expected three dSYM readiness attempts"
    [ -f "$CLI_ARGS_FILE" ] || fail "Expected posthog-cli to run"
    assert_file_contains_line "$CLI_ARGS_FILE" "--release-version"
    assert_file_contains_line "$CLI_ARGS_FILE" "2.10.0"
    assert_file_contains_line "$CLI_ARGS_FILE" "--build"
    assert_file_contains_line "$CLI_ARGS_FILE" "154"
}

test_uses_info_plist_with_supported_cli_versions() {
    local version
    for version in "0.15.1" "0.16.0"; do
        create_fixture "info-plist-${version}"
        write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
        TEST_INFOPLIST_FILE="Config/Info.plist"
        TEST_CLI_VERSION="$version"

        run_upload

        [ "$STATUS" -eq 0 ] || fail "Expected upload with posthog-cli $version to succeed: $OUTPUT"
        assert_file_contains_line "$CLI_ARGS_FILE" "--info-plist"
        assert_file_contains_line "$CLI_ARGS_FILE" "$SRC_ROOT/Config/Info.plist"
        assert_file_contains_line "$CLI_ARGS_FILE" "--release-name"
        assert_file_contains_line "$CLI_ARGS_FILE" "com.example.app"
        assert_file_contains_line "$CLI_ARGS_FILE" "--release-version"
        assert_file_contains_line "$CLI_ARGS_FILE" "2.10.0"
        assert_file_contains_line "$CLI_ARGS_FILE" "--build"
        assert_file_contains_line "$CLI_ARGS_FILE" "154"
    done
}

test_waits_until_matching_dsym_is_closed_for_writing() {
    create_fixture "still-writing"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    cat > "$FAKE_BIN/xcrun" <<'EOF'
#!/bin/sh
printf 'UUID: CURRENT-UUID (arm64) %s\n' "$3"
EOF
    chmod +x "$FAKE_BIN/xcrun"

    cat > "$FAKE_BIN/lsof" <<'EOF'
#!/bin/sh
attempts=$(cat "$TEST_LSOF_ATTEMPTS" 2>/dev/null || printf 0)
attempts=$((attempts + 1))
printf '%s' "$attempts" > "$TEST_LSOF_ATTEMPTS"
if [ "$attempts" -lt 3 ]; then
    printf 'p123\nf4\naw\n'
    exit 0
fi
exit 1
EOF
    chmod +x "$FAKE_BIN/lsof"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected upload to wait for the dSYM writer: $OUTPUT"
    [ "$(cat "$LSOF_ATTEMPTS")" = "3" ] || fail "Expected three checks for an active dSYM writer"
    [ -f "$CLI_ARGS_FILE" ] || fail "Expected posthog-cli to run after the writer closed"
}

test_fails_when_dsym_never_matches() {
    create_fixture "not-ready"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    TEST_DSYM_TIMEOUT="2"

    cat > "$FAKE_BIN/xcrun" <<'EOF'
#!/bin/sh
case "$3" in
    *.dSYM/*) printf 'UUID: OLD-UUID (arm64) %s\n' "$3" ;;
    *) printf 'UUID: CURRENT-UUID (arm64) %s\n' "$3" ;;
esac
EOF
    chmod +x "$FAKE_BIN/xcrun"

    run_upload

    [ "$STATUS" -eq 1 ] || fail "Expected an unavailable dSYM to fail the build"
    [[ "$OUTPUT" == *"was not ready after 2 seconds"* ]] || fail "Expected a timeout error when the dSYM stays unavailable"
    [ ! -f "$CLI_ARGS_FILE" ] || fail "posthog-cli must not run with a stale dSYM"
}

test_checks_for_cli_before_waiting_for_dsym() {
    create_fixture "missing-cli"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    rm "$HOME_DIR/.posthog/posthog-cli"

    cat > "$FAKE_BIN/xcrun" <<'EOF'
#!/bin/sh
touch "$TEST_XCRUN_MARKER"
exit 1
EOF
    chmod +x "$FAKE_BIN/xcrun"

    run_upload

    [ "$STATUS" -eq 1 ] || fail "Expected a missing CLI to fail the build"
    [[ "$OUTPUT" == *"hog not found"* ]] || fail "Expected the missing CLI error, got: $OUTPUT"
    [ ! -f "$XCRUN_MARKER" ] || fail "dSYM polling must not run before checking for posthog-cli"
}

test_resolves_custom_build_setting_references() {
    local version
    for version in "0.10.0" "0.15.1"; do
        create_fixture "custom-build-settings-${version}"
        write_plist "$SRC_ROOT/Config/Info.plist" "\$(APP_VERSION)" "\${BUILD_NUMBER}"
        TEST_INFOPLIST_FILE="$SRC_ROOT/Config/Info.plist"
        TEST_APP_VERSION="9.9.9"
        TEST_BUILD_NUMBER="321"
        TEST_CLI_VERSION="$version"

        run_upload

        [ "$STATUS" -eq 0 ] || fail "Expected custom build-setting versions to resolve with posthog-cli $version: $OUTPUT"
        assert_file_contains_line "$CLI_ARGS_FILE" "9.9.9"
        assert_file_contains_line "$CLI_ARGS_FILE" "321"
    done
}

test_falls_back_for_preprocessed_plist_values() {
    local version
    for version in "0.10.0" "0.15.1"; do
        create_fixture "preprocessed-${version}"
        write_plist "$SRC_ROOT/Config/Info.plist" "APP_VERSION" "APP_BUILD"
        TEST_INFOPLIST_FILE="$SRC_ROOT/Config/Info.plist"
        TEST_INFOPLIST_PREPROCESS="YES"
        TEST_CLI_VERSION="$version"

        run_upload

        [ "$STATUS" -eq 0 ] || fail "Expected preprocessed plist values to use Xcode fallbacks with posthog-cli $version: $OUTPUT"
        assert_file_contains_line "$CLI_ARGS_FILE" "1.0"
        assert_file_contains_line "$CLI_ARGS_FILE" "1"
        assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--info-plist"
    done
}

test_resolves_compound_build_settings() {
    local version
    for version in "0.10.0" "0.15.1"; do
        create_fixture "compound-build-settings-${version}"
        write_plist "$SRC_ROOT/Config/Info.plist" "\$(VERSION_MAJOR).\$(VERSION_MINOR)" "\$(BUILD_PREFIX)\$(BUILD_NUMBER)"
        TEST_INFOPLIST_FILE="$SRC_ROOT/Config/Info.plist"
        TEST_VERSION_MAJOR="2"
        TEST_VERSION_MINOR="10.0"
        TEST_BUILD_PREFIX="1"
        TEST_BUILD_NUMBER="54"
        TEST_CLI_VERSION="$version"

        run_upload

        [ "$STATUS" -eq 0 ] || fail "Expected compound build settings to resolve with posthog-cli $version: $OUTPUT"
        assert_file_contains_line "$CLI_ARGS_FILE" "2.10.0"
        assert_file_contains_line "$CLI_ARGS_FILE" "154"
    done
}

test_skips_cli_lookup_when_build_does_not_emit_dsyms() {
    create_fixture "dwarf-only"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="$SRC_ROOT/Config/Info.plist"
    TEST_DEBUG_INFORMATION_FORMAT="dwarf"
    rm "$HOME_DIR/.posthog/posthog-cli"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected a DWARF-only build to skip symbol upload"
    [[ "$OUTPUT" == *"Skipping dSYM upload for debug information format 'dwarf'"* ]] || fail "Expected the DWARF-only skip message"
}

test_falls_back_for_unresolved_source_plist_versions() {
    local version
    for version in "0.10.0" "0.15.1"; do
        create_fixture "fallback-${version}"
        write_plist "$SRC_ROOT/Config/Info.plist" "\$(MISSING_VERSION)" "\$(A)-\$(B)"
        TEST_INFOPLIST_FILE="$SRC_ROOT/Config/Info.plist"
        TEST_CLI_VERSION="$version"

        run_upload

        [ "$STATUS" -eq 0 ] || fail "Expected upload with fallback versions and posthog-cli $version to succeed: $OUTPUT"
        assert_file_contains_line "$CLI_ARGS_FILE" "--release-version"
        assert_file_contains_line "$CLI_ARGS_FILE" "1.0"
        assert_file_contains_line "$CLI_ARGS_FILE" "--build"
        assert_file_contains_line "$CLI_ARGS_FILE" "1"
    done
}

test_falls_back_for_malformed_source_plist() {
    create_fixture "malformed"
    printf 'not a plist' > "$SRC_ROOT/Config/Info.plist"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    TEST_CLI_VERSION="0.15.1"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected a malformed plist to use Xcode fallbacks: $OUTPUT"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--info-plist"
    assert_file_contains_line "$CLI_ARGS_FILE" "--release-version"
    assert_file_contains_line "$CLI_ARGS_FILE" "1.0"
    assert_file_contains_line "$CLI_ARGS_FILE" "--build"
    assert_file_contains_line "$CLI_ARGS_FILE" "1"
}

test_warns_on_deprecated_no_release_bind_and_uploads_bound() {
    create_fixture "no-release-bind"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    export POSTHOG_NO_RELEASE_BIND=1
    run_upload
    unset POSTHOG_NO_RELEASE_BIND

    [ "$STATUS" -eq 0 ] || fail "Expected upload to succeed, got status $STATUS: $OUTPUT"
    case "$OUTPUT" in
        *"POSTHOG_NO_RELEASE_BIND is deprecated"*) ;;
        *) fail "Expected a deprecation warning, got: $OUTPUT" ;;
    esac
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--no-release-bind"
}

test_passes_conflict_flags() {
    create_fixture "skip-on-conflict"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    export POSTHOG_SKIP_ON_CONFLICT=1
    run_upload
    unset POSTHOG_SKIP_ON_CONFLICT

    [ "$STATUS" -eq 0 ] || fail "Expected upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ARGS_FILE" "--skip-on-conflict"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--force"

    create_fixture "force"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    export POSTHOG_FORCE=1
    run_upload
    unset POSTHOG_FORCE

    [ "$STATUS" -eq 0 ] || fail "Expected upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ARGS_FILE" "--force"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--skip-on-conflict"

    create_fixture "no-conflict-flags"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--skip-on-conflict"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--force"
}

test_fails_when_both_conflict_flags_are_set() {
    create_fixture "conflicting-flags"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    export POSTHOG_SKIP_ON_CONFLICT=1
    export POSTHOG_FORCE=1
    run_upload
    unset POSTHOG_SKIP_ON_CONFLICT
    unset POSTHOG_FORCE

    [ "$STATUS" -eq 1 ] || fail "Expected both conflict flags to fail the build"
    [[ "$OUTPUT" == *"cannot both be set"* ]] || fail "Expected the mutually exclusive flags error, got: $OUTPUT"
    [ ! -f "$CLI_ARGS_FILE" ] || fail "posthog-cli must not run with conflicting flags"
}

test_requires_newer_cli_for_conflict_flags() {
    create_fixture "force-old-cli"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    TEST_CLI_VERSION="0.7.11"

    export POSTHOG_FORCE=1
    run_upload
    unset POSTHOG_FORCE

    [ "$STATUS" -eq 1 ] || fail "Expected an old posthog-cli to fail the build"
    [[ "$OUTPUT" == *"posthog-cli >= 0.7.12 required"* ]] || fail "Expected the minimum version error, got: $OUTPUT"
}

test_uploads_with_hog_when_installed() {
    create_fixture "hog"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_NAME_FILE")" = "hog" ] || fail "Expected hog to run instead of posthog-cli"
    [ "$(sed -n '1,4p' "$CLI_ARGS_FILE")" = "$(printf '%s\n' error-tracking upload "$DSYM_FOLDER/$DSYM_NAME" --kind)" ] || fail "Expected hog error-tracking upload of the dSYM folder, got: $(cat "$CLI_ARGS_FILE")"
    assert_file_contains_line "$CLI_ARGS_FILE" "dsym"
    assert_file_contains_line "$CLI_ARGS_FILE" "--info-plist"
    assert_file_contains_line "$CLI_ARGS_FILE" "$SRC_ROOT/Config/Info.plist"
    assert_file_contains_line "$CLI_ARGS_FILE" "--release-name"
    assert_file_contains_line "$CLI_ARGS_FILE" "com.example.app"
    assert_file_contains_line "$CLI_ARGS_FILE" "--release-version"
    assert_file_contains_line "$CLI_ARGS_FILE" "2.10.0"
    assert_file_contains_line "$CLI_ARGS_FILE" "--build"
    assert_file_contains_line "$CLI_ARGS_FILE" "154"
    [ "$(tail -n 2 "$CLI_ARGS_FILE")" = "$(printf '%s\n' -o text)" ] || fail "Expected hog to print text output"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--directory"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "--main-dsym"
}

test_finds_hog_in_install_dir() {
    create_fixture "hog-install-dir"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    local install_dir="${FIXTURE_DIR}/custom bin"
    install_fake_hog "${install_dir}/hog"

    run_upload HOG_INSTALL_DIR="$install_dir"

    [ "$STATUS" -eq 0 ] || fail "Expected hog from HOG_INSTALL_DIR to upload, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_NAME_FILE")" = "hog" ] || fail "Expected hog from HOG_INSTALL_DIR to run"
}

test_falls_back_to_posthog_cli_without_hog() {
    create_fixture "posthog-cli-fallback"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    run_upload POSTHOG_CLI_API_KEY="phx_fallback_key"

    [ "$STATUS" -eq 0 ] || fail "Expected the posthog-cli upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_NAME_FILE")" = "posthog-cli" ] || fail "Expected posthog-cli to run without hog"
    [ "$(sed -n '1,4p' "$CLI_ARGS_FILE")" = "$(printf '%s\n' dsym upload --directory "$DSYM_FOLDER")" ] || fail "Expected posthog-cli dsym upload, got: $(cat "$CLI_ARGS_FILE")"
    assert_file_contains_line "$CLI_ARGS_FILE" "--main-dsym"
    assert_file_contains_line "$CLI_ARGS_FILE" "$DSYM_NAME"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "-o"
    assert_output_has_line_once "$POSTHOG_CLI_DEPRECATION"
}

test_runs_hog_without_a_version_check() {
    create_fixture "hog-pre-release-version"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected hog to upload whatever version it reports, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_NAME_FILE")" = "hog" ] || fail "Expected hog ${PRE_RELEASE_HOG_VERSION} to run instead of posthog-cli"
    [ ! -f "$HOG_VERSION_MARKER" ] || fail "The script must not ask hog for its version"
    assert_output_lacks "posthog-cli is deprecated"
}

test_maps_posthog_cli_variables_to_hog() {
    create_fixture "hog-env"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog

    run_upload \
        POSTHOG_CLI_TOKEN="phx_token_key" \
        POSTHOG_CLI_ENV_ID="4242" \
        POSTHOG_CLI_HOST="https://old.example.com" \
        HOG_HOST="https://hog.example.com"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_PERSONAL_API_KEY=phx_token_key"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_PROJECT_ID=4242"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_HOST=https://hog.example.com"

    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_TOKEN HOG_PERSONAL_API_KEY)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_ENV_ID HOG_PROJECT_ID)"
    assert_output_lacks "POSTHOG_CLI_HOST is a posthog-cli variable"
    assert_output_lacks "phx_token_key"
    assert_output_lacks "4242"
}

test_keeps_the_key_out_of_xtrace() {
    create_fixture "hog-xtrace"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    TEST_BASH_XTRACE=1

    run_upload POSTHOG_CLI_API_KEY="phx_traced_key" GITHUB_ACTIONS="true"

    [ "$STATUS" -eq 0 ] || fail "Expected the traced hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_PERSONAL_API_KEY=phx_traced_key"
    [[ "$OUTPUT" == *"+ "*"/hog error-tracking upload "* ]] || fail "Expected tracing to cover the hog call, got: $OUTPUT"
    assert_output_lacks "phx_traced_key"
}

test_hints_oidc_login_in_ci_with_a_key() {
    local provider
    local ci_env
    local key_env

    for provider in "Depot CI" "GitHub Actions" "GitLab.com"; do
        case "$provider" in
            "Depot CI") ci_env=(DEPOT_JOB_URL="https://depot.dev/orgs/example/jobs/1" GITHUB_ACTIONS="true") ;;
            "GitHub Actions") ci_env=(GITHUB_ACTIONS="true") ;;
            "GitLab.com") ci_env=(GITLAB_CI="true" CI_SERVER_URL="https://gitlab.com") ;;
        esac

        for key_env in HOG_PERSONAL_API_KEY POSTHOG_CLI_API_KEY; do
            create_fixture "oidc-hint-${provider// /-}-${key_env}"
            write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
            TEST_INFOPLIST_FILE="Config/Info.plist"
            install_fake_hog

            run_upload "${ci_env[@]}" "${key_env}=phx_ci_key"

            [ "$STATUS" -eq 0 ] || fail "Expected the hog upload in $provider to succeed, got status $STATUS: $OUTPUT"
            assert_output_has_line_once "$(oidc_hint "$provider")"
            assert_output_lacks "phx_ci_key"
        done
    done
}

test_skips_oidc_hint_without_a_key_or_outside_oidc_ci() {
    local case_env
    local cases=(
        "GITHUB_ACTIONS=true"
        "HOG_PERSONAL_API_KEY=phx_ci_key"
        "HOG_PERSONAL_API_KEY=phx_ci_key GITHUB_ACTIONS=1"
        "HOG_PERSONAL_API_KEY=phx_ci_key GITLAB_CI=true CI_SERVER_URL=https://gitlab.example.com"
        "HOG_PERSONAL_API_KEY=phx_ci_key GITLAB_CI=true"
    )

    for case_env in "${cases[@]}"; do
        create_fixture "no-oidc-hint-${case_env//[^A-Za-z0-9]/-}"
        write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
        TEST_INFOPLIST_FILE="Config/Info.plist"
        install_fake_hog

        # shellcheck disable=SC2086
        run_upload $case_env

        [ "$STATUS" -eq 0 ] || fail "Expected the hog upload with '$case_env' to succeed, got status $STATUS: $OUTPUT"
        assert_output_lacks "OIDC token instead of a personal API key"
    done
}

test_names_setup_hog_only_in_github_actions() {
    create_fixture "posthog-cli-github-actions"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    run_upload GITHUB_ACTIONS="true"

    [ "$STATUS" -eq 0 ] || fail "Expected the posthog-cli upload to succeed, got status $STATUS: $OUTPUT"
    assert_output_has_line_once "${POSTHOG_CLI_DEPRECATION} ${SETUP_HOG_SENTENCE}"

    create_fixture "posthog-cli-depot-ci"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    run_upload DEPOT_JOB_URL="https://depot.dev/orgs/example/jobs/1" GITHUB_ACTIONS="true"

    [ "$STATUS" -eq 0 ] || fail "Expected the posthog-cli upload to succeed, got status $STATUS: $OUTPUT"
    assert_output_has_line_once "$POSTHOG_CLI_DEPRECATION"
    assert_output_lacks "setup-hog"

    create_fixture "posthog-cli-gitlab"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"

    run_upload GITLAB_CI="true" CI_SERVER_URL="https://gitlab.com"

    [ "$STATUS" -eq 0 ] || fail "Expected the posthog-cli upload to succeed, got status $STATUS: $OUTPUT"
    assert_output_has_line_once "$POSTHOG_CLI_DEPRECATION"
    assert_output_lacks "setup-hog"
}

test_leaves_hog_key_unset_without_a_key() {
    create_fixture "hog-no-key"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog

    run_upload POSTHOG_CLI_API_KEY="" POSTHOG_CLI_PROJECT_ID="4242"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_PROJECT_ID=4242"
    if grep -q '^HOG_PERSONAL_API_KEY=' "$CLI_ENV_FILE"; then
        fail "HOG_PERSONAL_API_KEY must stay unset so hog can log in with OIDC"
    fi
}

test_fills_unset_release_fields_from_main_dsym_plist_for_hog() {
    create_fixture "hog-dsym-plist"
    TEST_INFOPLIST_FILE=""
    local dsym_plist="${DSYM_FOLDER}/${DSYM_NAME}/Contents/Info.plist"
    write_plist "$dsym_plist" "3.0.0" "77" "com.example.dsym"
    install_fake_hog

    run_upload PRODUCT_BUNDLE_IDENTIFIER="" MARKETING_VERSION="" CURRENT_PROJECT_VERSION=""

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(sed -n '/^--release-name$/{n;p;}' "$CLI_ARGS_FILE")" = "com.example.dsym" ] || fail "Expected the release name from the dSYM plist, got: $(cat "$CLI_ARGS_FILE")"
    [ "$(sed -n '/^--release-version$/{n;p;}' "$CLI_ARGS_FILE")" = "3.0.0" ] || fail "Expected the version from the dSYM plist, got: $(cat "$CLI_ARGS_FILE")"
    [ "$(sed -n '/^--build$/{n;p;}' "$CLI_ARGS_FILE")" = "77" ] || fail "Expected the build from the dSYM plist, got: $(cat "$CLI_ARGS_FILE")"

    create_fixture "hog-dsym-plist-per-field"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" ""
    TEST_INFOPLIST_FILE="Config/Info.plist"
    dsym_plist="${DSYM_FOLDER}/${DSYM_NAME}/Contents/Info.plist"
    write_plist "$dsym_plist" "3.0.0" "77"
    install_fake_hog

    run_upload CURRENT_PROJECT_VERSION=""

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ARGS_FILE" "$SRC_ROOT/Config/Info.plist"
    [ "$(sed -n '/^--release-version$/{n;p;}' "$CLI_ARGS_FILE")" = "2.10.0" ] || fail "Expected the source plist version to win over the dSYM, got: $(cat "$CLI_ARGS_FILE")"
    [ "$(sed -n '/^--build$/{n;p;}' "$CLI_ARGS_FILE")" = "77" ] || fail "Expected the build the source plist lacks from the dSYM plist, got: $(cat "$CLI_ARGS_FILE")"
}

# Moves the fixture's app dSYM to $1 and writes the release fields 3.0.0 and 77 in its Info.plist,
# next to a framework dSYM with other fields that sorts first.
move_app_dsym_beside_a_framework() {
    local destination="$1"

    write_plist "${DSYM_FOLDER}/${DSYM_NAME}/Contents/Info.plist" "3.0.0" "77" "com.example.app"
    mkdir -p "$(dirname "$destination")" "$DSYM_FOLDER/AFoo.framework.dSYM/Contents"
    write_plist "$DSYM_FOLDER/AFoo.framework.dSYM/Contents/Info.plist" "0.1.0" "1" "com.dep.foo"
    mv "${DSYM_FOLDER}/${DSYM_NAME}" "$destination"
}

assert_release_from_app_dsym() {
    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(sed -n '/^--release-name$/{n;p;}' "$CLI_ARGS_FILE")" = "com.example.app" ] || fail "Expected the release name from the app dSYM, got: $(cat "$CLI_ARGS_FILE")"
    [ "$(sed -n '/^--release-version$/{n;p;}' "$CLI_ARGS_FILE")" = "3.0.0" ] || fail "Expected the version from the app dSYM, got: $(cat "$CLI_ARGS_FILE")"
    [ "$(sed -n '/^--build$/{n;p;}' "$CLI_ARGS_FILE")" = "77" ] || fail "Expected the build from the app dSYM, got: $(cat "$CLI_ARGS_FILE")"
}

test_finds_a_symlinked_or_nested_main_dsym() {
    create_fixture "hog-symlinked-main-dsym"
    TEST_INFOPLIST_FILE=""
    install_fake_hog
    move_app_dsym_beside_a_framework "${FIXTURE_DIR}/elsewhere/${DSYM_NAME}"
    ln -s "${FIXTURE_DIR}/elsewhere/${DSYM_NAME}" "${DSYM_FOLDER}/${DSYM_NAME}"

    run_upload DWARF_DSYM_FILE_NAME="" PRODUCT_BUNDLE_IDENTIFIER="" MARKETING_VERSION="" CURRENT_PROJECT_VERSION=""

    assert_release_from_app_dsym
    assert_file_contains_line "$CLI_ARGS_FILE" "${DSYM_FOLDER}/${DSYM_NAME}"

    create_fixture "hog-nested-main-dsym"
    TEST_INFOPLIST_FILE=""
    install_fake_hog
    move_app_dsym_beside_a_framework "${DSYM_FOLDER}/nested/${DSYM_NAME}"

    run_upload EXECUTABLE_NAME="" PRODUCT_BUNDLE_IDENTIFIER="" MARKETING_VERSION="" CURRENT_PROJECT_VERSION=""

    assert_release_from_app_dsym
}

test_uploads_a_folder_that_holds_only_symlinked_dsyms() {
    create_fixture "symlinked-dsyms-only"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    mkdir -p "${FIXTURE_DIR}/elsewhere"
    mv "${DSYM_FOLDER}/${DSYM_NAME}" "${FIXTURE_DIR}/elsewhere/${DSYM_NAME}"
    ln -s "${FIXTURE_DIR}/elsewhere/${DSYM_NAME}" "${DSYM_FOLDER}/${DSYM_NAME}"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the upload to succeed, got status $STATUS: $OUTPUT"
    [ -f "$CLI_ARGS_FILE" ] || fail "Expected posthog-cli to upload a symlinked dSYM, got: $OUTPUT"
}

test_passes_only_dsym_bundles_to_hog() {
    create_fixture "hog-bundles-only"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    mkdir -p "$DSYM_FOLDER/Example Kit.framework.dSYM/Contents" "$DSYM_FOLDER/ExampleApp.app" "$DSYM_FOLDER/Tools"
    printf 'executable' > "$DSYM_FOLDER/ExampleApp.app/ExampleApp"
    printf 'mach-o' > "$DSYM_FOLDER/Tools/helper"
    install_fake_hog

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(sed -n '3,/^--kind$/p' "$CLI_ARGS_FILE")" = "$(printf '%s\n' "$DSYM_FOLDER/Example Kit.framework.dSYM" "$DSYM_FOLDER/$DSYM_NAME" --kind)" ] || fail "Expected hog to get only the dSYM bundles, got: $(cat "$CLI_ARGS_FILE")"
    assert_file_does_not_contain_line "$CLI_ARGS_FILE" "$DSYM_FOLDER"
}

test_translates_legacy_names_in_the_mapped_dotenv_file() {
    create_fixture "hog-legacy-dotenv"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    local dotenv="${FIXTURE_DIR}/posthog.env"
    local temp_dir="${FIXTURE_DIR}/tmp"
    mkdir -p "$temp_dir"
    printf '# PostHog\nPOSTHOG_CLI_TOKEN=phx_token_from_file\n  POSTHOG_CLI_API_KEY = "phx_key_from_file"\nPOSTHOG_CLI_ENV_ID=4242\nPOSTHOG_CLI_HOST=https://file.example.com' > "$dotenv"

    run_upload POSTHOG_CLI_DOTENV_FILE="$dotenv" TMPDIR="$temp_dir"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_DOTENV_FILE" "POSTHOG_CLI_TOKEN=phx_token_from_file"
    assert_file_contains_line "$CLI_DOTENV_FILE" 'HOG_PERSONAL_API_KEY= "phx_key_from_file"'
    assert_file_contains_line "$CLI_DOTENV_FILE" "HOG_PROJECT_ID=4242"
    assert_file_contains_line "$CLI_DOTENV_FILE" "HOG_HOST=https://file.example.com"
    [ "$(grep -c '^HOG_PERSONAL_API_KEY=' "$CLI_DOTENV_FILE")" = "1" ] || fail "Expected one key in the dotenv file hog read"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_DOTENV_FILE HOG_DOTENV_FILE)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_API_KEY HOG_PERSONAL_API_KEY)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_ENV_ID HOG_PROJECT_ID)"
    assert_output_lacks "phx_key_from_file"
    [ -z "$(ls -A "$temp_dir")" ] || fail "Expected the translated dotenv copy to be removed"
    [ "$(cat "$dotenv")" = "$(printf '# PostHog\nPOSTHOG_CLI_TOKEN=phx_token_from_file\n  POSTHOG_CLI_API_KEY = "phx_key_from_file"\nPOSTHOG_CLI_ENV_ID=4242\nPOSTHOG_CLI_HOST=https://file.example.com')" ] || fail "The original dotenv file must not change"

    create_fixture "hog-legacy-dotenv-hog-names"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    dotenv="${FIXTURE_DIR}/posthog.env"
    printf 'HOG_PERSONAL_API_KEY=phx_hog_key\nPOSTHOG_CLI_API_KEY=phx_legacy_key\nPOSTHOG_CLI_PROJECT_ID=7\n' > "$dotenv"

    run_upload POSTHOG_CLI_DOTENV_FILE="$dotenv"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(grep '^HOG_PERSONAL_API_KEY=' "$CLI_DOTENV_FILE")" = "HOG_PERSONAL_API_KEY=phx_hog_key" ] || fail "Expected the file's own HOG_ key to stay the only one"
    assert_file_contains_line "$CLI_DOTENV_FILE" "HOG_PROJECT_ID=7"

    create_fixture "hog-own-dotenv"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    dotenv="${FIXTURE_DIR}/hog.env"
    printf 'POSTHOG_CLI_API_KEY=phx_legacy_key\n' > "$dotenv"

    run_upload HOG_DOTENV_FILE="$dotenv"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_DOTENV_FILE=$dotenv"
    assert_file_does_not_contain_line "$CLI_DOTENV_FILE" "HOG_PERSONAL_API_KEY=phx_legacy_key"
}

test_treats_empty_hog_entries_in_the_dotenv_file_as_unset() {
    create_fixture "hog-legacy-dotenv-empty-hog-names"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    local dotenv="${FIXTURE_DIR}/posthog.env"
    printf 'HOG_PERSONAL_API_KEY=\nHOG_PROJECT_ID=""\nHOG_HOST= \x27  \x27 \nPOSTHOG_CLI_API_KEY=phx_legacy_key\nPOSTHOG_CLI_PROJECT_ID=42\nPOSTHOG_CLI_HOST=https://legacy.example.com\n' > "$dotenv"

    run_upload POSTHOG_CLI_DOTENV_FILE="$dotenv"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(grep '^HOG_PERSONAL_API_KEY=' "$CLI_DOTENV_FILE" | tail -n1)" = "HOG_PERSONAL_API_KEY=phx_legacy_key" ] || fail "Expected the legacy key after the empty HOG_ entry, got: $(cat "$CLI_DOTENV_FILE")"
    [ "$(grep '^HOG_PROJECT_ID=' "$CLI_DOTENV_FILE" | tail -n1)" = "HOG_PROJECT_ID=42" ] || fail "Expected the legacy project after the quoted empty HOG_ entry"
    [ "$(grep '^HOG_HOST=' "$CLI_DOTENV_FILE" | tail -n1)" = "HOG_HOST=https://legacy.example.com" ] || fail "Expected the legacy host after the blank HOG_ entry"
}

test_copies_the_dotenv_file_only_when_it_needs_translating() {
    create_fixture "hog-legacy-dotenv-complete"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    local dotenv="${FIXTURE_DIR}/posthog.env"
    local temp_dir="${FIXTURE_DIR}/tmp"
    mkdir -p "$temp_dir"
    printf 'HOG_PERSONAL_API_KEY=phx_hog_key\nHOG_PROJECT_ID=7\nHOG_HOST=https://hog.example.com\nPOSTHOG_CLI_API_KEY=phx_legacy_key\nPOSTHOG_CLI_PROJECT_ID=8\n' > "$dotenv"

    run_upload POSTHOG_CLI_DOTENV_FILE="$dotenv" TMPDIR="$temp_dir"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_DOTENV_FILE=$dotenv"
    assert_output_lacks "POSTHOG_CLI_API_KEY is a posthog-cli variable"
    [ -z "$(ls -A "$temp_dir")" ] || fail "Expected no temporary files to remain"
}

test_cleans_up_when_interrupted() {
    create_fixture "hog-interrupted"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    local dotenv="${FIXTURE_DIR}/posthog.env"
    local temp_dir="${FIXTURE_DIR}/tmp"
    mkdir -p "$temp_dir"
    printf 'POSTHOG_CLI_API_KEY=phx_legacy_key\nPOSTHOG_CLI_PROJECT_ID=8\n' > "$dotenv"

    run_upload POSTHOG_CLI_DOTENV_FILE="$dotenv" TMPDIR="$temp_dir" TEST_HOG_INTERRUPT=1

    [ "$STATUS" -eq 130 ] || fail "Expected an interrupted upload to exit with 130, got status $STATUS: $OUTPUT"
    [ -s "$CLI_DOTENV_FILE" ] || fail "Expected hog to read the translated copy before the interrupt"
    [ -z "$(ls -A "$temp_dir")" ] || fail "Expected the translated copy to be removed after an interrupt"
}

test_uploads_with_hog_under_bin_sh() {
    create_fixture "hog-bin-sh"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    mkdir -p "$DSYM_FOLDER/Example Kit.framework.dSYM"
    local dotenv="${FIXTURE_DIR}/posthog.env"
    printf 'POSTHOG_CLI_API_KEY=phx_legacy_key\nPOSTHOG_CLI_PROJECT_ID=8\n' > "$dotenv"

    TEST_SHELL=/bin/sh run_upload POSTHOG_CLI_DOTENV_FILE="$dotenv" POSTHOG_CLI_HOST="https://old.example.com" GITHUB_ACTIONS="true"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload under /bin/sh to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_NAME_FILE")" = "hog" ] || fail "Expected hog to run under /bin/sh"
    assert_file_contains_line "$CLI_ARGS_FILE" "$DSYM_FOLDER/Example Kit.framework.dSYM"
    assert_file_contains_line "$CLI_ARGS_FILE" "$DSYM_FOLDER/$DSYM_NAME"
    assert_file_contains_line "$CLI_DOTENV_FILE" "HOG_PERSONAL_API_KEY=phx_legacy_key"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_HOST=https://old.example.com"
}

test_prefers_hog_on_path_over_the_install_script_location() {
    create_fixture "hog-on-path"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    install_fake_hog "$FAKE_BIN/hog"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_PATH_FILE")" = "$FAKE_BIN/hog" ] || fail "Expected hog on PATH to win over ~/.local/bin/hog, got: $(cat "$CLI_PATH_FILE")"
}

# Succeeds when a hog outside the fixture is reachable from the folders the script adds to PATH,
# where a test that needs no hog would find it.
machine_has_hog() {
    local dir
    local npm_prefix

    for dir in /usr/local/bin /opt/homebrew/bin /opt/homebrew/Cellar/nvm/*/versions/node/*/bin; do
        [ -x "$dir/hog" ] && return 0
    done
    npm_prefix=$(PATH="/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" npm prefix -g 2>/dev/null) || return 1
    [ -n "$npm_prefix" ] && [ -x "$npm_prefix/bin/hog" ]
}

# Installs a fake CLI named $1 in an older nvm Node version's bin folder in the fixture home.
install_nvm_cli() {
    local path="${HOME_DIR}/.nvm/versions/node/v20.0.0/bin/$1"

    if [ "$1" = "hog" ]; then
        install_fake_hog "$path"
    else
        mkdir -p "$(dirname "$path")"
        cp "$HOME_DIR/.posthog/posthog-cli" "$path"
    fi
}

test_prefers_the_callers_cli_over_nvm() {
    create_fixture "hog-on-path-over-nvm"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog "$FAKE_BIN/hog"
    install_nvm_cli hog

    TEST_DEFAULT_SEARCH_PATH=1 run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_PATH_FILE")" = "$FAKE_BIN/hog" ] || fail "Expected hog on the caller's PATH to win over nvm, got: $(cat "$CLI_PATH_FILE")"

    create_fixture "hog-in-local-bin-over-nvm"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    install_nvm_cli hog

    TEST_DEFAULT_SEARCH_PATH=1 run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_PATH_FILE")" = "$HOG_PATH" ] || fail "Expected ~/.local/bin/hog to win over nvm, got: $(cat "$CLI_PATH_FILE")"

    if machine_has_hog; then
        echo "note: skipping the posthog-cli over nvm cases, because this machine has hog installed"
        return
    fi

    create_fixture "posthog-cli-home-over-nvm"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_nvm_cli posthog-cli

    TEST_DEFAULT_SEARCH_PATH=1 run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the posthog-cli upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_PATH_FILE")" = "$HOME_DIR/.posthog/posthog-cli" ] || fail "Expected ~/.posthog/posthog-cli to win over nvm, got: $(cat "$CLI_PATH_FILE")"

    create_fixture "posthog-cli-on-path-over-nvm"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_nvm_cli posthog-cli
    mv "$HOME_DIR/.posthog/posthog-cli" "$FAKE_BIN/posthog-cli"

    TEST_DEFAULT_SEARCH_PATH=1 run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the posthog-cli upload to succeed, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_PATH_FILE")" = "$FAKE_BIN/posthog-cli" ] || fail "Expected posthog-cli on the caller's PATH to win over nvm, got: $(cat "$CLI_PATH_FILE")"
}

test_finds_posthog_cli_in_install_dir() {
    create_fixture "posthog-cli-install-dir"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    local install_dir="${FIXTURE_DIR}/custom cli"
    mkdir -p "$install_dir"
    mv "$HOME_DIR/.posthog/posthog-cli" "$install_dir/posthog-cli"

    run_upload POSTHOG_CLI_INSTALL_DIR="$install_dir"

    [ "$STATUS" -eq 0 ] || fail "Expected posthog-cli from POSTHOG_CLI_INSTALL_DIR to upload, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_PATH_FILE")" = "$install_dir/posthog-cli" ] || fail "Expected posthog-cli from POSTHOG_CLI_INSTALL_DIR to run"
}

test_maps_every_posthog_cli_variable_to_hog() {
    create_fixture "hog-env-all"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    local hog_home="${FIXTURE_DIR}/hog home"

    run_upload \
        POSTHOG_CLI_API_KEY="phx_api_key" \
        POSTHOG_CLI_TOKEN="phx_token_key" \
        POSTHOG_CLI_PROJECT_ID="11" \
        POSTHOG_CLI_ENV_ID="22" \
        POSTHOG_CLI_HOST="https://old.example.com" \
        POSTHOG_CLI_DRY_RUN="1" \
        POSTHOG_CLIENT_RATE_LIMIT="5" \
        POSTHOG_CLI_SOURCEMAP_UPLOAD_CONCURRENCY="3" \
        POSTHOG_HOME="$hog_home"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_PERSONAL_API_KEY=phx_api_key"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_PROJECT_ID=11"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_HOST=https://old.example.com"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_DRY_RUN=1"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_RATE_LIMIT=5"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_UPLOAD_CONCURRENCY=3"
    assert_file_contains_line "$CLI_ENV_FILE" "HOG_HOME=$hog_home"

    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_API_KEY HOG_PERSONAL_API_KEY)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_PROJECT_ID HOG_PROJECT_ID)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_HOST HOG_HOST)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_DRY_RUN HOG_DRY_RUN)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLIENT_RATE_LIMIT HOG_RATE_LIMIT)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_CLI_SOURCEMAP_UPLOAD_CONCURRENCY HOG_UPLOAD_CONCURRENCY)"
    assert_output_has_line_once "$(legacy_variable_warning POSTHOG_HOME HOG_HOME)"
    assert_output_lacks "POSTHOG_CLI_TOKEN is a posthog-cli variable"
    assert_output_lacks "POSTHOG_CLI_ENV_ID is a posthog-cli variable"
}

test_leaves_release_mode_unmapped_for_dsyms() {
    create_fixture "hog-release-mode"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog

    run_upload POSTHOG_RELEASE_MODE="symbol-set"

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    if grep -q '^HOG_RELEASE_MODE=' "$CLI_ENV_FILE"; then
        fail "POSTHOG_RELEASE_MODE must not reach hog for a dSYM upload"
    fi
    assert_output_lacks "POSTHOG_RELEASE_MODE"
}

test_explains_login_when_hog_needs_a_person() {
    create_fixture "hog-needs-login"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    TEST_HOG_EXIT="$HOG_EXIT_NEEDS_PERSON"

    run_upload

    [ "$STATUS" -eq 1 ] || fail "Expected a hog that needs a login to fail the build, got status $STATUS"
    [[ "$OUTPUT" == *"hog auth migrate"* ]] || fail "Expected the login hint, got: $OUTPUT"
}

bash -n "$UPLOAD_SCRIPT"
/bin/sh -n "$UPLOAD_SCRIPT"
test_waits_for_current_dsym_and_uses_source_plist_versions
test_uses_info_plist_with_supported_cli_versions
test_waits_until_matching_dsym_is_closed_for_writing
test_fails_when_dsym_never_matches
test_checks_for_cli_before_waiting_for_dsym
test_resolves_custom_build_setting_references
test_falls_back_for_preprocessed_plist_values
test_resolves_compound_build_settings
test_skips_cli_lookup_when_build_does_not_emit_dsyms
test_falls_back_for_unresolved_source_plist_versions
test_falls_back_for_malformed_source_plist
test_warns_on_deprecated_no_release_bind_and_uploads_bound
test_passes_conflict_flags
test_fails_when_both_conflict_flags_are_set
test_requires_newer_cli_for_conflict_flags
test_uploads_with_hog_when_installed
test_finds_hog_in_install_dir
test_falls_back_to_posthog_cli_without_hog
test_runs_hog_without_a_version_check
test_maps_posthog_cli_variables_to_hog
test_keeps_the_key_out_of_xtrace
test_hints_oidc_login_in_ci_with_a_key
test_skips_oidc_hint_without_a_key_or_outside_oidc_ci
test_names_setup_hog_only_in_github_actions
test_leaves_hog_key_unset_without_a_key
test_fills_unset_release_fields_from_main_dsym_plist_for_hog
test_finds_a_symlinked_or_nested_main_dsym
test_uploads_a_folder_that_holds_only_symlinked_dsyms
test_passes_only_dsym_bundles_to_hog
test_translates_legacy_names_in_the_mapped_dotenv_file
test_treats_empty_hog_entries_in_the_dotenv_file_as_unset
test_copies_the_dotenv_file_only_when_it_needs_translating
test_cleans_up_when_interrupted
test_uploads_with_hog_under_bin_sh
test_prefers_hog_on_path_over_the_install_script_location
test_prefers_the_callers_cli_over_nvm
test_finds_posthog_cli_in_install_dir
test_maps_every_posthog_cli_variable_to_hog
test_leaves_release_mode_unmapped_for_dsyms
test_explains_login_when_hog_needs_a_person

echo "upload-symbols tests passed"
