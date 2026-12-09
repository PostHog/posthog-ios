---
"posthog-ios": patch
---

Limit each session replay upload to about 0.9 MB of uncompressed JSON, matching posthog-js. Uploads were capped only by snapshot count, so a batch of screenshots could go over a self-hosted instance's default limit of about 1 MB per replay request (PostHog Cloud allows 64 MB), be rejected, and be retried in smaller batches. A single snapshot over the limit is still sent, on its own. A flush still sends up to `maxBatchSize` snapshots, as several uploads, and a flush of events or AI events over the request size limit now sends the rest of its batch the same way instead of waiting for the next flush.
