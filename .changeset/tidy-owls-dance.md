---
"posthog-ios": patch
---

The session replay and surveys run-loop observer no longer reads `UIApplication.applicationState` on every run-loop cycle. It reads the state once when it starts, then follows the app's background and foreground notifications.
