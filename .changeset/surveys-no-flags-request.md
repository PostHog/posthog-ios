---
"posthog-ios": patch
---

Surveys no longer request feature flags themselves when remote config is cached and flags aren't, matching Android and React Native. With `preloadFeatureFlags` off, a survey integration installed after remote config loaded, for example after `optIn()`, shows flag-gated surveys only once the app loads flags, for example with `reloadFeatureFlags()`.
