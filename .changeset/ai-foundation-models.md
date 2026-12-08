---
'posthog-ios': minor
---

Add the `PostHogAI` library: pass `postHog:` when creating an Apple Foundation Models `LanguageModelSession` to capture its turns as `$ai_generation` events and its tool calls as `$ai_span` events, on iOS 27 and later.
