---
"posthog-ios": patch
---

Session replay captures on iOS now start just after the app's next display frame is committed, instead of at a time unrelated to the frame. The capture's main-thread work then gets the whole frame interval, which reduces dropped frames on 120 Hz screens. A capture can start up to one frame later than before, and at most 100 ms later when the screen does not update.
