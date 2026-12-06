---
"posthog-ios": patch
---

Fix a dropped frame every 5 seconds on 120 Hz screens when surveys are enabled: the periodic check for a survey to show now runs off the main thread and reads survey state from disk once per check.
