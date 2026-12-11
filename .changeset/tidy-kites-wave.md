---
"posthog-ios": patch
---

Session replay masking reads layer classes without a lock on the main thread and, within one mask walk, remembers which layers sit under an app-defined layer instead of walking their ancestors again for each masked view.
