---
"posthog-ios": patch
---

Send session replay touches in batches instead of one `$snapshot` event per touch start or end. Each event was saved to its own file before upload, so touch-heavy use such as writing with Apple Pencil could push an app past iOS's daily disk-write limit (`MXDiskWriteException`). Touches are sent once touching pauses (0.5 s), at least every 2 seconds while it continues, and when the app goes to the background or `stopSessionRecording()` is called. Touches still waiting when the session changes are dropped with that session.
