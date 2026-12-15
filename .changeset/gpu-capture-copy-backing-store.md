---
"posthog-ios": patch
---

GPU session replay capture now renders an image copied from a view's backing store instead of the live store, so static drawn content such as React Native text and SVG icons no longer goes blank on screen on iOS 27.
