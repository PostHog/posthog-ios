---
"posthog-ios": patch
---

Prefix the two remaining x86_64-only libwebp symbols (`VP8YuvToRgb32_SSE41`, `VP8YuvToBgr32_SSE41`), which caused duplicate symbol link errors in x86_64 builds (Intel or universal macOS, x86_64 simulators) that also link another static libwebp.
