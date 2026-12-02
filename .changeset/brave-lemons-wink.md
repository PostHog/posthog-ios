---
"posthog-ios": patch
---

Session replay finds the `ph-no-capture`, `ph-no-mask` and `ph-no-rageclick` tokens in accessibility identifiers and labels faster, for ASCII and most non-ASCII labels. This cuts main-thread time per masked snapshot on screens with many views. A label that contains a character which case-folds to ASCII letters (such as ß, ı or the Kelvin sign) still uses the full Foundation search. Matching is unchanged.
