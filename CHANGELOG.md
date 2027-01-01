## Next

## 4.8.0

### Minor Changes

- 7d3351d: Add opt-in session replay network header and body capture via `PostHogSessionReplayConfig.captureNetworkHeaders`, `captureNetworkBodies` (both default `false`, also requiring the matching project settings), `maskCapturedNetworkRequest` with `PostHogCapturedNetworkRequest`, and `PostHogURLSessionDelegate` for forwarding delegate-based `URLSession` response bodies and completion timing.

## 4.7.0

### Minor Changes

- cde34f1: `captureAi` now learns the largest AI event PostHog accepts for your project from its responses, and keeps it across launches. The default limit rises from 8 MiB to 12000000 bytes, and `captureAiMaxEventBytes` is now the largest size of serialized properties you want to send, with 64 KiB more allowed for the rest of the event. In earlier 4.x releases it capped the whole event and defaulted to `8454144`, so a small value now lets up to 64 KiB more through. Its default is now unset (`0`). PostHog may lower it, and a value above your project's cap is only used until PostHog reports the cap. An event over the limit, or one PostHog refuses for its size, loses its AI content (`$ai_input`, `$ai_output`, `$ai_output_choices`, `$ai_input_state`, `$ai_output_state` and `$ai_tools`) and is sent once more, instead of being dropped.

## 4.6.4

### Patch Changes

- 3ba2f67: Fix GPU session replay capture uploading masked content when the app redraws a partly masked view right after the capture starts. The capture now keeps the view's pixels from the moment it placed its masks.

## 4.6.3

### Patch Changes

- 62dfa76: Reduce main-thread work when surveys are enabled: the check for a survey to show, which runs every 5 seconds and could drop frames on 120 Hz screens, now runs off the main thread.

## 4.6.2

### Patch Changes

- e39e63e: Fix a crash in GPU session replay caused by committing `CATransaction`s off the main thread during mirror setup, teardown, and warm-up.

## 4.6.1

### Patch Changes

- 4157636: Fix PostHogAI crediting one turn's tokens to the previous turn, or sending a generation without its messages or tool span, when a busy device reports a Foundation Models session's changes late.

## 4.6.0

### Minor Changes

- 9019352: Add `PostHogSDK.captureAppIntent(_:parameters:_:)` to capture App Intent runs as `$app_action_invoked` events.

### Patch Changes

- 2dfd44c: Survey text without a `textColor` (question, description, close button) is no longer invisible when the device is in dark mode; the contrasting text color is now computed for the color scheme the survey is drawn in.

## 4.5.12

### Patch Changes

- e9dd069: Fix unmasked text appearing blurry in GPU session replay recordings.

## 4.5.11

### Patch Changes

- 75953b6: GPU session replay capture now renders an image copied from a view's backing store instead of the live store, so static drawn content such as React Native text and SVG icons no longer goes blank on screen on iOS 27.

## 4.5.10

### Patch Changes

- 8553fac: On iOS 27+, an out-of-memory termination is no longer sent as `$exception` when that process saved no crash context: it never called `setup()` (for example, an app that sets up the SDK only after consent), launched opted out, or had error tracking autocapture off. Previously it was sent with device and SDK properties only. Also, when a live remote config turns on error tracking autocapture after a cached-disabled start, crash reports from that process now carry the current user and properties right away.

## 4.5.9

### Patch Changes

- 51f032d: Fix session replay blacking out content drawn in front of a large masked view, such as a masked full-screen background image or SVG, with the default capture method.

## 4.5.8

### Patch Changes

- 4aba3ff: Add an internal accessor for the remote network timing setting of session replay, for first-party wrappers.

## 4.5.7

### Patch Changes

- 586e8a3: Swift Package Manager releases now tag the exact version bump commit, even if `main` advances during publishing. No SDK runtime changes.

## 4.5.6

### Patch Changes

- 093fc8c: Survey eligibility checks and session replay's linked flag and trigger group flags no longer capture `$feature_flag_called`. Reads your app makes through `getFeatureFlag`, `isFeatureEnabled`, and `getFeatureFlagResult` still capture it. This stops internal reads from counting as experiment exposures.

## 4.5.5

### Patch Changes

- bbdf74f: Session replay masks screenshots at the upload resolution in one pass instead of masking at native resolution and then resampling, which cuts the off-main-thread cost of each masked screenshot. Masks are rounded out to whole pixels, so they still cover everything they covered before.
- 4bc61a8: Session replay masking reads layer classes without a lock on the main thread and, within one mask walk, remembers which layers sit under an app-defined layer instead of walking their ancestors again for each masked view.

## 4.5.4

### Patch Changes

- ef7b50c: Session replay finds the `ph-no-capture`, `ph-no-mask` and `ph-no-rageclick` tokens in accessibility identifiers and labels faster, for ASCII and most non-ASCII labels. This cuts main-thread time per masked snapshot on screens with many views. A label that contains a character which case-folds to ASCII letters (such as ß, ı or the Kelvin sign) still uses the full Foundation search. Matching is unchanged.
- 9ab82bf: GPU session replay capture now renders and reads back each frame off the main thread. The main thread still mirrors and masks the window, then hands the frame off on its next run-loop turn.
- a8d2958: Session replay checks a view's `ph-no-mask` and `ph-no-capture` tokens with one read and one scan, and the experimental GPU screenshot capture (`screenshotModeGPUCapture`) does less work per layer when it mirrors the window. This cuts main-thread time per captured frame. What is captured and masked is unchanged.
- c343fde: The experimental GPU screenshot capture (`screenshotModeGPUCapture`) reuses its walk of the window for the mask walk: for the app-defined layer check, and on iOS 26 for finding the SwiftUI text, image and drawing-group layers to mask. This cuts main-thread time per captured frame. What is captured and masked is unchanged.
- af7916b: GPU session replay capture now builds its mirror of the window as plain records and masks those, then makes the layers in one step before the render. Frames stay the same.
- 93fe706: The experimental GPU screenshot capture (`screenshotModeGPUCapture`) reads layer properties more cheaply when it copies the window: it skips private layer properties a layer doesn't hold, reads sublayers and contents names without converting them to Swift types, and keeps shape paths without copying them. This cuts main-thread time per captured frame. What is captured and masked is unchanged.
- 1b1171c: Session replay's GPU capture now finds the views to mask from the views its mirror already walked, instead of walking the view tree a second time. A view whose recorded children don't match its subviews is walked as before. This cuts main-thread time per captured frame. What is masked is unchanged.
- 112a8d6: Session replay's experimental GPU screenshot capture (`screenshotModeGPUCapture`) reads the private layer properties it copies with less work per layer. This cuts main-thread time per captured frame by a few percent on screens with many layers. What is captured and masked is unchanged.
- be3d788: Session replay's mask walk now answers its class checks for a view (text, image, web view, React Native, SwiftUI and similar types) once per view class and layer class, instead of once per view. This cuts main-thread time per captured frame on both screenshot capture paths. What is masked is unchanged.
- 70c49e6: Session replay captures on iOS now start just after the app's next display frame is committed, instead of at a time unrelated to the frame. The capture's main-thread work then gets the whole frame interval, which reduces dropped frames on 120 Hz screens. A capture can start up to one frame later than before, and at most 100 ms later when the screen does not update.
- 9feb9ce: The session replay and surveys run-loop observer no longer reads `UIApplication.applicationState` on every run-loop cycle. It reads the state once when it starts, then follows the app's background and foreground notifications.
- 88c785f: GPU session replay capture now makes and removes its mirror layers off the main thread, on the queue that renders them. The main thread only records and masks the window.

## 4.5.3

### Patch Changes

- 81ec4a3: Patch security issues in the protobuf-c copy bundled with crash reporting. Decoding a malformed crash report no longer shifts signed integers out of range or computes a sub-message length that can wrap around. Crash reports are encoded exactly as before. The bundled protobuf-c is compiled in under PostHog-prefixed names, so upgrading protobuf-c in your app could not fix this.

## 4.5.2

### Patch Changes

- 5bd38d4: Surveys with partial responses enabled no longer send an in-progress `survey sent` event until a question has an answer, so skipping questions before answering anything sends no event.
- c07d820: Send session replay touches in batches instead of one `$snapshot` event each. Each event was saved to its own file before upload, so touch-heavy use such as writing with Apple Pencil could push an app past iOS's daily disk-write limit (`MXDiskWriteException`). Batches are sent once touching pauses (0.5 s), at least every 2 seconds while it continues, when the app goes to the background, on `stopSessionRecording()`, and with the next console log or network request. Console logs and network requests are still sent right away, as before, so they don't wait in memory for the batch. Capture is still asynchronous, so a crash immediately after a record can still lose it. Touches still waiting when the session changes are dropped with that session.
- 3a48a94: Send session replay touches that are still waiting in their batch to the replay queue when the app gets a memory warning, so they are not lost if iOS then ends the app for using too much memory. Out-of-memory kills run no crash handler, so the crash report can't keep them. They are written to disk and uploaded with the next upload, at the latest on the next launch.
- 83de362: Limit each session replay upload to about 0.9 MB of uncompressed JSON, matching posthog-js. Uploads were capped only by snapshot count, so a batch of screenshots could be too big for the server, be rejected, and be retried in smaller batches. A single snapshot over the limit is still sent, on its own. A flush still sends up to `maxBatchSize` snapshots, as several uploads, and a flush of events or AI events over the request size limit now sends the rest of its batch the same way instead of waiting for the next flush.
- c4926c7: Keep session replay touches that are still waiting to be sent in the crash report, and send them on the next launch, so the replay of a crash shows the tap that caused it. Touches are kept in memory only, with no extra disk writes, and only while the replay is recording (not while it is held for the minimum duration). They are sent only if the next launch still has session replay and touch capture on. Requires crash autocapture (`errorTrackingConfig.autoCapture`).
- fb19c7c: Session replay GPU capture now masks a layer whose image an app redraws in place (such as a camera preview or a custom renderer) in full when a postHogMask region covers only part of it, so content that moves out from under the mask is no longer uploaded.

## 4.5.1

### Patch Changes

- 46a6e5f: Surveys no longer request feature flags themselves when remote config is cached and flags aren't, matching Android and React Native. With `preloadFeatureFlags` off, a survey integration installed after remote config loaded, for example after `optIn()`, shows flag-gated surveys only once the app loads flags, for example with `reloadFeatureFlags()`.

## 4.5.0

### Minor Changes

- 8e2a97d: Add the `PostHogAI` library: pass `postHog:` when creating an Apple Foundation Models `LanguageModelSession` to capture its turns as `$ai_generation` events and its tool calls as `$ai_span` events, on iOS 27 and later.

## 4.4.2

### Patch Changes

- 9feb12b: Surveys no longer request `/config` themselves when none is cached. With surveys on, no cache and no network, the SDK requested `/config` and `/flags` in a loop without a pause. Surveys now load when the SDK's own `/config` request succeeds, which it retries when the network comes back or the app becomes active.

## 4.4.1

### Patch Changes

- bd5ebaf: Fix static text and images going blank after the device is locked and unlocked when session replay uses GPU capture: host layers whose drawing a capture shared are redrawn when the app returns to the foreground.

## 4.4.0

### Minor Changes

- 338ac4a: Session replay now reports `$feature_flag_called` for the feature flags in v2 trigger groups, as it already does for the v1 linked flag. On iOS, this applies even when the app does not enable session replay, when the project's replay settings use a feature flag in a trigger group or as the linked flag. This reverses the 4.1.0 behaviour, where trigger groups sent no event. Each flag sends one event per value, whatever the number of groups that use it, and `sendFeatureFlagEvent` can turn it off. Under React Native, the JavaScript SDK now reports the linked flag, so the native SDK sends none for it. A user whose SDK evaluates a group flag now counts as exposed to an experiment on that flag. This adds one event per flag key and value on each app launch. The first report of a launch can carry a cached or bootstrapped value until the `/flags` response arrives.

### Patch Changes

- 017df5d: Prefix the two remaining x86_64-only libwebp symbols (`VP8YuvToRgb32_SSE41`, `VP8YuvToBgr32_SSE41`), which caused duplicate symbol link errors in x86_64 builds (Intel or universal macOS, x86_64 simulators) that also link another static libwebp.

## 4.3.0

### Minor Changes

- d8383b3: Optional survey questions now disable Submit until answered and show a separate Skip button, including on questions that auto-submit. Skip submits the same empty response an empty Submit sent before. The Skip label comes from the new `skipButtonText` appearance field (default "Skip"), is translatable through `translations[lang].skipButtonText`, and is exposed on `PostHogDisplaySurveyAppearance`.
  
  UI tests that tap Submit (`posthog.survey.primary-action`) on an unanswered optional question need to tap Skip (`posthog.survey.skip-action`) instead.
  
  A whitespace-only "Other" answer no longer enables Submit, and blank text or empty choice lists (including ones a wrapper SDK such as Flutter passes in) are recorded as unanswered, so they no longer appear as responses or mark a dismissed survey as partially completed.

## 4.2.10

### Patch Changes

- ce6276b: Request the remote config again when the network comes back or the app becomes active after the first request failed, so session replay starts on launches that began offline.

## 4.2.9

### Patch Changes

- 8d75efe: Fix session replay crashing the app while an animation Core Animation can't interpolate runs; frames and touches are skipped until it ends.

## 4.2.8

### Patch Changes

- 00dee6a: Session replay now masks sensitive text fields even when they are empty. A field is sensitive when `maskAllTextInputs` is on, it uses secure entry, or it has a sensitive content type such as email or password. Before, an empty field with no placeholder was left unmasked, so autofill that filled it after the masks were measured, but before the screenshot was rendered, could show credentials in the recording. Empty text views with secure entry or a sensitive content type are now masked for the same reason.
- 7675cc6: Avoid main-thread hangs on macOS when storage excludes files from backup. Storage writes no longer set `isExcludedFromBackup` on each file; the already-excluded SDK folder covers them. Setup now sets the folder flag only when it is missing. Setting the flag makes a synchronous Spotlight (`mds`) call that could block `setup()`, `register()` and other storage writes for seconds.

## 4.2.7

### Patch Changes

- 3d452dc: Fix `$feature_flag_called` never being sent for a flag that was read while opted out: the read no longer marks the flag as reported, so the first read after `optIn()` sends the event.

## 4.2.6

### Patch Changes

- 31abf4f: Keep ingestion inputs (`$geoip_disable`, `$ip`, `$raw_user_agent`, `$host`, `$timezone` and `$cookieless_extra`) and session-initial properties (`$device_type`, `$browser`, `$browser_version`, `$os`, `$viewport_width`, `$viewport_height`, `$current_url` and `$pathname`) on minimal `$feature_flag_called` events whenever the event carries them. Apps that set `disableGeoIp` no longer get GeoIP enrichment on minimal events, and a minimal event that starts a session no longer blanks the session's initial device properties.
  
  Minimal events also keep every campaign and click-id param that posthog-js keeps (`gclsrc`, `dclid`, `gbraid`, `wbraid`, `msclkid`, `twclid`, `li_fat_id`, `igshid`, `ttclid`, `rdt_cid`, `epik`, `qclid`, `sccid`, `oppref`, `bfcid`, `irclid` and `_kx`), plus `locally_evaluated`, `$is_server` and `$release_id`. A session that starts with a flag call keeps its attribution when the app registers those params.

## 4.2.5

### Patch Changes

- 8d0d379: Serialize `Set` and `NSSet` event property values as JSON arrays instead of dropping the property, including when a set is nested inside a dictionary or array

## 4.2.4

### Patch Changes

- d2a635d: `upload-symbols.sh` uploads dSYMs with hog, PostHog's new CLI, and falls back to posthog-cli when hog isn't installed, with a warning that posthog-cli is deprecated. hog reads the `POSTHOG_CLI_*` variables a build phase already sets when the matching `HOG_*` variable is unset, and the script warns to rename them. In CI that supports OIDC, the script suggests uploading with the job's token instead of a personal API key. See [moving from posthog-cli to hog](https://posthog.com/docs/cli/migrating).

## 4.2.3

### Patch Changes

- 48072ee: Session replay's linked flag `$feature_flag_called` event now reports the fresh `/flags` response's flag metadata and `$used_bootstrap_value: false`, not the bootstrapped state.

## 4.2.2

### Patch Changes

- 9ae36f2: Add a `PostHogInternal` SPI flush that waits for the request, so the PostHog React Native plugin no longer resends a fatal JS exception on the next launch.

## 4.2.1

### Patch Changes

- b1befad: Expose the SDK's gzip helper to the PostHog React Native plugin through the `PostHogInternal` SPI, so React Native capture requests are compressed with the same code.

## 4.2.0

### Minor Changes

- d41a371: Session replay turns on text and image masking when the project's mobile masking setting asks for it. The setting can only add masking, never remove it. Flutter apps get this once posthog-flutter reads the resolved masking flags.

## 4.1.3

### Patch Changes

- ec6ebb3: Fix session replay screenshots dropping the app screen while a window such as React Native's `Alert` is shown above it.

## 4.1.2

### Patch Changes

- ab3a700: Remove the empty `NSPrivacyAccessedAPITypes` key from the bundled crash reporter's privacy manifest, since Apple treats an empty array there as invalid and the crash reporter uses no required-reason APIs

## 4.1.1

### Patch Changes

- e483351: Session replay no longer starts the console log and network plugins while the recorder is off, for example when a session is sampled out or waiting for an event trigger. Stopping replay, opting out, or closing the SDK now stops any plugins left running.

## 4.1.0

### Minor Changes

- 9bf7ed2: Support session replay v2 trigger groups from remote config
  
  Session replay sampling now handles negative hashes like posthog-js, so a session gets the same sampling decision on mobile and web

## 4.0.11

### Patch Changes

- 870259f: Fix an app hang where the main thread waited for `setup()` to finish when it ran off the main thread (as in React Native) and remote config or feature flags loaded meanwhile, and stop session replay looking up two iOS 26-only SwiftUI class names on earlier iOS versions

## 4.0.10

### Patch Changes

- 93ef04d: Fix a crash on iOS 27.2 in apps built with Xcode 27.2 when session replay, surveys, or crash reporting are enabled.

## 4.0.9

### Patch Changes

- b31d239: Show the current screen name in session replay after navigating to a screen of the same size. The replay kept the screen name of the first frame until the window size changed.

## 4.0.8

### Patch Changes

- ba9fa9e: Fix main-thread hangs on tap when rage-click detection is enabled, most noticeable in large React Native apps.

## 4.0.7

### Patch Changes

- 414765b: Send a session replay frame or touch with the session it was captured in, or drop it. On a busy device a frame or touch could be sent late under a newer session, or after recording stopped, and that session could miss its first full snapshot. A new session's first buffered snapshots are also no longer lost when the previous session's buffer is cleared.

## 4.0.6

### Patch Changes

- 890bd64: Apply the survey's `appearance.fontFamily` in the built-in survey UI. The first family of the CSS font list is used when it's installed on the device, keeping each element's size, weight and Dynamic Type scaling; `inherit`, `system-ui`, empty values and unavailable fonts keep the system font.

## 4.0.5

### Patch Changes

- 7db331f: Keep the background colour of enclosing views under a `postHogMask()` region and draw SwiftUI text `*` rows in grey when `captureMethod` is `.gpu`, so masked text no longer uploads as a solid black box; colours belonging to the masked view itself stay black.

## 4.0.4

### Patch Changes

- f10aeb4: Fix GPU session replay capture showing content drawn over a `ph-no-capture` view, such as the text of a React Native `View` tagged `ph-no-capture`, which is now a solid black block as on the default capture path.
- 4ad26ec: Mask the text of a `CATextLayer` under a `postHogMask()` extent with `captureMethod = .gpu`. Its glyphs were uploaded readable.

## 4.0.3

### Patch Changes

- 9e2ba68: Draw masked text in a newly presented alert, sheet or screen as `*` on its first capture with `captureMethod = .gpu`, instead of showing placeholder bars for a few seconds.
- 370574f: Drop the `$sdk_debug_replay_*` and `$sdk_debug_session_start` keys from events while session replay is off locally or remotely; `$recording_status` stays

## 4.0.2

### Patch Changes

- 4285e5b: Only attach `$sdk_debug_pending_queue_size` once the event queue reaches `flushAt`, so healthy queues no longer add it to every event

## 4.0.1

### Patch Changes

- 58b9065: Fix GPU session replay capture showing masked React Native New Architecture text as blank space instead of `*` rows.

## 4.0.0

### Major Changes

- 0dbc224: To upgrade to posthog-ios 4.0.0 from 3.x.x, follow the [migration guide](https://github.com/PostHog/posthog-ios/blob/main/MIGRATION.md).
  
  - **Breaking:** stop publishing to CocoaPods. Install with Swift Package Manager (3.x.x versions stay on CocoaPods)
  - **Breaking:** raise minimum deployment targets to iOS and Mac Catalyst 15.0, macOS 12.0, tvOS 15.0 and watchOS 10.0
  - **Breaking:** require Xcode 26 or later (`swift-tools-version` 6.2)
  - **Breaking:** always record session replay as masked screenshots, which shows custom-drawn content and uses more bandwidth and CPU than wireframes. Remove `screenshotMode` assignments and mask sensitive content with `postHogMask()` or `ph-no-capture`
  - **Breaking:** pass a `PostHogFeatureFlagsLoaded` to the `reloadFeatureFlags(_:)` callback. Use `{ result in ... }` or `{ _ in ... }`
  - **Breaking:** mark `reloadFeatureFlags(_:)`, `setBeforeSend(_:)`, `getAnonymousId`, `pushIdentityProvider` and `logSanitizer` callbacks `@Sendable`, fixing a crash in Swift 6 apps
  - **Breaking:** rename `PostHogLogLevel` to `PostHogConsoleLogLevel` and `PostHogLogEntry` to `PostHogConsoleLogEntry`
  - **Breaking:** return `nil` instead of the raw string for a malformed, empty or whitespace-only feature flag payload
  - **Breaking:** treat a feature flag whose variant is an empty string as disabled in `isFeatureEnabled`, `getFeatureFlagResult(_:).enabled`, `PostHogFeatureFlagsLoaded` and `$active_feature_flags`
  - **Breaking:** stop decoding string payloads in `PostHogBootstrapConfig.featureFlagPayloads` a second time, so a bootstrapped `"123"` stays a `String`
  - **Breaking:** delete events still queued on disk by a 2.x.x SDK instead of sending them, and ignore a top-level `$set` and `message_id` in queued events
  - **Breaking:** remove `version` and `build` from `Application Installed`, `Application Updated` and `Application Opened` events. Use `$app_version` and `$app_build`
  - **Breaking:** remove `PostHogConfig.apiKey`, `PostHogConfig(apiKey:)` and `PostHogConfig(apiKey:host:)`. Use `projectToken`, `PostHogConfig(projectToken:)` and `PostHogConfig(projectToken:host:)`
  - **Breaking:** remove `PostHogConfig.propertiesSanitizer` and `PostHogPropertiesSanitizer`. Use `setBeforeSend(_:)`
  - **Breaking:** remove `PostHogConfig.evaluationEnvironments`. Use `evaluationContexts`
  - **Breaking:** remove the no-op `PostHogConfig.remoteConfig` and `PostHogSessionReplayConfig.maskPhotoLibraryImages` options
  - **Breaking:** remove `PostHogSDK.getFeatureFlagPayload(_:)`. Use `getFeatureFlagResult(_:sendFeatureFlagEvent:)?.payload`
  - **Breaking:** remove `PostHogSessionReplayConfig.debouncerDelay`. Use `throttleDelay`
  - **Breaking:** remove background screenshot capture (`PostHogSessionReplayConfig.screenshotModeBackgroundCapture`), which rendered off the main thread, so a frame could show content that had moved away from its mask. Delete the assignment, or use `captureMethod = .gpu`
  - **Breaking:** replace `PostHogSessionReplayConfig.screenshotModeGPUCapture` with `captureMethod`. Use `captureMethod = .gpu`
  - **Breaking:** remove the `PostHogSDK.didReceiveFeatureFlags` notification. Use `onFeatureFlags(_:)`
  - **Breaking:** remove `PostHogDataMode.cellular`. Use `.any`
  - **Breaking:** move `postHogSdkName`, `postHogVersion`, `PostHogConfig.snapshotEndpoint`, `PostHogSessionManager`, `PostHogStorageManager`, `PostHogConfig.storageManager`, `dateToMillis(_:)` and `imageToBase64(_:_:)` behind `@_spi(PostHogInternal)`. Use `PostHogSDK` session and identity methods
  - **Breaking:** remove `toISO8601String(_:)`, `toISO8601Date(_:)`, `sanitizeDictionary(_:)`, `deleteSafely(_:)`, `postHogiOSSdkName`, `Gzip`, `GzipError`, `CompressionLevel`, `ReachabilityError`, `ReachabilityChangedNotification`, `UIColor.init(hex:)` and `UIColor.hexDescription(_:)` from the public API
  - **Breaking:** send analytics events to capture V1 (`/i/v1/analytics/events`) with the project token in an `Authorization: Bearer` header, replacing any `Authorization` from `requestHeaders`. Update your reverse proxy to serve this path
  - **Breaking:** follow only 307 and 308 redirects to the same origin as `host`, at most 5 times, and drop events on any other redirect
  - **Breaking:** drop an event whose distinct ID is over 200 UTF-8 bytes instead of shortening the ID
  - **Breaking:** disable the SDK at setup when `projectToken` is a personal API key (`phx_...`). Use your project token (`phc_...`)
  - **Breaking:** pause sending for at most 30 seconds on `Retry-After`, including session replay and logs
  - **Breaking:** send `$process_person_profile`, `$cookieless_mode`, `$ignore_sent_at` and `$product_tour_id` as capture options, so PostHog drops an event whose option value it can't read
  - **Breaking:** let registered super properties override SDK properties such as `$os`, and let super and event properties override `$is_identified`, `$process_person_profile`, `$geoip_disable` and the session replay debug values
  - Ignore a registered `$process_person_profile` or `process_person_profile` option on `$identify`, `$create_alias`, `$merge_dangerously`, `$groupidentify`, `$set` and `$set_once`, so a registered `false` doesn't stop identifying users
  - **Breaking:** fill `$lib` and `$lib_version` as a pair after your properties, so a `$lib` you pass without `$lib_version` is sent without one and a `$lib_version` without `$lib` is replaced
  - **Breaking:** let `userProperties`, `userPropertiesSetOnce` and `groups` win key by key over `$set`, `$set_once` and `$groups` passed in the same call's properties
  - **Breaking:** rename `maxRetries` to `pushNotificationSubscriptionMaxRetries`
  - **Breaking:** send `$session_id` and `$window_id` as top-level `session_id` and `window_id` fields, and drop a value that isn't a string
  - **Breaking:** omit event properties whose value is `NSNull` or a `nil` optional, including in nested dictionaries and dictionaries inside arrays, instead of sending them as `null`. `null` array elements and `$set`, `$set_once` and `$group_set` values are still sent
  - **Breaking:** let PostHog drop an event whose name is over 200 UTF-8 bytes, or whose distinct ID is empty or whitespace-only, instead of rejecting the whole batch
  - **Breaking:** retry a capture request that gets a 404 and keep its events queued, with no fallback to `/batch`, and stop retrying 3xx responses
  - **Breaking:** with `debug` on, log capture failures as one line per batch with counts and PostHog's drop reasons, and stop logging each queued event and PostHog's response body. Update log-based alerts
  - **Breaking:** change `$locale` to the device's preferred language with its region, such as `de-CH` instead of `de`. Filter on `$app_language` for the language the app shows
  - **Breaking:** mark error tracking stack frames from frameworks other than your app as not in-app by default. Append your own dynamic frameworks to `errorTrackingConfig.inAppIncludes` (assigning it drops your app's own entries), or set `inAppByDefault = true` for the 3.x.x behavior. Some existing error tracking issues may open as new issues after upgrading
  - Add per-event capture options with `capture(..., timestamp:options:)` and `PostHogEvent.options`, also accepted by `screen`, `identify`, `setPersonProperties`, `alias`, `group` and `captureException`
  - Add `captureAi(...)` to send AI events such as `$ai_generation` to `/i/v1/ai/events`, tuned with `captureAiCompression`, `captureAiMaxQueueSize`, `captureAiTimeout` and `captureAiMaxEventBytes`
  - Add the `$app_language` property with the language the app displays, and `setAppLanguage(_:)` to set it when the app translates some other way
  - `screenshotScale` is no longer experimental
  - Add `SessionReplay`, `CrashReporting` and `Surveys` Swift package traits (on by default) that remove the feature and its public API when turned off
  - Add `isFeatureEnabled(_:defaultValue:)` and `isFeatureEnabled(_:defaultValue:sendFeatureFlagEvent:)` to return a default you choose when a flag has no value
  - Add `PostHogSDK.setSdkName(_:version:)` behind `@_spi(PostHogInternal)`, exposed to Objective-C so wrapper SDKs that can't assign `postHogSdkName` and `postHogVersion`, such as Kotlin Multiplatform, can report their own name and version
  - Add `registerOptionsForWrapper(_:)` and `unregisterOptionsForWrapper(_:)` behind `@_spi(PostHogInternal)` so wrapper SDKs can register capture options sent with every event
  - Add compile errors that name the replacement, with an Xcode fix-it for renames, when Swift code uses most removed or renamed 3.x.x APIs
  - Change the wait after a failed send to double from 1 second up to 30 seconds with jitter, for events, session replay and logs
  - Change network reachability detection to `NWPathMonitor`, so a path needing user action counts as reachable, queues pause while cellular data is off for the app, and early events may omit `$network_wifi` and `$network_cellular`
  - Change the replay screen name to the visible screen, reporting the view name for SwiftUI screens and no longer using a plain `UIViewController`'s `title`
  - Cap analytics batches at 5 MiB per request and send a larger event on its own
  - Drop an event with an empty name before sending it, including one `beforeSend` renames to `""`
  - Ignore `identify` with a whitespace-only distinct ID
  - Send a nested dictionary's number and boolean keys as strings instead of dropping the whole dictionary
  - Use the current distinct ID for an empty or whitespace-only `distinctId` argument
  - Give each capture its own UUID, even when `beforeSend` returns an event kept from an earlier call
  - Print a warning, also without `debug`, when `setup` leaves the SDK disabled because `projectToken` is empty or a personal API key
  - Fix session replay recording nothing for apps whose window root is a SwiftUI view
  - Fix secure-entry text fields being unmasked inside a `postHogNoMask()` or `ph-no-mask` subtree

### Patch Changes

- 0dbc224: Stop sending a plain `UIViewController`'s `title` as the session replay screen name for frames captured through the Flutter native-screen bridge, matching other replay frames.

## 3.98.2

### Patch Changes

- cba7829: Reduce the main-thread cost of the screenshot-mode session replay mask walk by checking each view class for Compose Multiplatform once instead of on every capture.
- 8cace5e: Reduce main-thread time per GPU session replay capture by measuring a masked view's rect only when the capture paints that rect, instead of for every masked view during the mask walk.

## 3.98.1

### Patch Changes

- b287632: Reduce main-thread hangs in screenshot-mode session replay during fast scrolls and animations. The motion renderer now draws at upload resolution instead of native screen resolution. After each motion render, the SDK skips motion frames for 19 times that render's duration, so the motion renderer uses at most about 5% of the main thread. Settled frames still capture as before.

## 3.98.0

### Minor Changes

- 074201f: Fix `captureException` stack traces starting in PostHog's own code instead of the line that called it when the SDK is statically linked into the app, such as with Swift Package Manager. Errors sent with `captureException` from these apps are grouped into new issues after upgrading; crashes and events with a custom `$exception_fingerprint` are not affected

### Patch Changes

- 6e79feb: Mask Compose Multiplatform views whole in session replay when `maskAllTextInputs` or `maskAllImages` is on, as for web views, since the SDK can't find the text fields, text and images Compose draws inside them

## 3.97.2

### Patch Changes

- aad5e7a: Fix missing cold `Application Opened` event when `setup()` runs before UIKit creates the shared app, for example in a SwiftUI `App.init`.
- 595f987: Fix a crash when the iPad print panel appears with screen views, autocapture, rage clicks or session replay on. The print panel claims to be a `UISplitViewController` but does not implement its API, so screen lookup now only reads real split views as one

## 3.97.1

### Patch Changes

- 7dd82ef: Keep tracking foreground and background transitions after `reset()`. Previously `reset()` unsubscribed the session manager from app lifecycle and UI events, so sessions stopped clearing in the background, or were never created again after a reset in the background, until the app restarted.
- 97ea8d3: Keep a masked label whose text was just cleared, and a masked image view whose image was just cleared or replaced, masked in session replay until the screen updates
- 97ea8d3: Fix a crash in screenshot session replay when the app uses a Swift `CALayer` subclass that doesn't implement `init(layer:)`. While the app shows a custom `CALayer` subclass, replay may skip frames during fast scrolling, and masks the whole screen while a masked view's custom-layer ancestor animates.
- 78e6184: Fix `Application Opened` sometimes missing `$session_id` after the app spent more than 30 minutes in the background: lifecycle subscribers now run in subscription order, so the session manager starts the new session before the event is captured.

## 3.97.0

### Minor Changes

- 13bd1ae: Add the experimental `screenshotModeGPUCapture` session replay option, which renders screenshots on the GPU to cut the main-thread cost of each capture.

## 3.96.2

### Patch Changes

- d401bd7: With `screenshotModeBackgroundCapture` on, session replay masks drifting content over the position its pixels can trail to, and skips frames captured while the screen scrolls or animates, or while a masked cell is recycled, instead of uploading them with misaligned masks.

## 3.96.1

### Patch Changes

- b692550: Treat failed detailed feature flag records as unavailable instead of serving their placeholder values or payloads, including previously persisted placeholders. Preserve successful cached results on response-wide errors and retain failed-read evaluation diagnostics across restarts.

## 3.96.0

### Minor Changes

- 86bb436: Support survey cancel events to clear unconsumed activation and cancel the built-in popup delay before display. Already-visible surveys and presentations owned by custom survey delegates remain active.

## 3.95.0

### Minor Changes

- 8cfbaef: Honor survey appearance.position instead of always presenting a bottom sheet, and expose the configured position to custom survey renderers.

## 3.94.4

### Patch Changes

- 32f78c6: Draw session replay screenshots in the screen's own color space, so a capture on a wide-gamut screen no longer converts every pixel on the main thread. The conversion now happens off the main thread on the replay queue: a resized or masked screenshot is redrawn in device RGB, and an image that reaches the WebP encoder in a wide gamut, such as a native-resolution screenshot with nothing to mask, is converted to sRGB. The WebP encoder is shared, so wide-gamut images in wireframe mode and from `imageToBase64` are converted to sRGB too, and upload in their true colors instead of having their Display P3 values read as sRGB. The JPEG fallback does not convert.

## 3.94.3

### Patch Changes

- 6d7e886: A `/flags` load still in flight when `reset()` runs no longer writes the previous user's flags into the cache, calls `onFeatureFlags` listeners, posts `didReceiveFeatureFlags`, or is replayed to a listener registered later. The reload `reset()` starts still runs, and a `reloadFeatureFlags` callback waiting on the dropped load is called when that reload finishes.

## 3.94.2

### Patch Changes

- 2856428: Fix surveys so `seenSurveyWaitPeriodInDays` counts from when a survey was shown rather than when it was closed, and a survey closed before it appears (for example during `surveyPopupDelaySeconds` or after `reset()`) is no longer marked seen or reported as `survey dismissed`.

## 3.94.1

### Patch Changes

- 9e17a63: A crash report written by the native crash reporter after `optOut()` is no longer sent as `$exception` after the next `optIn()`. The native crash handler cannot be removed once installed, so at opt-out the SDK replaces the crash context with an opted-out marker and drops a pending report that carries it. A crash recorded while opted in is still delivered after `optIn()`. Reports written by SDK versions before this change carry no marker and are still sent. Out-of-memory terminations reported through MetricKit on iOS 27 are not covered by this change.
- 9e17a63: On iOS 27+, an out-of-memory termination recorded after `optOut()` is no longer sent as `$exception` after the next `optIn()`. One from a session that was opted in is still delivered, and one with no saved context carries no consent signal and is still sent.

## 3.94.0

### Minor Changes

- d927501: Session replay and surveys no longer swizzle `UIView.layoutSublayers(of:)`. Capture is now scheduled from an observer on the main run loop, and session replay skips rendering while the screen keeps producing identical frames. Wireframe mode now skips unchanged frames too, so idle screens send fewer `$snapshot` events. Surveys no longer require swizzling, so apps that set `enableSwizzling` to `false` now get surveys instead of having the integration skipped.

## 3.93.6

### Patch Changes

- 9551567: Fix session replay recording touches inside views masked with `ph-no-capture` or `postHogMask()`. These touches are now dropped. Touches on views masked only by `maskAllTextInputs` or `maskAllImages` are still recorded.

## 3.93.5

### Patch Changes

- d10bb5f: Stop emitting `$feature_flag_called` for survey flags whose keys start with `survey-targeting-`, matching the browser SDK while preserving usage tracking for ordinary linked flags.

## 3.93.4

### Patch Changes

- 0ccda7e: A `beforeSend` hook that calls `reset()` or `identify()` no longer gives the event's `userProperties` to the next user's feature flag evaluation.

## 3.93.3

### Patch Changes

- 23cf425: Skip a session replay screenshot when `drawHierarchy` reports it could not render the window, instead of uploading a blank frame.
- 23cf425: Clear the session replay screenshot bitmap before drawing, so a failed or partial render can no longer upload leftover memory in a snapshot.
- 6af1bbd: Update the user's identity and reload feature flags when `identify()` is called while opted out, matching the other PostHog SDKs. No events are captured while opted out.

## 3.93.2

### Patch Changes

- c6057bc: Fix missing background events and incorrect cold opens after late setup or opt-in.

## 3.93.1

### Patch Changes

- 9b7e911: Fix `screenshotMode` session replay leaving masked content visible where it is drawn outside its view (unclipped images, layer shadows, button titles) and image attachments in text unmasked when `maskAllImages` is on.

## 3.93.0

### Minor Changes

- 02e113e: Add an experimental `sessionReplayConfig.screenshotScale` option that sets session replay screenshot resolution as a fraction of the screen's native resolution. Left unset, screenshots stay at one pixel per point.

### Patch Changes

- 02e113e: Keep small text readable in downsized session replay screenshots by resampling them with smoothing instead of nearest-neighbour.

## 3.92.7

### Patch Changes

- 047ccee: Upload session replay screenshots at one pixel per point whether or not the frame has masks, instead of at the screen's native scale for unmasked frames.

## 3.92.6

### Patch Changes

- 707d3b2: Mask the whole rect of a `ph-no-capture` view in session replay screenshots, including a view that fills the window.
- 05c1201: Fix screenshot session replay masks leaving the corners of each masked area visible; masks now cover the full rectangle.

## 3.92.5

### Patch Changes

- 91dffb3: Mask SwiftUI `.drawingGroup()` and `Canvas` content in screenshot session replay when `maskAllTextInputs` or `maskAllImages` is enabled. Previously, text and images in a drawing group or Canvas were uploaded unmasked. This also masks Swift Charts, which draw through the same surface; apply `postHogNoMask()` to a chart to keep it visible.

## 3.92.4

### Patch Changes

- 6c921e2: Mask a `UIImageView` in session replay when any of its `image`, `highlightedImage`, `animationImages` or `highlightedAnimationImages` is not an SF Symbol or asset-catalog image. Before, only `image` was checked, so an animating or highlighted image view could be recorded unmasked even with `maskAllImages` on.

## 3.92.3

### Patch Changes

- 40b7495: Keep a session recording that an event trigger started when remote config updates the event triggers, such as the first `/config` fetch after launch, matching posthog-js and posthog-android
- 0987066: Restart session replay on `optIn()` in a new session whenever the app wanted it on at `optOut()`: `sessionReplay` is enabled or the app called `startSessionRecording()`, and it didn't call `stopSessionRecording()` since. This includes a recording started with `sessionReplay` disabled and one held by an event trigger or sampling, which are checked again for the new session. Also keep integrations in step with consent when `optIn()` and `optOut()` run concurrently

## 3.92.2

### Patch Changes

- 9091129: Stop exception autocapture from starting while the SDK is opted out, when a remote config that enables it arrives after `optOut()`. A later `optIn()` also no longer skips installing the other integrations.

## 3.92.1

### Patch Changes

- 12de246: Start session replay in a new session when `optIn()` is called, and keep it stopped if the app had called `stopSessionRecording()` before `optOut()`

## 3.92.0

### Minor Changes

- d4ea175: Change properties passed to `capture()` and the other event methods to override registered super properties and SDK context properties such as `$app_version`, `$os_name` and `$lib`, and a group passed in `groups:` to override a group set with `group()`, matching posthog-android and posthog-js. If you relied on the registered or SDK value winning, stop passing the conflicting key per event; `$is_identified`, `$process_person_profile`, `$geoip_disable`, `$recording_status` and `$sdk_debug_*` properties are still set by the SDK.

### Patch Changes

- 5d2a98b: Send queued events, session replay snapshots, and logs when `close()` is called instead of holding them until the next SDK setup
- f524e31: Keep `$referring_domain` and registered UTM/click-id super properties on minimal `$feature_flag_called` events
- 4257154: Ignore `group(type:key:)` calls with an empty `type` or `key`. Previously they stored the empty group on later events and sent an invalid `$groupidentify`; now the call does nothing and logs a debug message
- ea22826: Fix `errorTrackingConfig.ignoredExceptionTypes` not dropping matching `$exception` events on watchOS and visionOS
- 4708ca1: Cap how long a `Retry-After` response header can pause log uploads at 5 minutes.
- 8ad4249: Fix `$recording_status` reporting `active` after a backgrounded session times out, while `isSessionReplayActive()` returns `false`
- 0aa4af5: Send already recorded session replay snapshots when `stopSessionRecording()` is called instead of holding them until the next flush

## 3.91.2

### Patch Changes

- c61cbdc: Retry feature flag requests after DNS, TLS handshake, and no-internet failures, in addition to timeouts and lost connections

## 3.91.1

### Patch Changes

- 95f7173: Fix `$exception` event metadata: link chained errors with `exception_id`/`parent_id`, cap the chain at 50 entries, add `$exception_source` to crash and out-of-memory reports, and stop `captureException` properties from overriding `$exception_list` and `$debug_images`
- 7c51382: Drop log attributes with an empty key instead of sending them

## 3.91.0

### Minor Changes

- f5cbe87: Add `$app_build_xcode` and `$app_build_sdk` properties to `Application Installed` and `Application Updated` events with the Xcode version and SDK the host app was built with

## 3.90.2

### Patch Changes

- 9add537: Start the survey wait period when a survey shows, so a restart before close does not skip it

## 3.90.1

### Patch Changes

- 8b793c5: `screen(_:properties:)` records the screen title as `$screen_name` again when `properties` also contains `$screen_name`, as it did before 3.59.0.

## 3.90.0

### Minor Changes

- 2a92154: Deprecate `PostHogDataMode.cellular`. It has always behaved the same as `.any`, so use `.any` instead. It will be removed in 4.0.

## 3.89.2

### Patch Changes

- 899b72a: Keep `$recording_status`, the replay trigger statuses and the replay buffer length on every captured event. Add the remaining `$sdk_debug_*` session replay properties and `$sdk_debug_session_start` only to SDK events (names starting with `$`, excluding `$feature_flag_called` and `$snapshot`), at most once every 30 seconds. Remove `$sdk_debug_current_session_duration` and `$sdk_debug_replay_throttle_delay_ms`.

## 3.89.1

### Patch Changes

- 92f1abe: Remove the `RCTFatalException` default from `errorTrackingConfig.ignoredExceptionTypes` and correct its documentation. The default never matched the exception React Native raises for a fatal JS error, which is named `"RCTFatalException: <message>"`, so it filtered nothing. The option now defaults to `[]`. The PostHog React Native plugin removes these duplicates where it can (old architecture, and new architecture on React Native 0.83.5+ / 0.85+). On earlier new-architecture versions a native `SIGABRT` duplicate can still appear. If your app relied on filtering an exception named exactly `RCTFatalException`, add it back with `config.errorTrackingConfig.ignoredExceptionTypes = ["RCTFatalException"]`.

## 3.89.0

### Minor Changes

- aca7e84: Add `PostHogSDK.onFeatureFlags(_:)` to run a callback on the main thread whenever feature flags load or change, including from bootstrap values. The callback receives a `PostHogFeatureFlagsLoaded` with the enabled flag keys, their values and whether loading failed, and runs shortly after you register if flags have already loaded. Call `unsubscribe()` on the returned `PostHogFeatureFlagsSubscription` to stop listening.

## 3.88.2

### Patch Changes

- 9deadc5: Discard session replay screenshots while the system camera picker is open to avoid an iOS CameraUI layer-copy crash. Screenshot capture resumes after the camera is dismissed.
- ae6063c: Split session replay uploads at session or distinct ID changes so queued snapshots retain their session and identity attribution. Send the boundary-separated groups within a flush's batch limit sequentially without waiting for another flush trigger.

## 3.88.1

### Patch Changes

- 1557aac: Fix surveys with a question type this SDK version can't display getting stuck on an empty sheet after the last answer; such surveys are now skipped.

## 3.88.0

### Minor Changes

- b3e7772: Add the `disableGeoIp` config so an app can opt out of server-side GeoIP enrichment. When enabled, captured events carry `$geoip_disable` and feature flag requests send `geoip_disable`, so the server doesn't infer the user's location from their IP address.

## 3.87.0

### Minor Changes

- a60a2b0: Deprecate APIs that PostHog 4.0 hides or removes, and announce iOS 15 as the minimum iOS version in 4.0.
  
  Becoming SDK-internal in 4.0 (wrapper SDKs can keep using them by importing PostHog with `@_spi(PostHogInternal)`):
  
  - `PostHogSessionManager.shared` and `setSessionId(_:)`: use `PostHogSDK.getSessionId()`, `startSession()` and `endSession()`.
  - `dateToMillis(_:)` and `imageToBase64(_:_:)`
  
  Removed from the public API in 4.0:
  
  - `UIColor.hexDescription(_:)`
  
  These also change in 4.0 but show no deprecation warning in 3.x, because the SDK uses them internally:
  
  - Becoming SDK-internal: `postHogSdkName`, `postHogVersion`, `PostHogConfig.storageManager` and `PostHogConfig.snapshotEndpoint`.
  - Removed from the public API: `toISO8601String(_:)`, `toISO8601Date(_:)`, `sanitizeDictionary(_:)`, `deleteSafely(_:)`, `postHogiOSSdkName`, `UIColor.init(hex:)`, `Gzip`, `GzipError`, `CompressionLevel` and `ReachabilityError`.
  
  PostHog 4.0 raises the minimum iOS deployment target from 13.0 to 15.0. The macOS, tvOS, watchOS and visionOS minimums are unchanged.

## 3.86.3

### Patch Changes

- 35a5caa: Fix automatic screen views capturing duplicate or wrongly named `$screen` events, such as SwiftUI's `_UnaryViewAdaptor<EmptyView>` placeholder, when the device is rotated, folded or unfolded. A screen that appears again without the visible screen changing is no longer captured twice, so navigating inside a split view that shows several columns no longer repeats the split view's `$screen` event. To track the screens inside a column of such a split view, call `screen()` manually.
- edd15c0: Complete a survey when the last question's branching is `next_question`, or when response-based branching has no match for the answer. The survey no longer stays on that question after it is answered.

## 3.86.2

### Patch Changes

- 9dec867: Keep nested dates and URLs when sanitizing event properties. A `Date` or `URL` inside a dictionary or array is converted the same way as a top-level value, and the surrounding fields are no longer dropped with it.

## 3.86.1

### Patch Changes

- f0d1260: Fix `sessionReplay = false` so remote config loads, event triggers and session changes no longer restart a recording the app stopped with `stopSessionRecording()`; a manual `startSessionRecording()` keeps recording into new sessions until the app stops it, matching Android
- 509140d: Stop session replay when the project is over its mobile session replay quota. The SDK now treats `quotaLimited: ["mobile_recordings"]` in remote config the same as `sessionRecording: false`.

## 3.86.0

### Minor Changes

- b3b42e2: Add `$hinge_status` (`closed`, `partially_open` or `fully_open`) to events on foldable iPhones running iOS 27.1 or later, in apps built with Xcode 27.1 or later.

### Patch Changes

- e897380: Fix survey sheets being sized against the device's main screen instead of the app's window, which could show a sheet at half height or too tall to fit on foldables and in resizable iPad windows.

## 3.85.3

### Patch Changes

- b3b6ee4: Fix apps with Apple's Enhanced Security capability being killed at launch when error tracking autocapture is enabled.

## 3.85.2

### Patch Changes

- 25b5a4b: Fix session replay keeping the original screen size after the app's window is resized, such as when it rotates or a foldable iPhone is folded or unfolded.

## 3.85.1

### Patch Changes

- 08290dc: Fix a deadlock when session replay is linked to a feature flag. The `$feature_flag_called` capture now runs after `sessionReplayLock` is released, so setup and replay config can no longer wait on each other.

## 3.85.0

### Minor Changes

- 0e299d4: Report out-of-memory terminations as `$exception` events on iOS 27 and later via MetricKit, when error tracking autocapture is enabled. Apps built with Xcode 26 or earlier don't include it.

## 3.84.1

### Patch Changes

- ec8580d: Fix `$screen_width` and `$screen_height` going stale when the app window resizes (foldables, Stage Manager, iPad split view), and report the window's actual size on rotation in orientation-locked apps.

## 3.84.0

### Minor Changes

- 932cf93: Add the `compression` config so an app can send request bodies uncompressed, e.g. when a managed work profile alters the compressed body in transit.

## 3.83.0

### Minor Changes

- 2d35a0a: feat: expose the session replay debug map to first-party wrapper SDKs via `@_spi(PostHogInternal) PostHogSDK.sessionReplayDebugProperties()`

## 3.82.0

### Minor Changes

- 61ae7ba: fix(push): unregister the device push subscription on `optOut()`
  
  `optOut()` stopped the SDK from sending new registrations but left the subscription stored on the person, so Workflows kept sending push notifications to a device whose user had opted out. Opting out unregisters the device (a durable DELETE that retries on `flush()`/next launch) and keeps the device token locally, so `optIn()` resubscribes without the app re-registering the token.
  
  Known edge case: a registration whose success response was lost is treated as never delivered, so an opt-out keeps an older pending unregister instead of replacing it. A per-identity queue of pending unregisters is the follow-up that closes it.

## 3.81.0

### Minor Changes

- 6848def: Add opt-in SwiftUI tap autocapture with `captureSwiftUIElementInteractions`, disabled by default and independent of `captureElementInteractions`. Enable it for element-level SwiftUI labels and accessibility identifiers; opting in changes SwiftUI tap recognition and element chains. Existing interaction autocapture behavior is preserved when the new option is disabled.
- 58372a7: Add `POSTHOG_FORCE` to `upload-symbols.sh`. Set it to `1` so the dSYM upload passes `--force` to posthog-cli (>= 0.7.12) and overwrites a symbol set that already exists with different content, instead of failing the build. It cannot be combined with `POSTHOG_SKIP_ON_CONFLICT`, which posthog-cli rejects.
- ec980e3: Add captureAutocaptureElementText to optionally omit autocapture control text while preserving the existing default.

## 3.80.0

### Minor Changes

- 64d1824: Attach `$recording_status` and `$sdk_debug_*` replay diagnostic properties to captured events, so error and exception events show whether session replay was recording.

## 3.79.1

### Patch Changes

- 7c43ee4: Remember the app version and build when lifecycle capture is disabled, so enabling it on a later launch does not report a false Application Installed event or stale previous version. Also save version name changes when the build number stays the same, so the next Application Updated event reports the latest previous version.

## 3.79.0

### Minor Changes

- 1473c81: Support survey partial response collection. When enabled, submit cumulative answers after each question with a stable submission ID and completion status, matching posthog-js.
  
  Persist unfinished surveys across app restarts and restore the submission ID, saved answers, and next question. Completion, dismissal, SDK reset, and incompatible survey updates clear progress. Custom survey delegates opt in by returning `true` from `supportsSurveyResume` and must then honor `initialQuestionIndex`. Other delegates start fresh.
  
  Serialize progress updates with identity reset and reject callbacks from earlier survey attempts. Resumed completion and dismissal preserve the seen-survey history.
  
  Coordinate app-group survey persistence across processes with a durable reset epoch. Old writers and callbacks cannot restore progress after another SDK resets, including when the anonymous ID is reused. Progress records without an epoch are discarded.
  
  Preserve unfinished progress when remote configuration is unavailable, and clean up the configured survey delegate when closing the SDK.

## 3.78.1

### Patch Changes

- 6d41bb5: Hide whitespace-only survey placeholders to match Android.

## 3.78.0

### Minor Changes

- 6a4b140: Support survey targeting by a specific linked feature flag variant.

## 3.77.1

### Patch Changes

- 985f3e0: Leave open-text survey inputs empty when no placeholder is configured.

## 3.77.0

### Minor Changes

- 215f3e0: Support survey auto-submit on selection. Honor skipSubmitButton for ratings and single-choice questions without an open-ended choice, matching posthog-js, and expose the setting to custom survey delegates.

## 3.76.0

### Minor Changes

- 177baa1: Add the internal `persistOptOut` config so a wrapper SDK that owns consent can stop a persisted opt-out from overriding the value it passes to `setup()`.

### Patch Changes

- 82ec3a1: Honor survey shuffleOptions in the built-in choice UI, keeping Other last and the display order stable while answering.

## 3.75.2

### Patch Changes

- f5ec8cb: Stop session replay from redacting a screen that sits off screen behind a full-screen cover, which painted stale mask boxes over the covering screen.

## 3.75.1

### Patch Changes

- 1ce6d86: Persist the person properties deduplication hash, so a repeated `identify()` or `setPersonProperties()` call with unchanged properties no longer sends a new `$set` event after each app relaunch.

## 3.75.0

### Minor Changes

- f6cc720: Change `capturePushNotificationOpened` to skip a PostHog-sent notification open already captured in the last 5 minutes (same `invocation_id` and `action_id`), unless the notification's request identifier differs.

## 3.74.1

### Patch Changes

- 1b0ae06: Avoid copying the compressed WebP buffer before Base64 encoding session replay images.

## 3.74.0

### Minor Changes

- 3f9c685: Add `sessionReplayConfig.captureTouches` (default `true`) to disable recording touch coordinates during SDK initialization without disabling screenshots. This protects sensitive screens such as PIN keypads independently of screenshot masking. Runtime changes are not supported.

## 3.73.3

### Patch Changes

- d97cc33: - Preserve inherited session replay masking across siblings inside full-window `ph-no-capture` views.
  - Keep collecting masks inside clipping views whose model frame reaches zero while their presentation bounds remain visible during an animation.

## 3.73.2

### Patch Changes

- 6e52f5c: - Drop a session replay screenshot when its masked image cannot be rendered, instead of sending the unmasked screenshot.
  - Collect masks inside a zero-size parent view that does not clip, because it still draws its subviews. React Native's default `overflow: visible` produces such a wrapper.
  - Collect masks in a view that fades out or fades in, using the opacity the screenshot renders instead of the model `alpha`.

## 3.73.1

### Patch Changes

- 20992b2: Fix layout observation lifecycle races during concurrent subscriptions and preserve safe forwarding for in-flight layout calls when recording stops. Recover layout observation on subscription changes when another swizzler removes or bypasses the PostHog hook.

## 3.73.0

### Minor Changes

- 60267bd: - Preserve bounded durable event, replay, and log queues across retryable upload failures instead of clearing them.
  - Limit `maxRetries` to push-subscription registration; it no longer bounds event, replay, or log queue flush attempts.
  - Acknowledge successful and terminal uploads by their exact persisted entry identities so full-queue replacements accepted during an upload are not deleted.
  - Trim persisted queues to `maxQueueSize` (or `logs.maxBufferSize` for logs) in FIFO order when loading them from disk.
  - Honor the received HTTP status and `Retry-After` when an upload also returns a transport error: successful and terminal responses remove the sent entries, while retryable responses retain them. A `3xx` left on a failed request is reported as no status, because a redirect does not confirm delivery to the final host.
  - Preserve existing queued records when writing a new record to a full queue fails.
  - Retry push-subscription requests that answer with HTTP 408 instead of treating the timeout as terminal, so a pending logout unregister survives until it succeeds.

## 3.72.1

### Patch Changes

- d8c5407: Log a one-time debug warning when the layout observation hook receives an off-main UIKit layout call, without changing the original layout behavior.

## 3.72.0

### Minor Changes

- 8566372: Add `PostHogSDK.prewarmPushNotificationOpenCapture()` so a notification tap delivered before `setup()` is still captured as `$push_notification_opened`.

### Patch Changes

- 8566372: Log a debug warning when `capturePushNotificationOpened` is enabled and no `UNUserNotificationCenter` delegate is set, which is the case where no notification tap can ever be captured.

## 3.71.6

### Patch Changes

- 16c218b: Exclude SDK storage folders from device backups, including existing event, session replay, replay buffer, and log queues.
- 726d8c8: Capture the latest replay screen state after layouts occur inside the throttle window instead of dropping it.

## 3.71.5

### Patch Changes

- ac5e3a3: Fix automatic screen names for custom view controller containers with a single visible child, excluding offscreen, empty, and fully clipped child views. Use titles for plain UIViewController screens instead of reporting "UI".

## 3.71.4

### Patch Changes

- 430b841: Prevent survey appearance colors with unexpected hex lengths from crashing the SDK.

## 3.71.3

### Patch Changes

- ee9e176: Declare the system boot time and file timestamp APIs used by the SDK in its privacy manifest.

## 3.71.2

### Patch Changes

- 4656dd2: Surveys: show the selected face on emoji rating questions. The selected face took a color that contrasts against `ratingButtonActiveColor`, but the face is tinted rather than drawn on a filled button, so nothing painted that color behind it. PostHog pairs `ratingButtonActiveColor` with an opposing background, so the face blended into the card and disappeared on tap. This affected the default appearance and every built-in theme. The face now takes `ratingButtonActiveColor` directly, which matches the Android SDK.

## 3.71.1

### Patch Changes

- af21b99: Deprecate `POSTHOG_NO_RELEASE_BIND` in the dSYM upload build phase. The script ignores it, prints a warning when it is set, and uploads symbol sets bound to the release it creates, which is what it did before the variable existed. `dsym upload` no longer receives `--no-release-bind`.
  
  Event mode only helps when two releases ship a byte-identical binary, because the symbol id is the Mach-O `LC_UUID`. It also cost release attribution for embedded targets: the upload covers every extension dSYM but creates one release, so an extension crash resolved no release once the binding was gone.

## 3.71.0

### Minor Changes

- 27b6b36: Session replay: honor a `ph-no-mask` token on `accessibilityIdentifier` or `accessibilityLabel` to exclude a view (and its subviews) from masking. This gives platforms that cannot reach the `.postHogNoMask()` modifier, such as React Native (where `testID` maps to `accessibilityIdentifier`), a way to selectively unmask known-safe views while keeping `maskAllTextInputs` on.

## 3.70.1

### Patch Changes

- ac3dc31: Fix session replay masks drifting away from the content they cover while a screen scrolls or animates. During fast scrolling, frames are captured with a renderer that keeps masks aligned but draws blur, video and Metal content flat, and that also ignores `layer.mask`, `maskView` and CoreAnimation `filters` — content hidden by those alone is drawn in full in those frames. Use `postHogMask()` for anything that must never appear in a recording.

## 3.70.0

### Minor Changes

- b67d001: Surveys can now display an optional intro screen before the first question, configured via the new `displayIntroScreen`, `introScreenHeader`, `introScreenDescription`, `introScreenDescriptionContentType`, and `introScreenButtonText` appearance fields (mirroring the existing thank-you message fields, including translations). Advancing past the intro records no response and sends no survey event; dismissing the survey from the intro still sends the normal `survey dismissed` event. The new fields are also exposed on `PostHogDisplaySurveyAppearance` for custom survey delegates. Additionally fixes the thank-you message description never rendering in the built-in survey UI.

## 3.69.12

### Patch Changes

- 2c034db: Use posthog-cli 0.15.1 and newer to read release metadata directly from the app Info.plist when uploading debug symbols.

## 3.69.11

### Patch Changes

- a8175f1: Fix a fatal SIGPIPE when session replay console log capture is torn down, for example when the app backgrounds with `sessionReplayConfig.captureLogs` enabled. Teardown closed the descriptors the pipe readers were still writing to, which could kill the process.

## 3.69.10

### Patch Changes

- b2d09aa: Upload symbols under the app version reported by Info.plist, including custom build settings. Wait for the current dSYM and fail after a configurable timeout instead of uploading invalid symbols.

## 3.69.9

### Patch Changes

- 275505d: Mask React Native New Architecture (Fabric) text and image component views (RCTParagraphComponentView, RCTImageComponentView) and react-native-svg root views (RNSVGSvgView) during session replay, matching the existing legacy RCTTextView/RCTImageView handling.
- 7285d17: Fix `reloadFeatureFlags(_:)` completion handlers resolving with stale cached flags when a reload was displaced from the pending queue. They now resolve against a `/flags` response that actually went out, so they fire later — after a round trip and any retries — but with flags evaluated for the caller's request-time person properties.
- 856667f: Drop events and logs when Objective-C beforeSend callbacks raise exceptions.

## 3.69.8

### Patch Changes

- 35f27d3: Skip push token registration when the project has no push integration for the app_id, using the `push.appIds` list published in remote config. A device whose project configures push later re-registers on the next config load rather than staying unreachable.

## 3.69.7

### Patch Changes

- 6f44883: Fix APNs registration callbacks being swallowed in SwiftUI apps that use `@UIApplicationDelegateAdaptor` (#768).

## 3.69.6

### Patch Changes

- 001ced2: Document and verify that custom event timestamps are serialized as equivalent UTC instants.
- aca4f86: Refresh survey definitions when a new remote config loads.

## 3.69.5

### Patch Changes

- a164d38: Fix: opting back in now re-arms push notifications without an app restart. After a logout unregister clears the device token, `optIn()` re-requests the APNs token and re-registers the device (when `capturePushNotificationSubscriptions` is enabled) instead of only restoring consent (#746).

## 3.69.4

### Patch Changes

- ad199d2: Fix: opting out no longer strands an in-flight push unregister. A `DELETE /push_subscriptions` is data removal, so it now goes out even after `optOut()` instead of leaving the server-side subscription active for the whole opted-out period (#746).

## 3.69.3

### Patch Changes

- 057f4d6: Fix push notification open forwarding for Objective-C delegates.

## 3.69.2

### Patch Changes

- 6623953: Fix CocoaPods static-library builds on older Xcode versions by disabling emitted module interface verification with the Swift compiler flag.

## 3.69.1

### Patch Changes

- 9a7f442: Fix CocoaPods static-library archives by skipping emitted module interface verification for source pod builds.

## 3.69.0

### Minor Changes

- c37aea6: Add push notification support for PostHog Workflows. The SDK now registers the device's APNs token (iOS) so Workflows can deliver push notifications, and captures a `$push_notification_opened` event when a notification is tapped. Both are on by default and can be turned off with the new `capturePushNotificationSubscriptions` and `capturePushNotificationOpened` config flags. For setups that don't use swizzling, use `registerPushNotificationToken(_:appId:)` and `capturePushNotificationOpened(response:)` to feed these manually, or `capturePushNotificationOpened(title:subtitle:body:payload:action:)` when no `UNNotificationResponse` is available. On `reset()` the token is unregistered for the logged-out user and re-registered under the new anonymous id, and `unregisterPushNotificationToken()` lets you unregister manually.

- fix: `identify()` no longer leaves a user anonymous when the supplied ID already matches the persisted distinct ID (for example after a non-identified bootstrap seeded the same ID); the SDK now marks the user identified and captures a person-processed `$set` event. The identity transition is now atomic, so concurrent `identify()` calls can no longer emit duplicate person events for the same transition

## 3.68.4

### Patch Changes

- 21151d8: Use Swift 6 access-controlled imports for vendored implementation modules and enable library evolution for framework builds, removing implementation-only import warnings without exposing private module dependencies to SDK consumers.

## 3.68.3

### Patch Changes

- 910b82c: Fix `postHogMask()` causing severe launch and scroll hangs on iOS 26 in lazy SwiftUI containers (`ScrollView` + `LazyVStack`). The modifier now reports its region through a single passive overlay view whose frame is read live at snapshot time, replacing the per-mask tag-view traversal and KVO ancestor observers that degenerated to O(N²) work on the shared hosting view. Behavior notes: a masked view is now redacted across its full extent (previously only its resolved backing subviews), and screenshot snapshots are skipped while a masked view awaits its first layout, so a frame can never be captured under-masked. Also fixes overlapping masks unmasking each other's targets on teardown, flag claims outliving their owner view, and bounds the iOS 26 layer scan to the masked view's own extent.

## 3.68.2

### Patch Changes

- 71cf6c5: Fix rage click detection dismissing presented UI (e.g. popovers and sheets) on the opening tap. The hit-test fallback used to recover a tapped view now runs as a stateless query (`hitTest` with `nil`) instead of re-entering UIKit's hit-testing/gesture machinery with the in-flight event, which corrupted internal touch/gesture state.

## 3.68.1

### Patch Changes

- 6a1f49d: Fix error tracking autocapture never installing on a first launch that has no cached remote config. The crash reporter now installs by default before the first `/config` response arrives, so crashes on the very first launch are captured. If the response then reports `autocaptureExceptions: false`, the integration is uninstalled and removed.

## 3.68.0

### Minor Changes

- f29934c: Surveys now re-translate in place while displayed. When the user's `language` person property changes (via `identify`/`setPersonProperties`) and a matching translation exists, the on-screen survey updates to the new language without restarting, preserving the current question and progress. Custom survey delegates can adopt the new optional `updateSurvey(_:)` to support live updates.

## 3.67.1

### Patch Changes

- 4c8c5a4: Fix surveys scoped to web via a CSS selector or URL display condition leaking onto native iOS. Surveys carrying `conditions.selector` or `conditions.url` are now treated as non-matching on native platforms, since those conditions can only be evaluated in a web context.

## 3.67.0

### Minor Changes

- 262c9b2: Send minimal `$feature_flag_called` events when the server opts the project in (top-level `minimalFlagCalledEvents` in the flags response) and the evaluated flag has no experiment. Minimal events keep only a strict allowlist of flag-evaluation and linkage properties plus `$os_name`, `$os_version`, and `$app_version` for OS- and version-segmented insights; the rest of the device/OS context envelope, super properties, `$active_feature_flags`, and the `$feature/<key>` enumeration are stripped. Experiment-linked flags, ungated projects, and any response missing the signals keep sending the full event.

## 3.66.1

### Patch Changes

- a582c6a: Add a `$feature_flag_has_experiment` boolean property to `$feature_flag_called` events, sourced from the flag's `metadata.has_experiment` in the flags response. The property is only sent when the server explicitly reports it and omitted when unknown (e.g. legacy responses without flag details).

## 3.66.0

### Minor Changes

- 474eb4a: Add a `bootstrap` option to `PostHogConfig` for pre-seeding identity and feature flags before the first `/flags` response. Set `config.bootstrap = PostHogBootstrapConfig(...)` before `setup()` so early events carry a caller-controlled distinct ID and flag reads return your values during cold start. Mirrors the `bootstrap` option in posthog-js.

## 3.65.0

### Minor Changes

- 2ee22f5: Add `PostHogSDK.captureSessionReplaySnapshot(afterScreenUpdates:)`, an SPI session-replay hook (`@_spi(PostHogInternal)`) that lets first-party PostHog wrapper SDKs (e.g. posthog-flutter) capture the current native window on their own cadence — used to record native screens that cover an out-of-engine UI. Not a public API: it requires an `@_spi(PostHogInternal) import` and carries no stability guarantees.

## 3.64.7

### Patch Changes

- 2f1e1c3: `upload-symbols.sh` supports `POSTHOG_SKIP_ON_CONFLICT=1` to pass `--skip-on-conflict` to `posthog-cli dsym upload`, so dSYM content conflicts skip the upload instead of failing the build (requires posthog-cli >= 0.7.12)

## 3.64.6

### Patch Changes

- 6ba42c4: Fix `errorTrackingConfig.ignoredExceptionTypes` not being applied to `$exception` events sent through the generic `capture()` API (e.g. hybrid SDK bridges forwarding pre-serialized exceptions); previously only `captureException` and crash-report autocapture honored it.

## 3.64.5

### Patch Changes

- 3921285: fix: make vendored protobuf-c header resolution robust against header-search-path loss

  Relocate the vendored `protobuf-c.{h,c}` next to `PLCrashReport.pb-c.h`, the only
  source that includes `protobuf-c.h` across directories, so the include resolves via
  the compiler's same-directory rule instead of a `HEADER_SEARCH_PATHS` entry. This
  prevents intermittent `'protobuf-c.h' file not found` build failures when a
  consumer's build drops the pod's header search paths.

## 3.64.4

### Patch Changes

- c5b2d23: Avoid a crash in the flags and remote-config API handlers when the URL response is not an `HTTPURLResponse` (previously force-cast); the SDK now logs and returns gracefully instead.
- 24cbc60: Session replay (screenshot mode): skip re-sending unchanged screenshots. Static screens no longer upload an identical full screenshot every tick, cutting replay bandwidth and storage. Wireframe mode is unaffected.

## 3.64.3

> **Note:** Version 3.64.3 is available through Swift Package Manager only. CocoaPods users should use **3.64.4** or later.

### Patch Changes

- 5ed8fd6: Fix event-queue peek/pop misalignment that could re-send already-delivered events when a file was skipped, and stop deleting valid queue files that are only temporarily unreadable (e.g. iOS data protection on a locked device).

## 3.64.2

### Patch Changes

- 6a5b391: fix: prevent Session Replay crashes on AVAggregateAssetDownloadTask

## 3.64.1

### Patch Changes

- ced6a8b: Fix the upload symbols script for projects with spaces in their paths.

## 3.64.0

### Minor Changes

- b9afc8f: Add `ignoredExceptionTypes` to `PostHogErrorTrackingConfig` so apps embedding both the JS RN SDK and the native iOS SDK can suppress duplicate native captures by exception class name.

### Patch Changes

- 7dbeb82: Retry remote feature flag requests after transient 502 and 504 responses.

## 3.63.1

### Patch Changes

- b9126c7: Feature-flag properties (`$feature/*` and `$active_feature_flags`) passed explicitly to `capture()` now take precedence over the SDK's cached flag values, matching posthog-js (web) and posthog-android.

## 3.63.0

### Minor Changes

- 5fa4a56: Add `requestHeaders` config option to send custom headers (e.g. `Authorization`) with every request to the PostHog API. Useful for reverse-proxy setups that require authentication.

## 3.62.5

### Patch Changes

- e57e428: Session replay now respects the resolved recording config once the first remote config response arrives. Recording still starts optimistically from the disk-cached config at cold start, but snapshots are now buffered (not persisted) until the first live remote config resolves. On resolve, the buffered opening window is flushed to the replay queue only when the session is recordable under the fresh config — recording flag on, sampled in, and not waiting on an event trigger — and is dropped otherwise, so a returning user no longer uploads a stale-cache window the fresh config disallows via the recording flag, sample rate, or event trigger. When recording is gated on a linked feature flag — whose value is only fresh once the flags response (which follows the config response) arrives — resolution is deferred to that flags reload so the window isn't flushed on a stale flag value; if feature-flag preloading is disabled, so no flags reload follows, it resolves against the cached flag instead. A subsequent remote config that turns recording off also stops it promptly instead of waiting for the next session rotation.

## 3.62.4

### Patch Changes

- b9bf252: Retry capture delivery on transient HTTP errors and respect Retry-After responses while preserving queued events across retries.

## 3.62.3

### Patch Changes

- c5f5b60: Generate lowercase UUID strings for SDK-created event, anonymous, session, and queue identifiers.

## 3.62.2

### Patch Changes

- fb59e77: Fall back to uncompressed uploads when local gzip compression fails.

## 3.62.1

### Patch Changes

- c1a7f11: Retry feature flag requests after transient network errors only. The feature flag request retry count defaults to 1 and can be set to 0 to disable retries.

## 3.62.0

### Minor Changes

- fcc876e: Add `PostHogSDK.getAllFeatureFlags()` returning all loaded flags as `[PostHogFeatureFlagResult]` (key, enabled, variant, payload). Exposed to Objective-C via `@objc`.

## 3.61.1

### Patch Changes

- b5bdba8: Session replay: skip native event-trigger gating when running under React Native (`postHogSdkName == "posthog-react-native"`). React Native evaluates `sessionRecording.eventTriggers` in its JS layer and drives recording via explicit `startSessionRecording` calls; the native gate could never be satisfied because JS-captured events never reach the native capture pipeline, so event-triggered replay never recorded on RN. The linked-flag and sampling gates are unchanged, and non-RN behavior is unaffected.

## 3.61.0

### Minor Changes

- 1f5d88d: Add `addExceptionStep(_:properties:)` to record breadcrumb-style steps that attach to every captured `$exception` as `$exception_steps`.

## 3.60.1

### Patch Changes

- 805c834: Respect remote session replay sample rates after config loads.

## 3.60.0

### Minor Changes

- b9861d8: Rage click detection no longer emits `$rageclick` on controls where rapid repeated taps are intentional rather than frustration — the on-screen keyboard, text fields and text selection, steppers, sliders, pickers, date pickers, segmented controls and page controls. This applies to UIKit and SwiftUI. You can exclude a custom control with the `ph-no-rageclick` accessibility identifier/label (UIKit) or the `.postHogNoRageClick()` view modifier (SwiftUI).

## 3.59.3

### Patch Changes

- 6b6dd54: `reloadFeatureFlags(_:)` now always invokes its completion callback, including when the SDK is disabled/opted-out or when no remote config is available. Previously these early-returns skipped the callback, which could leave callers that await it (e.g. the Flutter SDK's `reloadFeatureFlags`) hanging indefinitely.
- 306896b: Keep session replay recording, error-tracking autocapture, and network performance capture active after an in-session `identify()`/`reset()` instead of disabling them until the next app restart. The project-level recording, error-tracking, and capture-performance config is now preserved across `reset()` and re-armed on the next `/flags` reload.

## 3.59.2

### Patch Changes

- 0cc8d80: Retry event uploads on HTTP 408 (Request Timeout), matching the SDK's existing logs-endpoint behavior.

## 3.59.1

### Patch Changes

- 2afa9ec: fix(surveys): a single malformed survey no longer disables every survey on iOS. Surveys are now decoded per-element (a bad entry is logged and skipped instead of dropping the whole list), and rating questions tolerate missing `lowerBoundLabel`/`upperBoundLabel` to match Web/Android behavior. Empty bound labels are also no longer rendered as blank caption rows under the rating control. Fixes #611.

## 3.59.0

### Minor Changes

- c0341fe: Auto-attach `$screen_name` to every captured event after `PostHogSDK.shared.screen()` has been called (manually or via screen-view auto-capture). Cached value is cleared by `reset()` and `close()`.

  **To opt out of `$screen_name` stamping entirely**, set `PostHogConfig.captureScreenViews = false` **and** stop calling `screen()` manually. Disabling `captureScreenViews` alone is not sufficient — a single manual `screen("Home")` call will re-enable stamping.

### Minor Changes

- Add survey translations support. Surveys can carry per-language overrides for user-visible strings via a `translations` map keyed by language code. At display time the SDK resolves a language (`PostHogSurveysConfig.overrideDisplayLanguage` → person property `"language"` → device locale), applies any matching translation onto the display model, and stamps the matched key as `$survey_language` on every survey event when a translation actually took effect. Matching is case-insensitive with a base-language fallback (e.g. `"pt-BR"` falls back to `"pt"`).

## 3.58.3

### Patch Changes

- 90ceeea: fix: silence PHPLCrashReporter CocoaPods module warnings

## 3.58.2

### Patch Changes

- ce2c65a: fix: silence vendored libwebp macro redefinition warning

## 3.58.1

### Patch Changes

- f91bb4e: Add an experimental `sessionReplayConfig.screenshotModeBackgroundCapture` option for Session Replay screenshot mode, allowing screenshot rendering to be scheduled on a background queue to reduce main-thread pressure.

## 3.58.0

### Minor Changes

- 7e9bf5f: Add a logs feature for shipping structured log records from iOS, macOS, tvOS, watchOS, and visionOS apps:

  ```swift
  PostHogSDK.shared.captureLog("hello", level: .info, attributes: ["k": "v"])
  PostHogSDK.shared.logger?.info("ready")
  PostHogSDK.shared.flush()
  ```

  Configure batching, rate limiting, service metadata, and a `beforeSend` filter via `config.logs`. Records are persisted to disk and survive app restarts. Manual capture only — console autocapture is not included.

### Patch Changes

- 78bb5e8: fix: synchronize SDK enabled state
- 85afba6: Keep the SDK disabled when no project token or API key is provided.

## 3.57.6

### Patch Changes

- 2e76fa6: fix: duplicate symbol linker errors when posthog-ios is used alongside other dependencies that also include libwebp, such as SDWebImageWebPCoder or KingfisherWebP

## 3.57.5

### Patch Changes

- 04f7aa0: Clean up CocoaPods validation warnings from deprecated sanitizer access, unused lock results, and duplicate C++ linker flags.

## 3.57.4

### Patch Changes

- 8407036: Fix events queue not responding to network reachability changes. The replay queue's subscription was silently overwriting the events queue's `whenReachable` / `whenUnreachable` callbacks since v3.0, so `dataMode = .wifi` was ignored, auto-flush on WiFi reconnect did not fire, and the offline pause was reactive after a wasted request. `Reachability` now exposes `onReachable` / `onUnreachable` multicast hooks; the legacy single-callback fields are deprecated.

## 3.57.3

### Patch Changes

- 8e2658e: fix: capture Swift runtime crash messages from \_\_crash_info (covers fatalErrors, asserts, preconditions, and force unwraps)
- fb97bb4: fix: resolve PLCrashReporter dependency and symbol conflicts by vendoring/prefixing crash reporter sources

## 3.57.2

### Patch Changes

- cc2b23b: Include survey responses on iOS dismissal events and mark whether the dismissed survey was partially completed.

## 3.57.1

### Patch Changes

- 150e83f: fix: improve session replay screenshot performance

## 3.57.0

### Minor Changes

- 4273b7f: Add tracing header injection for URLSession requests.

### Patch Changes

- 6cebb23: fix: parse `build` as Int when possible on `Application Opened` events, matching `Application Installed` / `Application Updated`. Extracts the shared `CFBundleVersion` parsing into a reusable helper so all four `build` / `$app_build` / `previous_build` call sites stay consistent.

## 3.56.0

### Minor Changes

- 47aaf2f: Rename apiKey to projectToken with backward-compatible aliases

## 3.55.1

### Patch Changes

- 2278539: Trim surrounding whitespace from apiKey and host config before using them.

## 3.55.0

### Minor Changes

- 6098042: feat: add support for $rageclick detection for iOS/macCatalyst

## 3.54.0

### Minor Changes

- feeaeac: support survey popup delay

## 3.53.1

### Patch Changes

- 3588c05: fix: swift 5.3 compatibility issue with Xcode 15.4

## 3.53.0

### Minor Changes

- 51022cd: feat: support session replay minimum recording duration

## 3.52.0

### Minor Changes

- c01ece0: Add device bucketing support for stable feature flag assignment across identity changes

### Patch Changes

- c01ece0: Use renamed version/release on dsym upload

## 3.51.0

⚠️ Skip this version, this is a broken release and should not be used.

## 3.50.0

### Minor Changes

- 569348a: feat: error tracking GA

## 3.49.1

### Patch Changes

- 642d4b1: correct frame addresses, ordering, and in-app detection

## 3.49.0

### Minor Changes

- c2a3963: feat: Manual capture deep link events (SwiftUI and UIKit). Thanks @jeremiahseun ❤️

## 3.48.4

### Patch Changes

- 8bdd623: fix: session replay memory leak with 1s screenshot throttling
- 5055fd7: fix: SPM builds on Mac Catalyst build error

## 3.48.3

### Patch Changes

- 9d48e58: fix: use separate queue folder to prevent crashes when downgrading from 3.48.1+ to older SDK versions

## 3.48.2

### Patch Changes

- e331f56: purge crash reports before processing them

## 3.48.1

### Patch Changes

- 3545320: fix: guard swizzled layoutSublayers to handle background thread calls
- 061cb44: Replace ReadWriteLock with NSLock for consistent thread-safety across the codebase. The ReadWriteLock property wrapper provided false thread-safety for collection types since the lock was released between separate operations. Using explicit NSLock with `.withLock` closures ensures atomic operations and clearer intent.
- ac76d70: fix: clear in-memory feature flags cache on reset()

> ⚠️ WARNING: This release contains a crash bug ([#537](https://github.com/PostHog/posthog-ios/issues/537)) fixed in **3.48.3**. Avoid pinning to this version especially in workflows where you may be downgrading between SDK versions (e.g. TestFlight distributions) and use **3.48.3** or later instead.

## 3.48.0

### Minor Changes

- 80f39ca: feat: add support for session replay event triggers

## 3.47.0

### Minor Changes

- 8f44e92: feat: Add `captureFeatureView` and `captureFeatureInteraction` methods for tracking feature flag analytics
- a9366ad: support survey event property filters

## 3.46.0

### Minor Changes

- 1f987f4: Add ObjC convenience overloads for captureException methods without requiring properties parameter
- 20ba9dc: Flush event queue when the app enters background to ensure pending events are sent before the app is suspended
- 6f65947: Capture `$feature_flag_called` event when session replay is gated behind a linked feature flag

## 3.45.2

### Patch Changes

- ff6c2ab: Skip dSYM upload for non-Release builds to avoid unnecessary network work and build failures during local development

## 3.45.1

### Patch Changes

- d6e54f1: fix: process pending crash reports

## 3.45.0

### Minor Changes

- 33fe226: feat: add experimental error tracking support

⚠️ **Known issue (Swift 5.3 + older Xcode):** This release introduced a Swift 5.3 compatibility regression when building with older Xcode versions (Swift 5.3 toolchain). If you compile with Swift 5.3 and experience errors, use a version before 3.45.0 or upgrade to 3.53.1+.

## 3.44.0

### Minor Changes

- cbd7024: support survey wait period

## 3.43.0

### Minor Changes

- d85e393: feat: support 'always' survey schedule

### Patch Changes

- 4a8496c: fix: queue pending feature flags reload instead of dropping concurrent requests

## 3.42.1

### Patch Changes

- 59befaf: Use remote config as sole config loading mechanism: remove `config=true` from flags endpoint, add `timezone` to flags requests, deprecate `remoteConfig` config option

## 3.42.0

### Minor Changes

- 5df2c40: feat: Support session recording `sampleRate` from remote config

## 3.41.2

### Patch Changes

- 9b67e4c: test new release process

## 3.41.1 - 2026-02-12

fix: Session Replay now correctly checks the `network_timing` flag in remote config when `capturePerformance` is an object ([#470](https://github.com/PostHog/posthog-ios/pull/470))

## 3.41.0 - 2026-02-10

- feat: session replay config `sessionReplayConfig.captureLogs` and `sessionReplayConfig.captureNetworkTelemetry` now respect project settings ([#452](https://github.com/PostHog/posthog-ios/pull/452))
  > **Note**: requires `PostHogConfig.remoteConfig` to be enabled (default)
- fix: prevent crashes from non JSON-serializable property types (Date, URL, Data, infinity, NaN, etc.) ([#466](https://github.com/PostHog/posthog-ios/pull/466))
- feat: add `$is_testflight` and `$is_sideloaded` event properties ([#443](https://github.com/PostHog/posthog-ios/pull/443))

## 3.40.0 - 2026-02-05

> ⚠️ **Warning**: This version contains a crash when using `setPersonProperties` with non-JSON-serializable types like `Date` in properties. Please upgrade to the next version.

- feat: Add `getFeatureFlagResult` method to client ([#455](https://github.com/PostHog/posthog-ios/pull/455))

## 3.39.0 - 2026-02-03

- feat: add `setPersonProperties` method to update person profile properties ([#441](https://github.com/PostHog/posthog-ios/pull/441))
- fix: do not capture $set events if user props have not changed ([#441](https://github.com/PostHog/posthog-ios/pull/441))

## 3.38.0 - 2026-01-22

- chore: support new surveys color options for ios+flutter ([#440](https://github.com/PostHog/posthog-ios/pull/440))
- feat: support thumbs up/down surveys for ios ([#437](https://github.com/PostHog/posthog-ios/pull/437))
- fix: Retain cached flags when quota limited ([#438](https://github.com/PostHog/posthog-ios/pull/438))
- Renamed `evaluationEnvironments` to `evaluationContexts` for clearer semantics ([#434](https://github.com/PostHog/posthog-ios/pull/434)). The term "contexts" better reflects that this feature is for specifying evaluation contexts (e.g., "web", "mobile", "checkout") rather than deployment environments (e.g., "staging", "production").
- The API now sends `evaluation_contexts` instead of `evaluation_environments` to the server.

### Deprecated

- `PostHogConfig.evaluationEnvironments` is now deprecated in favor of `PostHogConfig.evaluationContexts`. The old property will continue to work and will print a deprecation warning. It will be removed in a future major version.

### Migration Guide

```swift
// Before
config.evaluationEnvironments = ["production", "web", "checkout"]

// After
config.evaluationContexts = ["production", "web", "checkout"]
```

No immediate action required - existing code using `evaluationEnvironments` will continue to work with a deprecation warning.

## 3.37.2 - 2026-01-09

- fix: remove person processing requirements for flag property overrides ([#431](https://github.com/PostHog/posthog-ios/pull/431))

## 3.37.1 - 2026-01-06

- fix: parse $app_build as integer when possible ([#423](https://github.com/PostHog/posthog-ios/pull/423))
- fix: macOS device name now uses hardware model instead of hostname to avoid blocking DNS lookups ([#422](https://github.com/PostHog/posthog-ios/pull/422))

## 3.37.0 - 2025-12-30

- feat: add ability to override sendFeatureFlagEvent for exact feature flag call ([#396](https://github.com/PostHog/posthog-ios/pull/396))

## 3.36.2 - 2025-12-19

- fix: SwiftUI view modifiers .postHogMask() and .postHogNoMask() on iOS 26 ([#415](https://github.com/PostHog/posthog-ios/pull/415))

## 3.36.1 - 2025-12-16

- fix: SwiftUI view masking on iOS 26 ([#409](https://github.com/PostHog/posthog-ios/pull/409))
  > Note: If you are building with Xcode 26, update to this version to fix the SwiftUI view masking issue.
  > Note: Because of the changes of the SwiftUI rendering engine, the SwiftUI modifiers .posthogMask() and .posthogNoMask() may behave inconsistently for SwiftUI primitive views. Use with caution.

## 3.36.0 - 2025-12-08

- feat: include `evaluated_at` properties in `$feature_flag_called` events ([#394](https://github.com/PostHog/posthog-ios/pull/394))
- fix: only report $feature_flag_called if the flag value has changed ([#405](https://github.com/PostHog/posthog-ios/pull/405))

## 3.35.1 - 2025-12-02

- fix: avoid memory leaks on foat conversions ([#401](https://github.com/PostHog/posthog-ios/pull/401))
- fix: app group migration now skips identity-related keys from extensions ([#402](https://github.com/PostHog/posthog-ios/pull/402))

## 3.35.0 - 2025-11-07

- fix: call the flags api with the correct groups key name (the api has a back compatible fix already) ([#389](https://github.com/PostHog/posthog-ios/pull/389))
- fix: only set getDefaultPersonProperties with person properties that are evaluated on the server ([#389](https://github.com/PostHog/posthog-ios/pull/389))
- feat: set and reset PersonPropertiesForFlags and GroupPropertiesForFlags reload flags automatically (or set reloadFeatureFlags: false) ([#389](https://github.com/PostHog/posthog-ios/pull/389))

## 3.34.0 - 2025-10-15

- feat: add config option to disable swizzling ([#388](https://github.com/PostHog/posthog-ios/pull/388))
- feat: SDK instance now manages its own session ([#388](https://github.com/PostHog/posthog-ios/pull/388))
  > **Note**: A potentially breaking change for users with multiple SDK instances. Each SDK instance now manages its own `$session_id` instead of sharing a global session across all instances.
  > This aligns with PostHog JS SDK behavior and ensures proper session isolation when using multiple SDK instances.
  > For single-instance usage (the common case), this change has no impact.

## 3.33.0 - 2025-10-13

- feat: add evaluation tags to iOS SDK ([#387](https://github.com/PostHog/posthog-ios/pull/387))

## 3.32.0 - 2025-10-03

- feat: iOS surveys use the new response question id format ([#383](https://github.com/PostHog/posthog-ios/pull/383))

## 3.31.0 - 2025-08-29

- feat: surveys GA ([#381](https://github.com/PostHog/posthog-ios/pull/381))
  > Note: Surveys are now enabled by default

## 3.30.1 - 2025-08-12

- fix: map missing content type for Surveys ([#377](https://github.com/PostHog/posthog-ios/pull/377))

## 3.30.0 - 2025-07-28

- feat: add person and group properties for feature flags ([#373](https://github.com/PostHog/posthog-ios/pull/373))
- feat: support default properties for feature flag evaluation ([#375](https://github.com/PostHog/posthog-ios/pull/375))

## 3.29.0 - 2025-07-15

- feat: add support for custom survey UI ([#369](https://github.com/PostHog/posthog-ios/pull/369))

## 3.28.3 - 2025-07-14

- fix: don't clear flags on remote config error or if hasFeatureFlags is nil ([#368](https://github.com/PostHog/posthog-ios/pull/368))

## 3.28.2 - 2025-06-26

- fix: survey question header padding ([#365](https://github.com/PostHog/posthog-ios/pull/365))
- fix: session replay perforamnce improvements ([#364](https://github.com/PostHog/posthog-ios/pull/364))

## 3.28.1 - 2025-06-23

- fix: surveys decoding error ([#363](https://github.com/PostHog/posthog-ios/pull/363))

## 3.28.0 - 2025-06-19

- feat: add support for beforeSend function to edit or drop events ([#357](https://github.com/PostHog/posthog-ios/pull/357))

## 3.27.0 - 2025-06-16

- fix: unify storage path for `appGroupIdentifier` across targets ([#356](https://github.com/PostHog/posthog-ios/pull/356))
- fix: do not call flags callback with invalid flags ([#355](https://github.com/PostHog/posthog-ios/pull/355))
- use new `/flags` endpoint instead of `/decide` ([#345](https://github.com/PostHog/posthog-ios/pull/345))

## 3.26.2 - 2025-06-03

- fix: pause network capture when app is backgrounded ([#352](https://github.com/PostHog/posthog-ios/pull/352))
- fix: prevent duplicate application lifecycle events ([#354](https://github.com/PostHog/posthog-ios/pull/354))

## 3.26.1 - 2025-05-30

- fix: clear cached flags if remote config response hasFeatureFlags is false ([#347](https://github.com/PostHog/posthog-ios/pull/347))§

## 3.26.0 - 2025-05-20

- feat: capture console logs for session replay ([#350](https://github.com/PostHog/posthog-ios/pull/350))

## 3.25.1 - 2025-05-13

- fix: edge case where session manager would not rotate session id ([#349](https://github.com/PostHog/posthog-ios/pull/349))

## 3.25.0 - 2025-04-30

- feat: add support for conditional survey questions ([#343](https://github.com/PostHog/posthog-ios/pull/343))

## 3.24.3 - 2025-04-29

- fix: feature flags not loading on sdk init ([#346](https://github.com/PostHog/posthog-ios/pull/346))

## 3.24.2 - 2025-04-24

- fix: optional link in survey question type ([#341](https://github.com/PostHog/posthog-ios/pull/341))
- fix: app hangs on iPad with floating keyboard when session replay is enabled ([#340](https://github.com/PostHog/posthog-ios/pull/340))

## 3.24.1 - 2025-04-23

- fix: Send correct `$feature_flag_response` for the `$feature_flag_called` event when calling `isFeatureEnabled` ([#337](https://github.com/PostHog/posthog-ios/pull/337))
- fix: support ISO8601 dates with missing milliseconds ([#338](https://github.com/PostHog/posthog-ios/pull/338))

## 3.24.0 - 2025-04-17

- chore: Autocapture GA ([#334](https://github.com/PostHog/posthog-ios/pull/334))
- feat: reuse `anonymousId` between user changes ([#332](https://github.com/PostHog/posthog-ios/pull/332))

## 3.23.0 - 2025-04-14

- fix: postHogMask() view modifier breaks navigation bar ([#331](https://github.com/PostHog/posthog-ios/pull/331))
- fix: manually start session recording even when `config.sessionReplay` is disabled ([#330](https://github.com/PostHog/posthog-ios/pull/330))
- feat: start/stop integrations when calling optIn() or optOut() ([#329](https://github.com/PostHog/posthog-ios/pull/329))
- feat: add `$feature_flag_id`, `$feature_flag_version`, `$feature_flag_reason` and `$feature_flag_request_id` properties to `$feature_flag_called` event ([#327](https://github.com/PostHog/posthog-ios/pull/327))

## 3.22.1 - 2025-04-10

- no user facing changes

## 3.22.0 - 2025-04-09

- feat: add support for surveys on iOS ([#325](https://github.com/PostHog/posthog-ios/pull/325))

## 3.21.0 - 2025-03-28

- fix: visionOS builds ([#291](https://github.com/PostHog/posthog-ios/pull/291))
  Thanks @harlanhaskins ❤️

- feat: improve session replay throttle logic ([#322](https://github.com/PostHog/posthog-ios/pull/322))
  > Note: `debouncerDelay` is deprecated and will be removed in next major update. Use `throttleDelay` instead which provides identical functionality for controlling session replay capture frequency.

## 3.20.1 - 2025-03-13

- fix: disk storage not working on tvOS ([#316](https://github.com/PostHog/posthog-ios/pull/316))
- fix: wrong is_identified fallback value ([#317](https://github.com/PostHog/posthog-ios/pull/317))

## 3.20.0 - 2025-03-04

- feat: support multiple SDK instances ([#310](https://github.com/PostHog/posthog-ios/pull/310))
  > Note: Now event storage is per API key. Any pending events in legacy storage will be migrated to the first API key used.

## 3.19.9 - 2025-02-28

- fix: SwiftUI view masking when using clipShape view modifier ([#312](https://github.com/PostHog/posthog-ios/pull/312))
- fix: reported crash on PostHogSessionManager ([#311](https://github.com/PostHog/posthog-ios/pull/311))

## 3.19.8 - 2025-02-26

- feat: add support for quota-limited feature flags ([#308](https://github.com/PostHog/posthog-ios/pull/308))

## 3.19.7 - 2025-02-20

- fix: recordings not always properly masked during screen transitions ([#306](https://github.com/PostHog/posthog-ios/pull/306))

## 3.19.6 - 2025-02-18

- fix: crash on autocapture when a segmented control has not selection ([#304](https://github.com/PostHog/posthog-ios/pull/304))

## 3.19.5 - 2025-02-11

- fix: flutter session recordings not working ([#297](https://github.com/PostHog/posthog-ios/pull/297))

## 3.19.4 - 2025-02-07

- fix: occasional crash when converting to Int in session replay wireframe ([#294](https://github.com/PostHog/posthog-ios/pull/294))

## 3.19.3 - 2025-02-04

- fix: custom hosts with a path ([#290](https://github.com/PostHog/posthog-ios/pull/290))
- fix: identify macOS when running Mac Catalyst or iOS on Mac ([#287](https://github.com/PostHog/posthog-ios/pull/287))

## 3.19.2 - 2025-01-30

- fix: XCFramework builds failing ([#288](https://github.com/PostHog/posthog-ios/pull/288))
- chore: Session Replay GA ([#286](https://github.com/PostHog/posthog-ios/pull/286))

## 3.19.1 - 2025-01-13

- fix: RN Expo builds failing ([#281](https://github.com/PostHog/posthog-ios/pull/281))

## 3.19.0 - 2025-01-08

- feat: ability to manually start and stop session recordings ([#276](https://github.com/PostHog/posthog-ios/pull/276))
- feat: change screenshot encoding format from JPEG to WebP ([#273](https://github.com/PostHog/posthog-ios/pull/273))

## 3.18.0 - 2024-12-27

- feat: add `postHogNoMask` SwiftUI view modifier to explicitly mark any View as non-maskable ([#277](https://github.com/PostHog/posthog-ios/pull/277))

## 3.17.2 - 2024-12-23

- fix: ignore additional keyboard windows for $screen event ([#279](https://github.com/PostHog/posthog-ios/pull/279))

## 3.17.1 - 2024-12-18

- fix: avoid masking SwiftUI Gradient views ([#275](https://github.com/PostHog/posthog-ios/pull/275))

## 3.17.0 - 2024-12-10

- feat: ability to add a custom label to autocapture elements ([#271](https://github.com/PostHog/posthog-ios/pull/271))

## 3.16.2 - 2024-12-05

- fix: ignore autocapture events from keyboard window ([#269](https://github.com/PostHog/posthog-ios/pull/269))

## 3.16.1 - 2024-12-04

- fix: screen flicker when capturing a screenshot when a sensitive text field is on screen ([#270](https://github.com/PostHog/posthog-ios/pull/270))

## 3.16.0 - 2024-12-03

- fix: deprecate `maskPhotoLibraryImages` due to unintended masking issues ([#268](https://github.com/PostHog/posthog-ios/pull/268))

## 3.15.9 - 2024-11-28

- fix: skip capturing a snapshot during view controller transitions ([#265](https://github.com/PostHog/posthog-ios/pull/265))

## 3.15.8 - 2024-11-28

- no user facing changes

## 3.15.7 - 2024-11-25

- fix: detect and mask out system photo library and user photos ([#261](https://github.com/PostHog/posthog-ios/pull/261))
  - This can be disabled through the following `sessionReplayConfig` options:
  ```swift
  config.sessionReplayConfig.maskAllSandboxedViews = false
  config.sessionReplayConfig.maskPhotoLibraryImages = false
  ```

## 3.15.6 - 2024-11-20

- fix: read accessibilityLabel from parent's view to avoid performance hit on RN ([#259](https://github.com/PostHog/posthog-ios/pull/259))

## 3.15.5 - 2024-11-19

- fix: properly mask SwiftUI Text (and text-based views) ([#257](https://github.com/PostHog/posthog-ios/pull/257))

## 3.15.4 - 2024-11-19

- fix: avoid zero touch locations ([#256](https://github.com/PostHog/posthog-ios/pull/256))
- fix: reading screen size could sometimes lead to a deadlock ([#252](https://github.com/PostHog/posthog-ios/pull/252))

## 3.15.3 - 2024-11-18

- fix: mangled wireframe layouts ([#250](https://github.com/PostHog/posthog-ios/pull/250))
- recording: do not rotate the session id for hybrid SDKs ([#253](https://github.com/PostHog/posthog-ios/pull/253))

## 3.15.2 - 2024-11-13

- fix: allow changing person properties after identify ([#249](https://github.com/PostHog/posthog-ios/pull/249))

## 3.15.1 - 2024-11-12

- fix: accessing UI APIs off main thread to get screen size ([#247](https://github.com/PostHog/posthog-ios/pull/247))

## 3.15.0 - 2024-11-11

- add autocapture support for UIKit ([#224](https://github.com/PostHog/posthog-ios/pull/224))

## 3.14.2 - 2024-11-08

- fix issue with resetting accent color in SwiftUI app ([#238](https://github.com/PostHog/posthog-ios/pull/238))
- fix $feature_flag_called not captured after reloading flags ([#232](https://github.com/PostHog/posthog-ios/pull/232))

## 3.14.1 - 2024-11-05

- recording: fix RN iOS masking ([#230](https://github.com/PostHog/posthog-ios/pull/230))

## 3.14.0 - 2024-11-05

- add option to pass a custom timestamp when calling capture() ([#228](https://github.com/PostHog/posthog-ios/pull/228))
- fix crash when loading dynamic colors from storyboards ([#229](https://github.com/PostHog/posthog-ios/pull/229))

## 3.13.3 - 2024-10-25

- fix race condition in PostHogFileBackedQueue.deleteFiles ([#218](https://github.com/PostHog/posthog-ios/pull/218))

## 3.13.2 - 2024-10-18

- add missing capture method for objC with groups overload ([#217](https://github.com/PostHog/posthog-ios/pull/217))

## 3.13.1 - 2024-10-16

- add optional distinctId parameter to capture methods ([#216](https://github.com/PostHog/posthog-ios/pull/216))

## 3.13.0 - 2024-10-14

- recording: session replay respect feature flag variants ([#209](https://github.com/PostHog/posthog-ios/pull/209))
- add `postHogMask` view modifier to manually mask a SwiftUI view ([#202](https://github.com/PostHog/posthog-ios/pull/202))

## 3.12.7 - 2024-10-09

- add appGroupIdentifier in posthog config ([#207](https://github.com/PostHog/posthog-ios/pull/207))

## 3.12.6 - 2024-10-02

- recording: capture network logs from dataTask requests without CompletionHandler ([#203](https://github.com/PostHog/posthog-ios/pull/203))

## 3.12.5 - 2024-09-24

- no user facing changes

## 3.12.4 - 2024-09-19

- no user facing changes

## 3.12.3 - 2024-09-18

- no user facing changes

## 3.12.2 - 2024-09-17

- fix: some public APIs such as unregister weren't checking for isEnabled ([#196](https://github.com/PostHog/posthog-ios/pull/196))

## 3.12.1 - 2024-09-12

- recording: missing import for url session extensions ([#194](https://github.com/PostHog/posthog-ios/pull/194))
- recording: network logs not counting the request transferSize but only the response transferSize ([#193](https://github.com/PostHog/posthog-ios/pull/193))

## 3.12.0 - 2024-09-12

- chore: add Is Emulator support ([#190](https://github.com/PostHog/posthog-ios/pull/190))
- recording: PostHog URLSession extensions for capturing network logs ([#189](https://github.com/PostHog/posthog-ios/pull/189))

## 3.11.0 - 2024-09-11

- chore: add personProfiles support ([#187](https://github.com/PostHog/posthog-ios/pull/187))

## 3.10.0 - 2024-09-09

- recording: mask swiftui picker if masking enabled ([#184](https://github.com/PostHog/posthog-ios/pull/184))
- chore: add is identified property ([#186](https://github.com/PostHog/posthog-ios/pull/186))
- recording: create timers in the main thread since it requires a run loop ([#188](https://github.com/PostHog/posthog-ios/pull/188))

## 3.9.1 - 2024-09-06

- recording: detect swiftui images not too agressively ([#181](https://github.com/PostHog/posthog-ios/pull/181))

## 3.9.0 - 2024-09-06

- chore: add SwiftUI View extensions to capture screen view and views in general (postHogViewEvent, postHogScreenView) ([#180](https://github.com/PostHog/posthog-ios/pull/180))
- recording: send meta event again if session rotates ([#183](https://github.com/PostHog/posthog-ios/pull/183))

## 3.8.3 - 2024-09-03

- recording: use non deprecated methods for getCurrentWindow if available ([#178](https://github.com/PostHog/posthog-ios/pull/178))

## 3.8.2 - 2024-09-03

- chore: cache flags, distinct id and anon id in memory to avoid file IO every time ([#177](https://github.com/PostHog/posthog-ios/pull/177))

## 3.8.1 - 2024-08-30

- fix: do not clear events when reset is called ([#175](https://github.com/PostHog/posthog-ios/pull/175))
- fix: reload feature flags as anon user after reset is called ([#175](https://github.com/PostHog/posthog-ios/pull/175))

## 3.8.0 - 2024-08-29

- fix: rotate session id when reset is called ([#174](https://github.com/PostHog/posthog-ios/pull/174))
- chore: expose session id ([#165](https://github.com/PostHog/posthog-ios/pull/165)), ([#170](https://github.com/PostHog/posthog-ios/pull/170)) and ([#171](https://github.com/PostHog/posthog-ios/pull/171))

## 3.7.2 - 2024-08-16

- recording: improve ios session recording performance by avoiding redrawing after screen updates ([#166](https://github.com/PostHog/posthog-ios/pull/166))
  - `debouncerDelay` is changed from 500ms to 1s since the iOS screenshot has to be taken in the main thread and its more sensitive to performance issues

## 3.7.1 - 2024-08-13

- recording: improve ios session recording performance by doing some work off of the main thread ([#158](https://github.com/PostHog/posthog-ios/pull/158))

## 3.7.0 - 2024-08-07

- chore: Support the `propertiesSanitizer` config ([#154](https://github.com/PostHog/posthog-ios/pull/154))

## 3.6.3 - 2024-07-26

- recording: fix respect session replay project settings from app start ([#150](https://github.com/PostHog/posthog-ios/pull/150))

## 3.6.2 - 2024-07-25

- recording: fix MTLTextureDescriptor has width of zero issue ([#149](https://github.com/PostHog/posthog-ios/pull/149))

## 3.6.1 - 2024-06-26

- recording: improvements to screenshot masking ([#147](https://github.com/PostHog/posthog-ios/pull/147))

## 3.6.0 - 2024-06-26

- recording: screenshot masking ([#146](https://github.com/PostHog/posthog-ios/pull/146))

## 3.5.2 - 2024-06-18

- chore: migrate UUID from v4 to v7 ([#145](https://github.com/PostHog/posthog-ios/pull/145))

## 3.5.1 - 2024-06-12

- recording: fix `screenshotMode` typo ([#143](https://github.com/PostHog/posthog-ios/pull/143))

## 3.5.0 - 2024-06-11

- chore: change host to new address ([#139](https://github.com/PostHog/posthog-ios/pull/139))
- fix: rename groupProperties to groups for capture methods ([#140](https://github.com/PostHog/posthog-ios/pull/140))
- recording: add `screenshotMode` option for session replay instead of wireframe ([#142](https://github.com/PostHog/posthog-ios/pull/142))

## 3.4.0 - 2024-05-23

- allow anonymous id generation to be configurable ([#133](https://github.com/PostHog/posthog-ios/pull/133))
- fix: PrivacyInfo warning when using Cocoapods ([#138](https://github.com/PostHog/posthog-ios/pull/138))

## 3.3.0 - 2024-05-21

- chore: apply patches from 3.2.5 to 3.3.0 and session recording fixes [#135](https://github.com/PostHog/posthog-ios/pull/135)
  - iOS session recording is still experimental

## 3.2.5 - 2024-05-14

- fix: `reset` deletes only sdk files instead of the whole folder [#132](https://github.com/PostHog/posthog-ios/pull/132)

## 3.3.0-alpha.2 - 2024-04-16

- chore: silence `shared` warning for strict concurrency [#129](https://github.com/PostHog/posthog-ios/pull/129)

## 3.3.0-alpha.1 - 2024-03-27

- iOS session recording - very first alpha release [#115](https://github.com/PostHog/posthog-ios/pull/115)

## 3.2.4 - 2024-03-12

- `maxQueueSize` wasn't respected when capturing events [#116](https://github.com/PostHog/posthog-ios/pull/116)

## 3.2.3 - 2024-03-05

- `optOut` wasn't respected in capture methods [#114](https://github.com/PostHog/posthog-ios/pull/114)

## 3.2.2 - 2024-03-01

- API requests do a 10s timeoutInterval instead of 60s [#113](https://github.com/PostHog/posthog-ios/pull/113)

## 3.2.1 - 2024-02-26

- PrivacyInfo manifest set in the SPM and CocoaPods config [#112](https://github.com/PostHog/posthog-ios/pull/112)

## 3.2.0 - 2024-02-23

- read `$app_name` from `CFBundleDisplayName` as a fallback if `CFBundleName` isn't available [#108](https://github.com/PostHog/posthog-ios/pull/108)
- add PrivacyInfo manifest [#110](https://github.com/PostHog/posthog-ios/pull/110)

## 3.1.4 - 2024-02-19

- fix reset session when reset or close are called [#107](https://github.com/PostHog/posthog-ios/pull/107)

## 3.1.3 - 2024-02-09

- fix ISO8601 formatter to always use the 24h format [#106](https://github.com/PostHog/posthog-ios/pull/106)

## 3.1.2 - 2024-02-09

- fix and improve logging if the `debug` flag is enabled [#104](https://github.com/PostHog/posthog-ios/pull/104)

## 3.1.1 - 2024-02-08

- `Application Opened` respects the `captureApplicationLifecycleEvents` config. [#102](https://github.com/PostHog/posthog-ios/pull/102)

## 3.1.0 - 2024-02-07

- Add session tracking [#100](https://github.com/PostHog/posthog-ios/pull/100)

## 3.0.0 - 2024-01-29

Check out the updated [docs](https://posthog.com/docs/libraries/ios).

Check out the [docs](https://posthog.com/docs/libraries/ios/usage) guide.

### Changes

- Rewritten in Swift.
- [Breaking changes](https://github.com/PostHog/posthog-ios/blob/3.0.0/USAGE.md#breaking-changes) in the API.

## 3.0.0-RC.1 - 2024-01-16

- better macOS support with more event properties [#96](https://github.com/PostHog/posthog-ios/pull/96)

## 3.0.0-beta.3 - 2024-01-11

- Do not report dupe `Application Opened` event during the first time [#95](https://github.com/PostHog/posthog-ios/pull/95)

## 3.0.0-beta.2 - 2024-01-09

- Internal changes only

## 3.0.0-beta.1 - 2024-01-08

- Promoted to beta since no issues were found in the alpha release

## 3.0.0-alpha.5 - 2023-11-03

- Just testing the release automation

## 3.0.0-alpha.4 - 2023-11-03

- Just testing the release automation

## 3.0.0-alpha.3 - 2023-11-02

- Add more targets and change default branch to main [#75](https://github.com/PostHog/posthog-ios/pull/75)

## 3.0.0-alpha.2 - 2023-11-02

- Just testing the release automation

## 3.0.0-alpha.1 - 2023-11-02

- First alpha of the new major version of the iOS SDK
- Just testing the release automation

## 2.1.0 - 2023-10-10

- isFeatureEnabled now returns false if disabled [#74](https://github.com/PostHog/posthog-ios/pull/74)
- Add preloadFeatureFlags configuration flag [#71](https://github.com/PostHog/posthog-ios/pull/71)

## 2.0.5 - 2023-10-06

- Update device type [#63](https://github.com/PostHog/posthog-ios/pull/63)
- `$active_feature_flags` event should filter non active flags ([#73](https://github.com/PostHog/posthog-ios/pull/73))

## 2.0.4 - 2023-10-05

- CoreTelephony should not be added to tvOS builds [#67](https://github.com/PostHog/posthog-ios/pull/67)
- Remote notifications methods do not throw if no default implementation [#67](https://github.com/PostHog/posthog-ios/pull/67)

## 2.0.3 - 2023-06-02

- Fixes an issue that interfered with a SwiftUI bug

## 2.0.2 - 2023-04-04

- Remove adclient

## 2.0.1 - 2023-03-20

- Accept `options` parameter on feature flag methods to enable/disable emitting usage events

## 2.0.0 - 2022-08-29

- Add support for groups, simplefeature flags, and multivariate feature flags

## 1.4.4 - 2021-11-19

Make enabled property public.

## 1.4.3 - 2021-11-02

Add `shouldSendDeviceID` config option.

## 1.4.2 - 2021-09-17

Fix Info.plist warning for Swift Package Manager

## 1.4.1 - 2021-09-17

Fix warning with Swift Package Manager

## 1.4.0 - 2021-05-27

Fix support for Swift Package Manager

## 1.3.0 - 2021-05-11

In the `identify` call the `distinct_id` field can no longer be `nil`.

## 1.2.3 - 2021-02-24

Renamed functions which were causing conflicts with Segment iOS library

## 1.2.2 - 2020-02-22

Swift Package Manager

## 1.2.1 - 2020-12-18

Also remove the `enableAdvertisingCapturing` and `adSupportBlock` config options

## 1.2.0 - 2020-12-18

Completely remove reference to the AdSupport framework

## 1.1.0 - 2020-10-03

Shift responsibility of IDFA collection to clients ([#5](https://github.com/PostHog/posthog-ios/pull/5))
by removing any references to Apple's AdSupport framework from the library. In case you need to
use the $device_advertisingId field, [see here](https://posthog.com/docs/libraries/ios) for how to enable it.

## 1.0.5 - 2020-08-25

Add Swift Package Manager support

## 1.0.4 - 2020-05-25

Fix selector typo with ad capturing, which resulted in a crash when moving your app to the foreground.

## 1.0.3 - 2020-05-20

Support passing in custom library version and name. This is used in the React Native client.

## 1.0.2 - 2020-05-18

Fix issues with launching the library and screen tracking.

## 1.0.0 - 2020-04-22

First Release.
