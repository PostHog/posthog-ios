---
"posthog-ios": patch
---

Session replay finds the `ph-no-capture`, `ph-no-mask` and `ph-no-rageclick` tokens in accessibility identifiers and labels faster, which cuts main-thread time per masked snapshot on screens with many views or non-ASCII labels. Matching is unchanged.
