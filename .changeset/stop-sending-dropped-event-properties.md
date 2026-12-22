---
"posthog-ios": patch
---

Events no longer include properties PostHog does not store: `$active_feature_flags` on captured events and `$feature_flag_bootstrapped_payload` on `$feature_flag_called`. Payload reads are unchanged.
