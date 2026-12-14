---
"posthog-ios": patch
---

Survey eligibility checks and session replay's linked flag and trigger group flags no longer capture `$feature_flag_called`. Reads your app makes through `getFeatureFlag`, `isFeatureEnabled`, and `getFeatureFlagResult` still capture it. This stops internal reads from counting as experiment exposures.
