---
"posthog-ios": minor
---

`captureAi` now learns the largest AI event PostHog accepts for your project from its responses, and keeps it across launches. The default limit rises from 8 MiB to 12000000 bytes, and `captureAiMaxEventBytes` is now the largest size of serialized properties you want to send, with 64 KiB more allowed for the rest of the event. In 4.x it capped the whole event, so a small value now lets up to 64 KiB more through. PostHog may lower it, and a value above your project's cap is only used until PostHog reports the cap. An event over the limit, or one PostHog refuses for its size, loses its AI content (`$ai_input`, `$ai_output`, `$ai_output_choices`, `$ai_input_state`, `$ai_output_state` and `$ai_tools`) and is sent once more, instead of being dropped.
