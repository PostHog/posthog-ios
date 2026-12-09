---
"posthog-ios": patch
---

Keep session replay touches that are still waiting to be sent in the crash report, and send them on the next launch, so the replay of a crash shows the tap that caused it. Touches are kept in memory only, with no extra disk writes, and only while the replay is recording (not while it is held for the minimum duration). They are sent only if the next launch still has session replay and touch capture on. Requires crash autocapture (`errorTrackingConfig.autoCapture`).
