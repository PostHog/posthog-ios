---
"posthog-ios": patch
---

Fix a crash in GPU session replay caused by committing `CATransaction`s off the main thread during mirror setup, teardown, and warm-up.
