---
"posthog-ios": patch
---

Fix GPU session replay capture uploading masked content when the app redraws a partly masked view right after the capture starts. The capture now keeps the view's pixels from the moment it placed its masks.
