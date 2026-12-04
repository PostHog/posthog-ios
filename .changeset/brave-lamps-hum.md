---
"posthog-ios": minor
---

Session replay now reports `$feature_flag_called` for the feature flags in v2 trigger groups, as it already does for the v1 linked flag. On iOS, this applies even when the app does not enable session replay, when the project's replay settings use a feature flag in a trigger group or as the linked flag. This reverses the 4.1.0 behaviour, where trigger groups sent no event. Each flag sends one event per value, whatever the number of groups that use it, and `sendFeatureFlagEvent` can turn it off. Under React Native, the JavaScript SDK now reports the linked flag, so the native SDK sends none for it. A user whose SDK evaluates a group flag now counts as exposed to an experiment on that flag. This adds one event per flag key and value on each app launch. The first report of a launch can carry a cached or bootstrapped value until the `/flags` response arrives.
