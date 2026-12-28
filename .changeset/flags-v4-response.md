---
'posthog-ios': minor
---

Request `/flags?v=4` and read its typed flag records. Feature flag getters and events are unchanged. A flag record with a wrongly typed field now reads as `false` without affecting other flags.
