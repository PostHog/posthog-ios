---
"posthog-ios": patch
---

Reduce main-thread work when surveys are enabled: the check for a survey to show, which runs every 5 seconds and could drop frames on 120 Hz screens, now runs off the main thread.
