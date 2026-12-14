---
"posthog-ios": patch
---

Fix a race in GPU session replay where redrawing a partially masked layer before encoding could expose content that moved outside the original mask.
