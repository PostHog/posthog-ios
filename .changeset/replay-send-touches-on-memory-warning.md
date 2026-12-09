---
"posthog-ios": patch
---

Send session replay touches that are still waiting in their batch to the replay queue when the app gets a memory warning, so they are not lost if iOS then ends the app for using too much memory. Out-of-memory kills run no crash handler, so the crash report can't keep them. They are written to disk and uploaded with the next upload, at the latest on the next launch.
