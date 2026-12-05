---
"posthog-ios": patch
---

Fix static text and images going blank after the device is locked and unlocked when session replay uses GPU capture: host layers whose drawing a capture shared are redrawn when the app returns to the foreground.
