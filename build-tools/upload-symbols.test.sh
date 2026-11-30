#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
UPLOAD_SCRIPT="${ROOT_DIR}/build-tools/upload-symbols.sh"
TEMP_DIR=$(mktemp -d)
trap 'rm -rf "$TEMP_DIR"' EXIT

SUPPORTED_HOG_VERSION="1.0.0"
OLD_HOG_VERSION="0.3.0"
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
    HOG_PATH="${HOME_DIR}/.local/bin/hog"
    DWARFDUMP_ATTEMPTS="${FIXTURE_DIR}/dwarfdump-attempts"
    LSOF_ATTEMPTS="${FIXTURE_DIR}/lsof-attempts"
    XCRUN_MARKER="${FIXTURE_DIR}/xcrun-ran"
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
    TEST_HOG_VERSION="$SUPPORTED_HOG_VERSION"
    TEST_HOG_EXIT="$HOG_EXIT_SUCCESS"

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
install_fake_hog() {
    local path="${1:-$HOG_PATH}"
    mkdir -p "$(dirname "$path")"
    cat > "$path" <<'EOF'
#!/bin/sh
if [ "$1" = "--version" ]; then
    echo "$TEST_HOG_VERSION"
    exit 0
fi
printf 'hog' > "$TEST_CLI_NAME_FILE"
printf '%s\n' "$@" > "$TEST_CLI_ARGS_FILE"
env | grep '^HOG_' | sort > "$TEST_CLI_ENV_FILE"
exit "$TEST_HOG_EXIT"
EOF
    chmod +x "$path"
}

write_plist() {
    local path="$1"
    local release_version="$2"
    local build_version="$3"
    cat > "$path" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleShortVersionString</key>
    <string>${release_version}</string>
    <key>CFBundleVersion</key>
    <string>${build_version}</string>
</dict>
</plist>
EOF
}

# Extra NAME=value arguments are passed to the script's environment.
run_upload() {
    set +e
    OUTPUT=$(env \
        -u HOG_PERSONAL_API_KEY -u HOG_PROJECT_ID -u HOG_HOST -u HOG_INSTALL_DIR -u HOG_DRY_RUN \
        -u POSTHOG_CLI_API_KEY -u POSTHOG_CLI_TOKEN -u POSTHOG_CLI_PROJECT_ID -u POSTHOG_CLI_ENV_ID \
        -u POSTHOG_CLI_HOST -u POSTHOG_CLI_INSTALL_DIR -u POSTHOG_CLI_DRY_RUN \
        HOME="$HOME_DIR" \
        POSTHOG_CLI_SEARCH_PATH="" \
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
        TEST_HOG_VERSION="$TEST_HOG_VERSION" \
        TEST_HOG_EXIT="$TEST_HOG_EXIT" \
        "$@" \
        bash "$UPLOAD_SCRIPT" 2>&1)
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
    [ "$(sed -n '1,4p' "$CLI_ARGS_FILE")" = "$(printf '%s\n' error-tracking upload "$DSYM_FOLDER" --kind)" ] || fail "Expected hog error-tracking upload of the dSYM folder, got: $(cat "$CLI_ARGS_FILE")"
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
    [[ "$OUTPUT" == *"warning: posthog-cli is deprecated and has been replaced by hog"*"posthog.com/docs/cli/migrating"* ]] || fail "Expected the posthog-cli deprecation warning, got: $OUTPUT"
}

test_falls_back_to_posthog_cli_when_hog_is_old() {
    create_fixture "old-hog-with-posthog-cli"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    install_fake_hog
    TEST_HOG_VERSION="$OLD_HOG_VERSION"

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected an old hog with posthog-cli to upload with posthog-cli, got status $STATUS: $OUTPUT"
    [ "$(cat "$CLI_NAME_FILE")" = "posthog-cli" ] || fail "Expected posthog-cli to run instead of an old hog"
    [[ "$OUTPUT" == *"hog ${OLD_HOG_VERSION} at ${HOG_PATH} is older than ${SUPPORTED_HOG_VERSION}"*"hog upgrade"* ]] || fail "Expected the old hog note, got: $OUTPUT"
}

test_fails_when_hog_is_old_without_posthog_cli() {
    create_fixture "old-hog-alone"
    write_plist "$SRC_ROOT/Config/Info.plist" "2.10.0" "154"
    TEST_INFOPLIST_FILE="Config/Info.plist"
    rm "$HOME_DIR/.posthog/posthog-cli"
    install_fake_hog
    TEST_HOG_VERSION="$OLD_HOG_VERSION"

    run_upload

    [ "$STATUS" -eq 1 ] || fail "Expected an old hog without posthog-cli to fail the build"
    [[ "$OUTPUT" == *"hog >= ${SUPPORTED_HOG_VERSION} required (found ${OLD_HOG_VERSION}"*"Upgrade: hog upgrade"* ]] || fail "Expected the minimum hog version error, got: $OUTPUT"
    [ ! -f "$CLI_ARGS_FILE" ] || fail "An old hog must not upload"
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

test_passes_main_dsym_info_plist_to_hog_without_source_plist() {
    create_fixture "hog-dsym-plist"
    TEST_INFOPLIST_FILE=""
    local dsym_plist="${DSYM_FOLDER}/${DSYM_NAME}/Contents/Info.plist"
    write_plist "$dsym_plist" "3.0.0" "77"
    install_fake_hog

    run_upload

    [ "$STATUS" -eq 0 ] || fail "Expected the hog upload to succeed, got status $STATUS: $OUTPUT"
    assert_file_contains_line "$CLI_ARGS_FILE" "--info-plist"
    assert_file_contains_line "$CLI_ARGS_FILE" "$dsym_plist"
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
test_falls_back_to_posthog_cli_when_hog_is_old
test_fails_when_hog_is_old_without_posthog_cli
test_maps_posthog_cli_variables_to_hog
test_leaves_hog_key_unset_without_a_key
test_passes_main_dsym_info_plist_to_hog_without_source_plist
test_explains_login_when_hog_needs_a_person

echo "upload-symbols tests passed"
