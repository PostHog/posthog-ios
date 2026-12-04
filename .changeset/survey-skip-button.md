---
"posthog-ios": minor
---

Optional survey questions now disable Submit until answered and show a separate Skip button, including on questions that auto-submit. Skip submits the same empty response an empty Submit sent before. The Skip label comes from the new `skipButtonText` appearance field (default "Skip"), is translatable through `translations[lang].skipButtonText`, and is exposed on `PostHogDisplaySurveyAppearance`.

UI tests that tap Submit (`posthog.survey.primary-action`) on an unanswered optional question need to tap Skip (`posthog.survey.skip-action`) instead.
