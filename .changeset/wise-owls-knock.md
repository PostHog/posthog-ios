---
"posthog-ios": patch
---

Fix `$feature_flag_called` never being sent for a flag that was read while opted out: the read no longer marks the flag as reported, so the first read after `optIn()` sends the event.
