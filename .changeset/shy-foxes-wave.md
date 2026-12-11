---
"posthog-ios": patch
---

Session replay's mask walk now answers its class checks for a view (text, image, web view, React Native, SwiftUI and similar types) once per view class and layer class, instead of once per view. This cuts main-thread time per captured frame on both screenshot capture paths. What is masked is unchanged.
