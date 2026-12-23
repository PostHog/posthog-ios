---
"posthog-ios": minor
---

Add `errorTrackingConfig.captureLowMemoryKills` (default `false`) to report likely out-of-memory terminations on iOS and tvOS before iOS 27. The SDK infers them on the next launch and sends a fatal `OutOfMemory` `$exception` with source `ios.low_memory_kill`. It only works while exception autocapture is on, locally and in the project settings. Out-of-memory reports, including the MetricKit ones on iOS 27+, now include the app's memory footprint, the memory it can still allocate and the memory pressure level at the last memory warning (`$memory_*`, named like the Android SDK's but measured the iOS way).
