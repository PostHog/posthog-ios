# Vendored Dependency Upstreams

This file records the upstream sources and commit hashes used to pull vendored dependencies in `vendor/`.

## Dependencies

| Dependency | Local path | Upstream repository | Ref | Commit SHA | Confidence |
| --- | --- | --- | --- | --- | --- |
| PLCrashReporter | `vendor/PHPLCrashReporter` | https://github.com/microsoft/plcrashreporter | `1.12.2` | `0254f941c646b1ed17b243654723d0f071e990d0` | Verified |
| protobuf-c | `vendor/PHPLCrashReporter/Source` (relocated — see notes) | https://github.com/protobuf-c/protobuf-c | `1.4.0` + security patches (see notes) | — | Verified (from `PROTOBUF_C_VERSION` in `protobuf-c.h`) |
| libwebp | `vendor/libwebp` | https://github.com/webmproject/libwebp | `v1.5.0` | `a4d7a715337ded4451fec90ff8ce79728e04126c` | Inferred |

## Notes

- `PHPLCrashReporter` commit is verified against upstream history. The vendored copy includes local compiler-warning cleanup for explicit integer conversions in PLCrashReporter/protobuf-c sources.
- **protobuf-c is bundled inside PLCrashReporter upstream at `Dependencies/protobuf-c/protobuf-c/`. In this vendored copy, `protobuf-c.{h,c}` are relocated into `Source/`, next to the only file that includes them across directories (`PLCrashReport.pb-c.h` → `#include "protobuf-c.h"`).** This makes that include resolve via the compiler's same-directory rule instead of a `HEADER_SEARCH_PATHS` entry, so it no longer breaks when a consumer's build drops the search path (see issue #469). Trade-off: the local layout no longer mirrors upstream's `Dependencies/protobuf-c/` — when re-vendoring, re-apply this move (it is done manually today; automate if re-vendoring becomes recurring).
- `protobuf-c.c` carries security fixes on top of 1.4.0 without updating the rest of the library, so `PROTOBUF_C_VERSION` still reads `1.4.0`. Upstream PLCrashReporter 1.12.2 still bundles unpatched 1.4.0. When re-vendoring, keep these unless the new protobuf-c includes them:
  - CVE-2022-48468: the `len >= pref_len` check before unpacking a sub-message in `parse_required_member` (upstream [#513](https://github.com/protobuf-c/protobuf-c/pull/513), in 1.4.1).
  - CVE-2022-33070: the unsigned shifts in `zigzag32`, `zigzag64`, `unzigzag32`, `unzigzag64` and `int32_pack` (upstream [#508](https://github.com/protobuf-c/protobuf-c/pull/508), in 1.4.1), plus `(uint32_t)` casts before both shifts in `parse_tag_and_wiretype`. The CVE names `parse_tag_and_wiretype`, but #508 never changed it, so 1.4.1 through 1.5.2 still shift a promoted `int` there. Those casts are local and must be re-applied even when moving to a newer protobuf-c.
- `PHPLCrashReporter`'s `Resources/PrivacyInfo.xcprivacy` drops upstream's empty `NSPrivacyAccessedAPITypes` key (see issue #1131). Apple's TN3181 lists an empty array as an invalid value for that key, and the vendored sources call no required-reason APIs. Upstream still ships the empty array, so when re-vendoring, remove the key again unless upstream has started declaring accessed APIs.
- `PHPLCrashReporter`'s `plcrash_log_writer_set_custom_data` (`Source/PLCrashLogWriter.m`) is rewritten so a crash can't read freed custom data. The crash writer suspends every other thread before it reads `writer->custom_data`, so a thread setting custom data can be stopped at any instruction. Upstream freed the old buffer before copying the new one, and the report could then contain freed or unmapped memory (the SDK rewrites custom data on every replay touch, so this is no longer rare). The local version copies into a new buffer first, publishes it with sequentially consistent atomic stores (`len = 0`, then `data`, then `len`), and frees the old buffer last, so a reader sees the old pair, an empty one or the new one. The now-unused `plprotobuf_cbinary_data_init` helper is removed. When re-vendoring, re-apply both unless upstream has fixed the ordering.
- `libwebp` commit is inferred from the vendored code ABI surface and import timing.
- `libwebp` was slimmed down after vendoring to remove unused components (for example, animated image support paths) and keep the SDK footprint smaller.
- Both vendored dependencies include local PostHog-prefixed/private integration changes after import, including assertion contracts that are made explicit for Clang static analyzer runs.
- `libwebp` exports are renamed to `PH…` in `vendor/libwebp/phlibwebp_prefix.h`, so the copy does not clash with another static libwebp in the same app. After re-vendoring, run `make checkLibwebpSymbolPrefix` and add a define for every symbol it reports. It compiles for x86_64 and arm64, because the SSE2/SSE4.1 files only define symbols on x86_64 and the NEON files only on arm64 (issue #1182: `VP8YuvToRgb32_SSE41` and `VP8YuvToBgr32_SSE41` were not prefixed). CI runs it in the Build workflow.
