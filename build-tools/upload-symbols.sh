#!/bin/bash
#
# PostHog Debug Symbols Upload Script
# https://posthog.com/docs/error-tracking/upload-source-maps/ios
#
# Xcode Build Phase Setup:
#   SPM:        "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/posthog-ios/build-tools/upload-symbols.sh"
#
#
# Usage Examples:
#   Basic:          "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/posthog-ios/build-tools/upload-symbols.sh"
#   With source:    POSTHOG_INCLUDE_SOURCE=1 "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/posthog-ios/build-tools/upload-symbols.sh"
#   Skip conflicts: POSTHOG_SKIP_ON_CONFLICT=1 "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/posthog-ios/build-tools/upload-symbols.sh"
#   Overwrite:      POSTHOG_FORCE=1 "${BUILD_DIR%/Build/*}/SourcePackages/checkouts/posthog-ios/build-tools/upload-symbols.sh"
#
# Build Settings (required):
#   DEBUG_INFORMATION_FORMAT = DWARF with dSYM File
#   ENABLE_USER_SCRIPT_SANDBOXING = NO (script traverses dSYM bundles)
#
# PostHog CLI:
#   The script uploads with hog, PostHog's CLI. Install it with one of:
#     brew install posthog/tap/hog
#     npm install -g hog
#     curl -fsSL https://releases.posthog.com/hog/install.sh | sh
#   Log in once with `hog auth login`, or `hog auth migrate` when posthog-cli was logged in on this
#   machine. CI can set HOG_PERSONAL_API_KEY and HOG_PROJECT_ID instead.
#   When hog is not installed, the script uploads with posthog-cli as before.
#   Moving from posthog-cli: https://posthog.com/docs/cli/migrating
#
# Environment Variables (optional):
#   HOG_INSTALL_DIR - Custom directory containing the hog binary
#   POSTHOG_CLI_INSTALL_DIR - Custom directory containing the posthog-cli binary, used when hog is
#                             not installed
#   POSTHOG_CLI_* - posthog-cli variables, such as POSTHOG_CLI_API_KEY and POSTHOG_CLI_PROJECT_ID.
#                   hog reads them when its own HOG_* variable is not set, with a warning to rename
#                   them.
#   POSTHOG_INCLUDE_SOURCE - Set to "1" to include source files in dSYM upload
#   POSTHOG_SKIP_ON_CONFLICT - Set to "1" to skip symbol sets that already exist
#                              with different content instead of failing the build
#   POSTHOG_FORCE - Set to "1" to overwrite a symbol set that already exists with
#                   different content instead of failing the build. Cannot be combined
#                   with POSTHOG_SKIP_ON_CONFLICT. POSTHOG_INCLUDE_SOURCE already
#                   overwrites unless POSTHOG_SKIP_ON_CONFLICT is set.
#   POSTHOG_DSYM_TIMEOUT - Seconds to wait for the current app dSYM before failing (default: 60)
#   POSTHOG_NO_RELEASE_BIND - Deprecated and ignored. dSYMs always upload bound to the release
#                              this build creates. The script warns when the variable is set.
#

# Skip non-Release builds.
# This avoids network-bound work and potential auth/connectivity failures
# during local development builds.
# When CONFIGURATION is unset (e.g., manual/CI invocation outside Xcode), proceed with upload.
if [ -n "${CONFIGURATION}" ] && [ "${CONFIGURATION}" != "Release" ]; then
    echo "info: Skipping dSYM upload for configuration '${CONFIGURATION}' (not Release)."
    exit 0
fi

# The unbind behavior is removed, but a phase written for it may still export the variable.
if [ -n "${POSTHOG_NO_RELEASE_BIND:-}" ]; then
    echo "warning: POSTHOG_NO_RELEASE_BIND is deprecated and ignored. dSYMs upload bound to the release this build creates. Remove the variable."
fi

# The CLI rejects --skip-on-conflict together with --force. Fail here, before the dSYM readiness
# wait, so the build error names the variables instead of a CLI parse error.
if [ "${POSTHOG_SKIP_ON_CONFLICT}" = "1" ] && [ "${POSTHOG_FORCE}" = "1" ]; then
    echo "error: POSTHOG_SKIP_ON_CONFLICT and POSTHOG_FORCE cannot both be set. The upload accepts only one of --skip-on-conflict and --force."
    exit 1
fi

# Validate the path before looking for the CLI.
if [ -z "${DWARF_DSYM_FOLDER_PATH}" ]; then
    echo "warning: DWARF_DSYM_FOLDER_PATH not set"
    exit 0
fi

# A configured Xcode build that only emits DWARF has no dSYM to upload. Keep this check before CLI
# discovery so builds without symbols do not require a CLI.
if [ -n "${DEBUG_INFORMATION_FORMAT:-}" ] && [ "${DEBUG_INFORMATION_FORMAT}" != "dwarf-with-dsym" ]; then
    echo "info: Skipping dSYM upload for debug information format '${DEBUG_INFORMATION_FORMAT}'."
    exit 0
fi

MIGRATION_GUIDE_URL="https://posthog.com/docs/cli/migrating"
# hog exits with this code when a person has to act, such as logging in.
HOG_EXIT_NEEDS_PERSON=3

# Xcode runs build phases without the user's shell profile and with a minimal PATH. npm installs both
# CLIs as Node scripts, so node has to be on PATH as well as the CLI. These folders go after the
# caller's PATH, and nvm's last, so a CLI the caller pins, such as with PostHog/setup-hog, or one in
# ~/.local/bin or ~/.posthog wins over an older one an nvm Node version still holds.
# POSTHOG_CLI_SEARCH_PATH replaces the folders outside HOME, so the tests, which set HOME to a fixture,
# never reach the CLIs installed on the machine.
NVM_DIRS=("$HOME/.nvm/versions/node"/*/bin)
if [ -n "${POSTHOG_CLI_SEARCH_PATH+set}" ]; then
    SYSTEM_PATH="$POSTHOG_CLI_SEARCH_PATH"
else
    SYSTEM_PATH="/usr/local/bin:/opt/homebrew/bin"
    NVM_DIRS+=(/opt/homebrew/Cellar/nvm/*/versions/node/*/bin)
fi
NVM_PATH=""
for dir in "${NVM_DIRS[@]}"; do
    [ -d "$dir" ] && NVM_PATH="$dir${NVM_PATH:+:$NVM_PATH}"
done
export PATH="${PATH}${SYSTEM_PATH:+:$SYSTEM_PATH}:$HOME/.local/bin:$HOME/.cargo/bin:$HOME/.posthog${NVM_PATH:+:$NVM_PATH}"

# Prints the path of the CLI named $1. Looks in the folder $2 when it is set, then on PATH, at $3, and
# in npm's global and project folders. PATH comes before $3 so a CLI a CI job pins there, such as with
# PostHog/setup-hog, wins over an older install, and a Homebrew install never starts npm.
find_cli() {
    local name="$1"
    local install_dir="$2"
    local well_known="$3"
    local on_path
    local npm_global_prefix
    local npm_local_root

    if [ -n "$install_dir" ] && [ -f "$install_dir/$name" ] && [ -x "$install_dir/$name" ]; then
        printf '%s' "$install_dir/$name"
        return
    fi
    on_path=$(command -v "$name" 2>/dev/null)
    if [ -n "$on_path" ]; then
        printf '%s' "$on_path"
        return
    fi
    if [ -f "$well_known" ] && [ -x "$well_known" ]; then
        printf '%s' "$well_known"
        return
    fi
    npm_global_prefix=$(npm prefix -g 2>/dev/null)
    if [ -n "$npm_global_prefix" ] && [ -f "$npm_global_prefix/bin/$name" ] && [ -x "$npm_global_prefix/bin/$name" ]; then
        printf '%s' "$npm_global_prefix/bin/$name"
        return
    fi
    npm_local_root=$(npm root 2>/dev/null)
    if [ -n "$npm_local_root" ] && [ -f "$npm_local_root/.bin/$name" ] && [ -x "$npm_local_root/.bin/$name" ]; then
        printf '%s' "$npm_local_root/.bin/$name"
    fi
}

# Succeeds when version $2 is version $1 or newer.
version_at_least() {
    local lowest
    lowest=$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -n1)
    [ "$lowest" = "$1" ]
}

cli_version() {
    "$1" --version 2>/dev/null | grep -oE '[0-9]+(\.[0-9]+)+' | head -n1
}

# Prints the CI this build runs in when hog can log in there with the job's OIDC token. The checks
# and their order match hog's, which treats a Depot CI job that also sets GITHUB_ACTIONS as Depot CI.
oidc_ci_provider() {
    if [ -n "${DEPOT_JOB_URL:-}" ]; then
        printf 'Depot CI'
    elif [ "${GITHUB_ACTIONS:-}" = "true" ]; then
        printf 'GitHub Actions'
    elif [ "${GITLAB_CI:-}" = "true" ] && [ "${CI_SERVER_URL:-}" = "https://gitlab.com" ]; then
        printf 'GitLab.com'
    fi
}
OIDC_CI_PROVIDER=$(oidc_ci_provider)

# Prefer hog, and fall back to posthog-cli so a build phase that uploads with posthog-cli today keeps
# uploading. The install script puts hog in ~/.local/bin by default.
PH_CLI_KIND="hog"
PH_CLI_PATH=$(find_cli hog "${HOG_INSTALL_DIR:-}" "$HOME/.local/bin/hog")
if [ -z "$PH_CLI_PATH" ]; then
    PH_CLI_KIND="posthog-cli"
    PH_CLI_PATH=$(find_cli posthog-cli "${POSTHOG_CLI_INSTALL_DIR:-}" "$HOME/.posthog/posthog-cli")
fi

if [ -z "$PH_CLI_PATH" ] || [ ! -x "$PH_CLI_PATH" ]; then
    echo "error: hog not found. Install it with: brew install posthog/tap/hog, npm install -g hog, or curl -fsSL https://releases.posthog.com/hog/install.sh | sh"
    exit 1
fi

if [ "$PH_CLI_KIND" = "posthog-cli" ]; then
    POSTHOG_CLI_DEPRECATION="warning: [PostHog] posthog-cli is deprecated and replaced by hog, PostHog's new CLI. Install hog to keep uploading: ${MIGRATION_GUIDE_URL}"
    if [ "$OIDC_CI_PROVIDER" = "GitHub Actions" ]; then
        POSTHOG_CLI_DEPRECATION="${POSTHOG_CLI_DEPRECATION} In GitHub Actions, install hog with the PostHog/setup-hog action, and the job can upload with its OIDC token instead of a personal API key."
    fi
    echo "$POSTHOG_CLI_DEPRECATION"
fi

# Xcode can start this phase before dsymutil finishes. Declaring the dSYM as an input can create
# dependency cycles for apps with embedded extensions, so wait until the dSYM belongs to the current
# executable instead. Fail on timeout rather than letting a release ship without its symbols.
if [ "${DEBUG_INFORMATION_FORMAT:-}" = "dwarf-with-dsym" ] && [ -n "${DWARF_DSYM_FILE_NAME:-}" ] && [ -n "${EXECUTABLE_NAME:-}" ] && [ -n "${TARGET_BUILD_DIR:-}" ] && [ -n "${EXECUTABLE_PATH:-}" ]; then
    POSTHOG_MAIN_DWARF="${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}/Contents/Resources/DWARF/${EXECUTABLE_NAME}"
    POSTHOG_APP_EXECUTABLE="${TARGET_BUILD_DIR}/${EXECUTABLE_PATH}"
    POSTHOG_DSYM_TIMEOUT="${POSTHOG_DSYM_TIMEOUT:-60}"
    POSTHOG_LSOF_PATH="${POSTHOG_LSOF_PATH:-/usr/sbin/lsof}"
    POSTHOG_DSYM_WAITED=0
    POSTHOG_DSYM_READY=0

    case "$POSTHOG_DSYM_TIMEOUT" in
        ''|*[!0-9]*)
            echo "error: POSTHOG_DSYM_TIMEOUT must be a non-negative integer"
            exit 1
            ;;
    esac

    while [ "$POSTHOG_DSYM_WAITED" -le "$POSTHOG_DSYM_TIMEOUT" ]; do
        if [ -s "$POSTHOG_MAIN_DWARF" ] && [ -s "$POSTHOG_APP_EXECUTABLE" ]; then
            POSTHOG_DSYM_UUIDS=$(xcrun dwarfdump --uuid "$POSTHOG_MAIN_DWARF" 2>/dev/null | awk '/^UUID: / {print $2}' | sort)
            POSTHOG_APP_UUIDS=$(xcrun dwarfdump --uuid "$POSTHOG_APP_EXECUTABLE" 2>/dev/null | awk '/^UUID: / {print $2}' | sort)
            if [ -n "$POSTHOG_DSYM_UUIDS" ] && [ "$POSTHOG_DSYM_UUIDS" = "$POSTHOG_APP_UUIDS" ] && ! "$POSTHOG_LSOF_PATH" -F a -- "$POSTHOG_MAIN_DWARF" 2>/dev/null | grep -Eq '^a[uw]$'; then
                POSTHOG_DSYM_READY=1
                break
            fi
        fi

        if [ "$POSTHOG_DSYM_WAITED" -lt "$POSTHOG_DSYM_TIMEOUT" ]; then
            sleep 1
        fi
        POSTHOG_DSYM_WAITED=$((POSTHOG_DSYM_WAITED + 1))
    done

    if [ "$POSTHOG_DSYM_READY" -ne 1 ]; then
        echo "error: Main app dSYM was not ready after ${POSTHOG_DSYM_TIMEOUT} seconds: $POSTHOG_MAIN_DWARF"
        exit 1
    fi
fi

if [ ! -d "${DWARF_DSYM_FOLDER_PATH}" ]; then
    echo "warning: dSYM folder not found: ${DWARF_DSYM_FOLDER_PATH}"
    exit 0
fi

DSYM_LIST_FILE=""
HOG_TRANSLATED_DOTENV=""

cleanup_temp_files() {
    rm -f "$DSYM_LIST_FILE" "$HOG_TRANSLATED_DOTENV"
}

# INT cleans up itself, so an interrupted build never depends on the shell running the EXIT trap.
trap cleanup_temp_files EXIT
trap 'cleanup_temp_files; exit 130' INT

# Finds the dSYM bundles the way posthog-cli did, following symlinks. This must run after the readiness
# wait because dsymutil may not have created the bundle when the upload phase starts. The list goes
# through a file because Xcode phases often run this script with /bin/sh, which is bash in POSIX mode
# and has no process substitution.
DSYM_LIST_FILE=$(mktemp "${TMPDIR:-/tmp}/posthog-dsyms.XXXXXX") || exit 1
find -L "${DWARF_DSYM_FOLDER_PATH}" -type d -name '*.dSYM' -prune -print0 2>/dev/null | sort -z > "$DSYM_LIST_FILE"
DSYM_BUNDLES=()
while IFS= read -r -d '' bundle; do
    DSYM_BUNDLES+=("$bundle")
done < "$DSYM_LIST_FILE"
rm -f "$DSYM_LIST_FILE"
DSYM_LIST_FILE=""

if [ "${#DSYM_BUNDLES[@]}" -eq 0 ]; then
    echo "info: No dSYM bundles found in ${DWARF_DSYM_FOLDER_PATH}"
    exit 0
fi

POSTHOG_CLI_SUPPORTS_INFO_PLIST=0

if [ "$PH_CLI_KIND" = "posthog-cli" ]; then
    PH_CLI_VERSION=$(cli_version "$PH_CLI_PATH")

    # Enforce minimum posthog-cli version (required for --release-name / --release-version flags)
    MIN_POSTHOG_CLI_VERSION="0.7.7"
    if [ "${POSTHOG_SKIP_ON_CONFLICT}" = "1" ] || [ "${POSTHOG_FORCE}" = "1" ]; then
        MIN_POSTHOG_CLI_VERSION="0.7.12"
    fi

    if [ -z "$PH_CLI_VERSION" ]; then
        echo "error: could not determine posthog-cli version. Upgrade: npm install -g @posthog/cli@latest, or install hog: brew install posthog/tap/hog"
        exit 1
    fi

    if ! version_at_least "$MIN_POSTHOG_CLI_VERSION" "$PH_CLI_VERSION"; then
        echo "error: posthog-cli >= ${MIN_POSTHOG_CLI_VERSION} required (found ${PH_CLI_VERSION}). Upgrade: npm install -g @posthog/cli@latest, or install hog: brew install posthog/tap/hog"
        exit 1
    fi

    # --info-plist landed in 0.15.0, but unresolved plist fields were fatal until 0.15.1.
    if version_at_least "0.15.1" "$PH_CLI_VERSION"; then
        POSTHOG_CLI_SUPPORTS_INFO_PLIST=1
    fi
fi

POSTHOG_INFO_PLIST_PATH=""
# Bare C preprocessor macros cannot be expanded safely, and the product plist may belong to a
# previous build. Preserve the Xcode-setting fallback for preprocessed plists.
if [ "${INFOPLIST_PREPROCESS:-}" != "YES" ] && [ -n "${INFOPLIST_FILE:-}" ]; then
    if [[ "$INFOPLIST_FILE" = /* ]]; then
        POSTHOG_INFO_PLIST_PATH="$INFOPLIST_FILE"
    elif [ -n "${SRCROOT:-}" ]; then
        POSTHOG_INFO_PLIST_PATH="${SRCROOT}/${INFOPLIST_FILE}"
    fi
    if [ ! -f "$POSTHOG_INFO_PLIST_PATH" ] || ! /usr/libexec/PlistBuddy -c "Print" "$POSTHOG_INFO_PLIST_PATH" >/dev/null 2>&1; then
        POSTHOG_INFO_PLIST_PATH=""
    fi
fi

resolve_source_plist_value() {
    local key="$1"
    local value
    local token
    local name
    local replacement
    local prefix
    local suffix

    [ -n "$POSTHOG_INFO_PLIST_PATH" ] || return
    value=$(/usr/libexec/PlistBuddy -c "Print :${key}" "$POSTHOG_INFO_PLIST_PATH" 2>/dev/null) || return
    while [[ "$value" =~ (\$\(([A-Za-z_][A-Za-z0-9_]*)\)|\$\{([A-Za-z_][A-Za-z0-9_]*)\}) ]]; do
        token=${BASH_REMATCH[1]}
        name=${BASH_REMATCH[2]:-${BASH_REMATCH[3]}}
        replacement=$(printenv "$name" 2>/dev/null) || return
        prefix=${value%%"$token"*}
        suffix=${value#*"$token"}
        value="${prefix}${replacement}${suffix}"
    done
    if [ -z "$value" ] || [[ "$value" == *"\$("* ]] || [[ "$value" == *"\${"* ]]; then
        return
    fi
    printf '%s' "$value"
}

POSTHOG_RELEASE_VERSION=$(resolve_source_plist_value "CFBundleShortVersionString")
POSTHOG_BUILD_VERSION=$(resolve_source_plist_value "CFBundleVersion")

# Build CLI arguments as arrays so paths with spaces are preserved.
UPLOAD_ARGS=()
if [ -n "${PRODUCT_BUNDLE_IDENTIFIER}" ]; then
    UPLOAD_ARGS+=(--release-name "${PRODUCT_BUNDLE_IDENTIFIER}")
fi
if [ -n "$POSTHOG_RELEASE_VERSION" ]; then
    UPLOAD_ARGS+=(--release-version "$POSTHOG_RELEASE_VERSION")
elif [ -n "${MARKETING_VERSION}" ]; then
    UPLOAD_ARGS+=(--release-version "${MARKETING_VERSION}")
fi
if [ -n "$POSTHOG_BUILD_VERSION" ]; then
    UPLOAD_ARGS+=(--build "$POSTHOG_BUILD_VERSION")
elif [ -n "${CURRENT_PROJECT_VERSION}" ]; then
    UPLOAD_ARGS+=(--build "${CURRENT_PROJECT_VERSION}")
fi
# Include source if requested via env var
if [ "${POSTHOG_INCLUDE_SOURCE}" = "1" ]; then
    UPLOAD_ARGS+=(--include-source)
fi
if [ "${POSTHOG_SKIP_ON_CONFLICT}" = "1" ]; then
    UPLOAD_ARGS+=(--skip-on-conflict)
fi
if [ "${POSTHOG_FORCE}" = "1" ]; then
    UPLOAD_ARGS+=(--force)
fi

if [ "$PH_CLI_KIND" = "posthog-cli" ]; then
    CLI_ARGS=(--directory "${DWARF_DSYM_FOLDER_PATH}")

    # Pass main target dSYM name for accurate version extraction
    if [ -n "${DWARF_DSYM_FILE_NAME}" ]; then
        CLI_ARGS+=(--main-dsym "${DWARF_DSYM_FILE_NAME}")
    fi

    # Prefer values from the source Info.plist. EAS remote versioning can update these values without
    # changing MARKETING_VERSION or CURRENT_PROJECT_VERSION. Explicit values preserve compound Xcode
    # build-setting resolution and the configured bundle identifier; the CLI fills any gaps from the
    # plist when supported.
    if [ "$POSTHOG_CLI_SUPPORTS_INFO_PLIST" -eq 1 ] && [ -n "$POSTHOG_INFO_PLIST_PATH" ]; then
        CLI_ARGS+=(--info-plist "$POSTHOG_INFO_PLIST_PATH")
    fi

    "${PH_CLI_PATH}" dsym upload "${CLI_ARGS[@]}" "${UPLOAD_ARGS[@]}" || exit 1
    exit 0
fi

# Prints the Info.plist of the dSYM posthog-cli's --main-dsym picked. With DWARF_DSYM_FILE_NAME set,
# that is the bundle of that name, at the top of the folder or below it. Without it, the first app
# dSYM. Either way, the first dSYM when nothing matches.
main_dsym_info_plist() {
    local bundle=""
    local candidate
    local plist

    if [ -n "${DWARF_DSYM_FILE_NAME:-}" ]; then
        if [ -d "${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}" ]; then
            bundle="${DWARF_DSYM_FOLDER_PATH}/${DWARF_DSYM_FILE_NAME}"
        else
            for candidate in "${DSYM_BUNDLES[@]}"; do
                if [ "${candidate##*/}" = "$DWARF_DSYM_FILE_NAME" ]; then
                    bundle="$candidate"
                    break
                fi
            done
        fi
    else
        for candidate in "${DSYM_BUNDLES[@]}"; do
            case "$candidate" in
                *.app.dSYM)
                    bundle="$candidate"
                    break
                    ;;
            esac
        done
    fi
    if [ -z "$bundle" ]; then
        bundle="${DSYM_BUNDLES[0]}"
    fi
    plist="${bundle}/Contents/Info.plist"
    if [ -n "$bundle" ] && [ -f "$plist" ] && /usr/libexec/PlistBuddy -c "Print" "$plist" >/dev/null 2>&1; then
        printf '%s' "$plist"
    fi
}

# hog gets the dSYM bundles, not the folder, because given a folder it also uploads loose Mach-O files
# with debug info, such as an app or framework binary. posthog-cli uploaded only the bundles. --kind
# dsym keeps hog from reading the bundles as anything else.
CLI_ARGS=("${DSYM_BUNDLES[@]}" --kind dsym)

if [ -n "$POSTHOG_INFO_PLIST_PATH" ]; then
    CLI_ARGS+=(--info-plist "$POSTHOG_INFO_PLIST_PATH")
fi

# hog has no --main-dsym. posthog-cli filled each release field that the flags and the source plist
# left unset from the main dSYM's Info.plist, so the script passes those fields as flags.
MAIN_DSYM_INFO_PLIST=$(main_dsym_info_plist)

main_dsym_plist_value() {
    [ -n "$MAIN_DSYM_INFO_PLIST" ] || return
    /usr/libexec/PlistBuddy -c "Print :$1" "$MAIN_DSYM_INFO_PLIST" 2>/dev/null
}

if [ -z "${PRODUCT_BUNDLE_IDENTIFIER}" ]; then
    HOG_RELEASE_NAME=$(resolve_source_plist_value "CFBundleIdentifier")
    if [ -z "$HOG_RELEASE_NAME" ]; then
        HOG_RELEASE_NAME=$(main_dsym_plist_value "CFBundleIdentifier")
    fi
    if [ -n "$HOG_RELEASE_NAME" ]; then
        UPLOAD_ARGS+=(--release-name "$HOG_RELEASE_NAME")
    fi
fi
if [ -z "$POSTHOG_RELEASE_VERSION" ] && [ -z "${MARKETING_VERSION}" ]; then
    HOG_RELEASE_VERSION=$(main_dsym_plist_value "CFBundleShortVersionString")
    if [ -n "$HOG_RELEASE_VERSION" ]; then
        UPLOAD_ARGS+=(--release-version "$HOG_RELEASE_VERSION")
    fi
fi
if [ -z "$POSTHOG_BUILD_VERSION" ] && [ -z "${CURRENT_PROJECT_VERSION}" ]; then
    HOG_BUILD_VERSION=$(main_dsym_plist_value "CFBundleVersion")
    if [ -n "$HOG_BUILD_VERSION" ]; then
        UPLOAD_ARGS+=(--build "$HOG_BUILD_VERSION")
    fi
fi

# hog reads only HOG_ variables. Carry over the posthog-cli variables a build phase sets today, unless
# the HOG_ one is set. An unset key stays unset, because HOG_PERSONAL_API_KEY wins over a CI login.
LEGACY_WARNED=" "

warn_legacy_variable() {
    case "$LEGACY_WARNED" in
        *" $1 "*) return ;;
    esac
    LEGACY_WARNED="${LEGACY_WARNED}$1 "
    echo "warning: [PostHog] $1 is a posthog-cli variable. hog reads it as $2 for you, but a future major release will stop reading it. Rename it to $2. Migration guide: ${MIGRATION_GUIDE_URL}"
}

map_env() {
    local target="$1"
    local source
    shift

    [ -n "${!target:-}" ] && return
    for source in "$@"; do
        if [ -n "${!source:-}" ]; then
            export "$target=${!source}"
            warn_legacy_variable "$source" "$target"
            return
        fi
    done
}

trim() {
    local value="$1"

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

# Succeeds when a dotenv value holds more than spaces once its quotes are gone. hog treats an empty
# value as unset, so the script does too.
dotenv_value_is_set() {
    local value

    value=$(trim "$1")
    case "$value" in
        \"*\" | \'*\') value="${value#?}" && value="${value%?}" ;;
    esac
    [ -n "$(trim "$value")" ]
}

# A file from POSTHOG_CLI_DOTENV_FILE names its credentials the posthog-cli way, and hog reads only
# HOG_ names from it. hog gets a copy that adds each HOG_ name the file lacks, picked as posthog-cli
# picked it, so the key, project and host still come from the file as one source. Values are copied
# as written, because hog strips quotes and spaces the same way posthog-cli did. An empty HOG_ entry
# counts as missing, and the copy's entry comes after it, so hog reads the copy's.
translate_legacy_dotenv() {
    local file="$1"
    local line
    local key
    local value
    local api_key=""
    local token=""
    local project_id=""
    local env_id=""
    local host=""
    local hog_names=" "
    local entries

    [ -f "$file" ] && [ -r "$file" ] || return

    while IFS= read -r line || [ -n "$line" ]; do
        line=$(trim "$line")
        case "$line" in
            '' | '#'*) continue ;;
            *=*) ;;
            *) continue ;;
        esac
        key=$(trim "${line%%=*}")
        value="${line#*=}"
        case "$key" in
            POSTHOG_CLI_API_KEY) api_key="$value" ;;
            POSTHOG_CLI_TOKEN) token="$value" ;;
            POSTHOG_CLI_PROJECT_ID) project_id="$value" ;;
            POSTHOG_CLI_ENV_ID) env_id="$value" ;;
            POSTHOG_CLI_HOST) host="$value" ;;
            HOG_*)
                if dotenv_value_is_set "$value"; then
                    hog_names="${hog_names}${key} "
                fi
                ;;
        esac
    done < "$file"

    entries=""
    add_dotenv_entry HOG_PERSONAL_API_KEY POSTHOG_CLI_API_KEY "$api_key" POSTHOG_CLI_TOKEN "$token"
    add_dotenv_entry HOG_PROJECT_ID POSTHOG_CLI_PROJECT_ID "$project_id" POSTHOG_CLI_ENV_ID "$env_id"
    add_dotenv_entry HOG_HOST POSTHOG_CLI_HOST "$host"
    [ -n "$entries" ] || return

    HOG_TRANSLATED_DOTENV=$(mktemp "${TMPDIR:-/tmp}/posthog-hog-env.XXXXXX") || return
    {
        cat "$file"
        printf '\n%s' "$entries"
    } > "$HOG_TRANSLATED_DOTENV"
    export HOG_DOTENV_FILE="$HOG_TRANSLATED_DOTENV"
}

# Adds $1=value to entries from the first set legacy name and value pair that follows, unless the
# file already sets $1. Reads hog_names and entries from translate_legacy_dotenv.
add_dotenv_entry() {
    local target="$1"
    shift

    case "$hog_names" in
        *" $target "*) return ;;
    esac
    while [ "$#" -ge 2 ]; do
        if dotenv_value_is_set "$2"; then
            entries="${entries}${target}=${2}
"
            warn_legacy_variable "$1" "$target"
            return
        fi
        shift 2
    done
}

# Tracing is off while these run, so a build phase that sets -x doesn't print the key.
map_hog_env() {
    map_env HOG_PERSONAL_API_KEY POSTHOG_CLI_API_KEY POSTHOG_CLI_TOKEN
    map_env HOG_PROJECT_ID POSTHOG_CLI_PROJECT_ID POSTHOG_CLI_ENV_ID
    map_env HOG_HOST POSTHOG_CLI_HOST
    if [ -z "${HOG_DOTENV_FILE:-}" ] && [ -n "${POSTHOG_CLI_DOTENV_FILE:-}" ]; then
        map_env HOG_DOTENV_FILE POSTHOG_CLI_DOTENV_FILE
        translate_legacy_dotenv "$HOG_DOTENV_FILE"
    fi
    map_env HOG_DRY_RUN POSTHOG_CLI_DRY_RUN
    map_env HOG_RATE_LIMIT POSTHOG_CLIENT_RATE_LIMIT
    map_env HOG_UPLOAD_CONCURRENCY POSTHOG_CLI_SOURCEMAP_UPLOAD_CONCURRENCY
    map_env HOG_HOME POSTHOG_HOME
    # POSTHOG_RELEASE_MODE stays unmapped: dSYM uploads don't use a release mode, and React Native's
    # posthog-xcode.sh still reads that name, so a rename warning here would break it.

    HOG_HAS_PERSONAL_API_KEY=0
    if [ -n "${HOG_PERSONAL_API_KEY:-}" ]; then
        HOG_HAS_PERSONAL_API_KEY=1
    fi
}

case $- in
    *x*) XTRACE_WAS_ON=1 ;;
    *) XTRACE_WAS_ON=0 ;;
esac
{ set +x; } 2>/dev/null
map_hog_env
if [ "$XTRACE_WAS_ON" -eq 1 ]; then
    set -x
fi

if [ "$HOG_HAS_PERSONAL_API_KEY" -eq 1 ] && [ -n "$OIDC_CI_PROVIDER" ]; then
    echo "warning: [PostHog] This build runs in ${OIDC_CI_PROVIDER}, which can upload with the job's OIDC token instead of a personal API key. Run \`hog ci setup --scope error_tracking:write\` once in the repository, then remove the key. Migration guide: ${MIGRATION_GUIDE_URL}"
fi

# -o text keeps the Xcode build log readable. hog prints JSON when stdout is not a terminal.
"${PH_CLI_PATH}" error-tracking upload "${CLI_ARGS[@]}" "${UPLOAD_ARGS[@]}" -o text
HOG_STATUS=$?
if [ "$HOG_STATUS" -eq "$HOG_EXIT_NEEDS_PERSON" ]; then
    echo "error: hog needs you to act before it can upload, as its message above says. To log in, run \`hog auth migrate\` when posthog-cli is logged in on this machine, or \`hog auth login\`. In CI, set HOG_PERSONAL_API_KEY and HOG_PROJECT_ID."
fi
[ "$HOG_STATUS" -eq 0 ] || exit 1
