---
"posthog-ios": patch
---

Session replay's experimental GPU screenshot capture (`screenshotModeGPUCapture`) reads the private layer properties it copies with less work per layer. This cuts main-thread time per captured frame by a few percent on screens with many layers. What is captured and masked is unchanged.
