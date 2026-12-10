---
"posthog-ios": patch
---

Patch security issues in the protobuf-c copy bundled with crash reporting. Decoding a malformed crash report no longer shifts signed integers out of range or computes a sub-message length that can wrap around. Crash reports are encoded exactly as before. The bundled protobuf-c is compiled in under PostHog-prefixed names, so upgrading protobuf-c in your app could not fix this.
