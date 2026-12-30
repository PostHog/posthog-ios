---
"posthog-ios": patch
---

Fix a crash in session replay with `captureMethod = .gpu` when an animation gives a layer a NaN position or bounds, or a Metal layer has NaN or infinite bounds. On Mac Catalyst, a NaN position or bounds stopped recording instead. A layer with a NaN position or bounds is now drawn where its model places it. If it is or contains a `ph-no-capture` view or a `postHogMask()`, the whole frame is masked while the animation runs. `.standard` now masks the whole frame in that case too, and can for text and images masked by default, instead of leaving the content uncovered.
