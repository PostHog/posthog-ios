---
"posthog-ios": patch
---

Patch the protobuf-c copy bundled with crash reporting for CVE-2022-48468 and CVE-2022-33070. Decoding a malformed crash report could overflow a length or shift past the end of an `int`; such reports are now rejected without undefined behavior. Crash reports are encoded exactly as before. The bundled protobuf-c is compiled in under PostHog-prefixed names, so upgrading protobuf-c in your app could not fix this.
