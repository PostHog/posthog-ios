---
"posthog-ios": patch
---

Send session replay touches in batches instead of one `$snapshot` event each. Each event was saved to its own file before upload, so touch-heavy use such as writing with Apple Pencil could push an app past iOS's daily disk-write limit (`MXDiskWriteException`). Batches are sent once touching pauses (0.5 s), at least every 2 seconds while it continues, when the app goes to the background, on `stopSessionRecording()`, and and with the next console log or network request. Console logs and network requests are still sent right away, as before, so they don't wait in memory for the batch. Capture is still asynchronous, so a crash immediately after a record can still lose it. Touches still waiting when the session changes are dropped with that session.
