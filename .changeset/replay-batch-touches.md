---
"posthog-ios": patch
---

Send session replay touches, console logs and network requests in batches instead of one `$snapshot` event each. Each event was saved to its own file before upload, so touch-heavy use such as writing with Apple Pencil, or chatty logging, could push an app past iOS's daily disk-write limit (`MXDiskWriteException`). Batches are sent once activity pauses (0.5 s), at least every 2 seconds while it continues, when the app goes to the background, and on `stopSessionRecording()`. Records still waiting when the session changes are dropped with that session.
