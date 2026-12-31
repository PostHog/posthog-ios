---
"posthog-ios": patch
---

Fix a crash in session replay with `captureMethod = .gpu` when an animation gives a layer a NaN position or bounds, or a Metal layer has NaN or infinite bounds. On Mac Catalyst, a NaN position or bounds stopped recording instead. A layer with a NaN position or bounds is now drawn where its model places it. While that happens inside a window that contains a `ph-no-capture` view or a `postHogMask()`, even one that's covered or off screen, the whole frame is masked. `.standard` now masks the whole frame when a `ph-no-capture` view or a `postHogMask()`, or a view it's in, has a NaN position or bounds, and can for text and images masked by default, instead of leaving the content uncovered. In both modes, a full-screen presented view with a NaN position, bounds, anchor point or translation no longer removes the masks of the screen behind it.
