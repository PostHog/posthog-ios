---
"posthog-ios": minor
---

`upload-symbols.sh` uploads dSYMs with hog, PostHog's new CLI, when hog 1.0.0 or newer is installed, and falls back to posthog-cli when it isn't, with a warning that posthog-cli is deprecated. hog reads the `POSTHOG_CLI_*` variables a build phase already sets when the matching `HOG_*` variable is unset. See [moving from posthog-cli to hog](https://github.com/PostHog/posthog/blob/master/hog/MIGRATING.md).
