---
"posthog-ios": patch
---

Prefix the two remaining x86_64-only libwebp symbols (`VP8YuvToRgb32_SSE41`, `VP8YuvToBgr32_SSE41`), which caused duplicate symbol link errors in universal or x86_64 macOS builds that also link another static libwebp.
