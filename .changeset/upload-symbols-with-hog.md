---
"posthog-ios": patch
---

`upload-symbols.sh` uploads dSYMs with hog, PostHog's new CLI, and falls back to posthog-cli when hog isn't installed, with a warning that posthog-cli is deprecated. hog reads the `POSTHOG_CLI_*` variables a build phase already sets when the matching `HOG_*` variable is unset, and the script warns to rename them. In CI that supports OIDC, the script suggests uploading with the job's token instead of a personal API key. See [moving from posthog-cli to hog](https://posthog.com/docs/cli/migrating).
