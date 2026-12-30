---
"posthog-ios": patch
---

Fix a crash in session replay with `captureMethod = .gpu` when an animation gives a layer a NaN position or bounds, or a Metal layer has NaN or infinite bounds. On Mac Catalyst, a NaN position or bounds stopped recording instead. Such an animated layer now shows where its model values place it. Also fix `.standard` replays showing content under a `ph-no-capture` view or a `postHogMask()` whose position or bounds are NaN: the whole frame is masked instead.
