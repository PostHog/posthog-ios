---
"posthog-ios": patch
---

Session replay no longer treats react-native-svg vector shapes as images. With `maskAllImages` on, an `RNSVGSvgView` holding any shape (a path, a rect, a circle) was masked whole, so every SVG icon became a black box, and an app with a full-screen decorative SVG behind its content recorded solid black frames. Only an SVG that holds a bitmap (`<Image>`) is masked under `maskAllImages` now, as SwiftUI shapes and SF Symbols already are not. SVG text is still masked under `maskAllTextInputs`, and `ph-no-capture` still masks any SVG.
