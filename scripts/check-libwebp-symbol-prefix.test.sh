#!/usr/bin/env bash
set -euo pipefail

script="$(cd "$(dirname "$0")" && pwd)/check-libwebp-symbol-prefix.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

check() {
    local expected="$1" actual=0
    shift
    "$@" >"$tmp/output" 2>&1 || actual=$?
    if [[ "$actual" -ne "$expected" ]]; then
        echo "Expected exit $expected, got $actual:" >&2
        cat "$tmp/output" >&2
        exit 1
    fi
}

mkdir "$tmp/src" "$tmp/bin"
printf '%s\n' 'int PHPrefixed(void) { return 0; }' 'static int helper(void) { return 1; }' 'int phlibwebp_value = 0;' >"$tmp/src/prefixed.c"
check 0 bash "$script" "$tmp/src"

printf '%s\n' 'int Unprefixed(void) { return 0; }' >"$tmp/src/unprefixed.c"
check 1 bash "$script" "$tmp/src"
grep -q '_Unprefixed' "$tmp/output" || { echo 'Unprefixed symbol not reported' >&2; exit 1; }

rm "$tmp/src/unprefixed.c"
printf '%s\n' '#!/bin/sh' 'exit 1' >"$tmp/bin/nm"
chmod +x "$tmp/bin/nm"
PATH="$tmp/bin:$PATH" check 1 bash "$script" "$tmp/src"

echo 'check-libwebp-symbol-prefix tests passed'
