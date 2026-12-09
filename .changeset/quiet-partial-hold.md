---
"posthog-ios": patch
---

Surveys with partial responses enabled no longer send an in-progress `survey sent` event until a question has an answer, so skipping questions before answering anything sends no event.
