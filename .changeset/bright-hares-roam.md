---
"posthog-ios": patch
---

Session replay checks a view's `ph-no-mask` and `ph-no-capture` tokens with one read and one scan, and the experimental GPU screenshot capture (`screenshotModeGPUCapture`) does less work per layer when it mirrors the window. This cuts main-thread time per captured frame. What is captured and masked is unchanged.
