---
"posthog-ios": patch
---

Session replay now masks sensitive text fields even when they are empty. A field is sensitive when `maskAllTextInputs` is on, it uses secure entry, or it has a sensitive content type such as email or password. Before, an empty field with no placeholder was left unmasked, so autofill that filled it after the masks were measured, but before the screenshot was rendered, could show credentials in the recording. Empty text views with secure entry or a sensitive content type are now masked for the same reason.
