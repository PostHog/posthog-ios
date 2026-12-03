---
"posthog-ios": patch
---

GPU session replay capture now renders and reads back each frame off the main thread. Only the mirror and mask walk stay on main, so a capture holds the main thread for one step instead of two.
