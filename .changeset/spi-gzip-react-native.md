---
"posthog-ios": patch
---

Expose the SDK's gzip helper to the PostHog React Native plugin through the `PostHogInternal` SPI, so React Native capture requests are compressed with the same code.
