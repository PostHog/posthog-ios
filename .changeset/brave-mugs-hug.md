---
"posthog-ios": minor
---

Add opt-in session replay network header and body capture via `PostHogSessionReplayConfig.captureNetworkHeaders`, `captureNetworkBodies` (both default `false`, also requiring the matching project settings), `maskCapturedNetworkRequest` with `PostHogCapturedNetworkRequest`, and `PostHogURLSessionDelegate` for forwarding delegate-based `URLSession` response bodies and completion timing.
