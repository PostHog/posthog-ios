---
"posthog-ios": patch
---

Add a `PostHogInternal` SPI flush that waits for the request, so the PostHog React Native plugin no longer resends a fatal JS exception on the next launch.
