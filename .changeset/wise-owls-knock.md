---
"posthog-ios": patch
---

Fix `$feature_flag_called` not being sent for a flag read while opted out: the read is now reported on `optIn()` and no longer suppresses later reads.
