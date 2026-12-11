---
"posthog-ios": patch
---

The experimental GPU screenshot capture (`screenshotModeGPUCapture`) reuses its walk of the window for the mask walk: for the app-defined layer check, and on iOS 26 for finding the SwiftUI text, image and drawing-group layers to mask. This cuts main-thread time per captured frame. What is captured and masked is unchanged.
