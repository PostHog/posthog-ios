---
"posthog-ios": patch
---

Surveys no longer request `/config` themselves when none is cached. With surveys on, no cache and no network, the SDK requested `/config` and `/flags` in a loop without a pause. Surveys now load when the SDK's own `/config` request succeeds, which it retries when the network comes back or the app becomes active.
