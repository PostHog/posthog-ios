---
"posthog-ios": patch
---

Session replay now reports `$feature_flag_called` for the feature flags in v2 trigger groups, as it already does for the v1 linked flag. This reverses the 4.1.0 behaviour, where trigger groups sent no event. Each flag sends one event per value, whatever the number of groups that use it, and `sendFeatureFlagEvent` can turn it off. A user whose SDK evaluates a group flag now counts as exposed to an experiment on that flag. This adds one event per flag key and value on each app launch. The first report of a launch can carry a cached or bootstrapped value until the `/flags` response arrives.
