---
"posthog-ios": patch
---

On iOS 27+, an out-of-memory termination is no longer sent as `$exception` when that process saved no crash context: it never called `setup()` (for example, an app that sets up the SDK only after consent), launched opted out, or had error tracking autocapture off. Previously it was sent with device and SDK properties only. Also, when a live remote config turns on error tracking autocapture after a cached-disabled start, crash reports from that process now carry the current user and properties right away.
