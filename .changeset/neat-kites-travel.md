---
"posthog-ios": patch
---

GPU session replay capture now builds its mirror of the window as plain records and masks those, then makes the layers in one step before the render. Frames stay the same.
