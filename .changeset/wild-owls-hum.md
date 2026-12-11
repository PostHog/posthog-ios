---
"posthog-ios": patch
---

GPU session replay capture now makes and removes its mirror layers off the main thread, on the queue that renders them. The main thread only records and masks the window.
