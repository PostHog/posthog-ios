---
"posthog-ios": patch
---

The experimental GPU screenshot capture (`screenshotModeGPUCapture`) reads layer properties more cheaply when it copies the window: it skips private layer properties a layer doesn't hold, reads sublayers and contents names without converting them to Swift types, and keeps shape paths without copying them. This cuts main-thread time per captured frame. What is captured and masked is unchanged.
