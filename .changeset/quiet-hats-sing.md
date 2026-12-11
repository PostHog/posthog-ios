---
"posthog-ios": patch
---

Session replay masks screenshots at the upload resolution in one pass instead of masking at native resolution and then resampling, which cuts the off-main-thread cost of each masked screenshot. Masks are rounded out to whole pixels, so they still cover everything they covered before.
