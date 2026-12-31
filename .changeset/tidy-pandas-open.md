---
"posthog-ios": patch
---

Fix missing cold `Application Opened` event on macOS when `setup()` runs during launch. `NSApplication.isActive` is already true before `didBecomeActiveNotification` is posted, so it no longer seeds the has-become-active state on macOS.
