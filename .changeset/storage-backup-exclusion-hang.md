---
"posthog-ios": patch
---

Avoid main-thread hangs on macOS when storage excludes files from backup. Storage writes no longer set `isExcludedFromBackup` on each file; the already-excluded SDK folder covers them. Setup now sets the folder flag only when it is missing. Setting the flag makes a synchronous Spotlight (`mds`) call that could block `setup()`, `register()` and other storage writes for seconds.
