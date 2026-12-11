---
"posthog-ios": patch
---

GPU session replay capture now renders and reads back each frame off the main thread. The main thread still mirrors and masks the window, then hands the frame off on its next run-loop turn.
