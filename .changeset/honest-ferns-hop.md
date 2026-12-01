---
"posthog-ios": patch
---

Session replay's linked flag `$feature_flag_called` event now reports the fresh `/flags` response's flag metadata and `$used_bootstrap_value: false`, not the bootstrapped state.
