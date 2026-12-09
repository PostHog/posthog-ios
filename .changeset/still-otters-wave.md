---
"posthog-ios": patch
---

Session replay GPU capture now masks a layer whose image an app redraws in place (such as a camera preview or a custom renderer) in full when a postHogMask region covers only part of it, so content that moves out from under the mask is no longer uploaded.
