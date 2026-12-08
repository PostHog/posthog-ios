#!/usr/bin/env bash
# Fails when vendored libwebp exports a global symbol that phlibwebp_prefix.h does not rename
# to PH… (or _phlibwebp_*). SSE files only compile on x86_64 and NEON files on arm64, so both run.
set -euo pipefail

cd "$(dirname "$0")/.."

src="${1:-vendor/libwebp}"
archs=(x86_64 arm64)

[[ -d "$src" ]] || { echo "error: $src/ not found" >&2; exit 1; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

failed=0
for arch in "${archs[@]}"; do
    mkdir -p "$work/$arch"
    # Same define as the phlibwebp target in Package.swift. The inner sh expands its own arguments.
    # shellcheck disable=SC2016
    find "$src" -name '*.c' -print0 | xargs -0 -P "$(sysctl -n hw.ncpu)" -I {} sh -c \
        'xcrun clang -c -arch "$1" -mmacosx-version-min=12.0 -O1 -DPLCR_PRIVATE -I"$2" "$3" -o "$4/$(basename "$3" .c).o"' \
        _ "$arch" "$src" {} "$work/$arch"

    objects=("$work/$arch"/*.o)
    if [[ ! -e "${objects[0]}" ]]; then
        echo "error: no object files compiled for $arch" >&2
        exit 1
    fi

    symbols="$(nm -g -U -j "${objects[@]}")"
    offenders="$(grep -v -e '^_PH' -e '^_phlibwebp_' -e ':$' -e '^$' <<<"$symbols" | sort -u || true)"
    if [[ -n "$offenders" ]]; then
        echo "error: unprefixed libwebp symbols on $arch:" >&2
        while IFS= read -r symbol; do echo "  $symbol"; done <<<"$offenders" >&2
        failed=1
    else
        echo "$arch: all ${#objects[@]} libwebp objects export only PH-prefixed symbols."
    fi
done

if [[ $failed -ne 0 ]]; then
    echo "Add a #define for each symbol to $src/phlibwebp_prefix.h." >&2
    exit 1
fi
