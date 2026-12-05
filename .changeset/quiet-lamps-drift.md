---
"posthog-ios": patch
---

Session replay's GPU capture now finds the views to mask from the views its mirror already walked, instead of walking the view tree a second time. A view whose recorded children don't match its subviews is walked as before. This cuts main-thread time per captured frame. What is masked is unchanged.
