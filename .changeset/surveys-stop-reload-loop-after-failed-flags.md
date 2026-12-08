---
"posthog-ios": patch
---

Surveys: a failed feature flags load no longer starts another survey load. With surveys on, no cache and no network, the SDK sent `/config` and `/flags` requests in a loop without a pause.
