# Vendored Dependency Upstreams

This file records the upstream sources and commit hashes used to pull vendored dependencies in `vendor/`.

## Dependencies

| Dependency | Local path | Upstream repository | Ref | Commit SHA | Confidence |
| --- | --- | --- | --- | --- | --- |
| PLCrashReporter | `vendor/PHPLCrashReporter` | https://github.com/microsoft/plcrashreporter | `1.12.2` | `0254f941c646b1ed17b243654723d0f071e990d0` | Verified |
| protobuf-c | `vendor/PHPLCrashReporter/Source` (relocated — see notes) | https://github.com/protobuf-c/protobuf-c | `1.4.0` | — | Verified (from `PROTOBUF_C_VERSION` in `protobuf-c.h`) |
| libwebp | `vendor/libwebp` | https://github.com/webmproject/libwebp | `v1.5.0` | `a4d7a715337ded4451fec90ff8ce79728e04126c` | Inferred |

## Notes

- `PHPLCrashReporter` commit is verified against upstream history. The vendored copy includes local compiler-warning cleanup for explicit integer conversions in PLCrashReporter/protobuf-c sources.
- **protobuf-c is bundled inside PLCrashReporter upstream at `Dependencies/protobuf-c/protobuf-c/`. In this vendored copy, `protobuf-c.{h,c}` are relocated into `Source/`, next to the only file that includes them across directories (`PLCrashReport.pb-c.h` → `#include "protobuf-c.h"`).** This makes that include resolve via the compiler's same-directory rule instead of a `HEADER_SEARCH_PATHS` entry, so it no longer breaks when a consumer's build drops the search path (see issue #469). Trade-off: the local layout no longer mirrors upstream's `Dependencies/protobuf-c/` — when re-vendoring, re-apply this move (it is done manually today; automate if re-vendoring becomes recurring).
- `PHPLCrashReporter`'s `Resources/PrivacyInfo.xcprivacy` drops upstream's empty `NSPrivacyAccessedAPITypes` key (see issue #1131). Apple's TN3181 lists an empty array as an invalid value for that key, and the vendored sources call no required-reason APIs. Upstream still ships the empty array, so when re-vendoring, remove the key again unless upstream has started declaring accessed APIs.
- `libwebp` commit is inferred from the vendored code ABI surface and import timing.
- `libwebp` was slimmed down after vendoring to remove unused components (for example, animated image support paths) and keep the SDK footprint smaller.
- `libwebp` globals are renamed to `PH…` in `vendor/libwebp/phlibwebp_prefix.h`. After re-vendoring, run `make checkLibwebpSymbolPrefix` and add a define for every symbol it reports. It compiles for x86_64 and arm64, so it also catches SSE- and NEON-only symbols that one architecture hides. CI runs it in the Build workflow.
- Both vendored dependencies include local PostHog-prefixed/private integration changes after import, including assertion contracts that are made explicit for Clang static analyzer runs.
- `libwebp` exports are renamed to `PH…` in `vendor/libwebp/phlibwebp_prefix.h`, so the copy does not clash with another static libwebp in the same app. The SSE2/SSE4.1 files only define symbols on x86_64, so an arm64 build alone misses them (issue #1182: `VP8YuvToRgb32_SSE41` and `VP8YuvToBgr32_SSE41` were not prefixed). When re-vendoring, run this from the repo root and check that it lists only the `phlibwebp_*_translation_unit_anchor` symbols:

  ```sh
  out=$(mktemp -d) && for f in vendor/libwebp/*.c; do xcrun clang -c -arch x86_64 -mmacosx-version-min=12.0 -O1 -Ivendor/libwebp "$f" -o "$out/$(basename "$f" .c).o"; done && nm -g -U -j "$out"/*.o | grep -v -e '^_PH' -e ':$' -e '^$' | sort -u
  ```
