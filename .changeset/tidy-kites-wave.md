---
"posthog-ios": patch
---

Session replay masking checks each layer's ancestors once per mask walk instead of once per masked view, which shortens the main-thread mask pass on deep view trees.
