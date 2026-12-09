---
"posthog-ios": patch
---

Send session replay touches in batches instead of one `$snapshot` event each. Each event was saved to its own file before upload, so touch-heavy use such as writing with Apple Pencil could push an app past iOS's daily disk-write limit (`MXDiskWriteException`). Batches are sent once touching pauses (0.5 s), at least every 2 seconds while it continues, when the app goes to the background, on `stopSessionRecording()`, and with the next console log or network request, which are still sent right away so the ones just before a crash are kept. Touches still waiting when the session changes are dropped with that session.
