// swiftlint:disable cyclomatic_complexity file_length

//
//  PostHogReplayIntegration.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 19.03.24.
//
#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    import os
    import PhotosUI
    import UIKit
    import WebKit

    class PostHogReplayIntegration: PostHogIntegration { // swiftlint:disable:this type_body_length
        var requiresSwizzling: Bool { true }

        private static let integrationInstallState = PostHogIntegrationInstallState()

        private var config: PostHogConfig? {
            postHog?.config
        }

        private weak var postHog: PostHogSDK?
        private weak var replayQueue: PostHogReplayQueue?

        private var isEnabled: Bool = false

        // Set by an explicit start while `config.sessionReplay` is false; survives internal stops
        // (sampling, flag, triggers, session change), cleared only by an explicit stop or uninstall.
        // Guarded by `bufferingLock`.
        private var startedWithAutomaticDisabled: Bool = false

        // Under React Native the JS layer decides when to record and drives `start()`/`stop()`. Set by its explicit
        // stop so no native callback (remote config, flags, session change) restarts the recorder behind its back;
        // cleared by its next explicit start. Guarded by `bufferingLock`.
        private var stoppedByReactNative: Bool = false

        // Set by an explicit stop (`stop()`), cleared by the next start that takes: an explicit one, or
        // one a matched event trigger makes (remote config loads, trigger group events and flags reloads
        // never clear it). The session-change
        // subscription lives for the whole install, so a stop that sampling or triggers caused can
        // re-evaluate on the next session; this keeps a session change from undoing an explicit stop.
        // Guarded by `bufferingLock`.
        private var explicitlyStopped: Bool = false

        /// Last reported status handed to the crash context, so a reload that moved nothing doesn't
        /// rebuild the whole snapshot. Guards only itself.
        private let statusNotifyLock = NSLock()
        private var lastNotifiedStatusKey: String?

        private let windowViewsLock = NSLock()
        private let windowViews = NSMapTable<UIWindow, ViewTreeSnapshotStatus>.weakToStrongObjects()
        private let installedPluginsLock = NSLock()
        private var applicationEventToken: RegistrationToken?
        private var applicationBackgroundedToken: RegistrationToken?
        private var applicationForegroundedToken: RegistrationToken?
        // Set while recording. Removed in `tearDownRecording()`.
        private var memoryWarningSendObserver: NSObjectProtocol?
        private var captureOpportunityToken: RegistrationToken?
        private var frameAlignedStarter: PostHogFrameAlignedStarter?
        private let captureBackoff = PostHogReplayCaptureBackoff()
        // Confined to dispatchQueue.
        private weak var lastSentSnapshotStatus: ViewTreeSnapshotStatus?
        private var remoteConfigLoadedToken: RegistrationToken?
        private var featureFlagsLoadedToken: RegistrationToken?
        private var sessionIdChangedToken: RegistrationToken?
        private var eventCapturedToken: RegistrationToken?
        private var installedPlugins: [PostHogSessionReplayPlugin] = []
        // Touches that began inside an explicit mask. Main thread only.
        private var suppressedTouches = Set<ObjectIdentifier>()
        // Replay records waiting to be sent as one `$snapshot`, see `bufferEvents`. Confined to dispatchQueue.
        private var pendingEvents: [Any] = []
        private var pendingEventsSessionId: String?
        private var pendingEventsEpoch: Int?
        private var pendingEventsDate: Date?
        private var pendingEventsDeadline: DispatchTime = .now()
        private var pendingEventsSend: DispatchWorkItem?
        // Whether the pending records are in the crash report, see `mirrorPendingEvents`. Confined to dispatchQueue.
        private var pendingEventsMirrored = false
        // The session an explicit stop ended, whose pending records are still sent. Guarded by bufferingLock.
        private var stoppedSessionId: String?

        private let screenshotRenderLock = NSLock()
        private var isScreenshotRenderInFlight = false
        /// Main thread only. Motion frames skip until this `CACurrentMediaTime()`, see `presentationTreePauseFactor`.
        private var presentationTreeResumeTime: CFTimeInterval = 0
        /// Main thread only. Each window's occluders at the last settled capture, see `settledMasks(since:in:)`.
        var lastSettledOccluders: [ObjectIdentifier: [SettledOccluder]] = [:]
        #if canImport(Metal)
            /// Main thread only. Tests swap in their own instance.
            lazy var gpuMirror = PostHogGPUMirrorCapture.shared
            /// Set while installed with GPU capture configured.
            private var memoryWarningObserver: NSObjectProtocol?
            /// Set while installed with GPU capture configured.
            private var willEnterForegroundObserver: NSObjectProtocol?
            private var gpuEncodeDrainToken: RegistrationToken?
        #endif

        private let eventTriggersLock = NSLock()
        private var eventTriggers: [String]?
        private var triggerActivatedSessionId: String?

        private let maskingLock = NSLock()
        private var remoteMasking = PostHogRemoteMasking(maskAllTextInputs: false, maskAllImages: false)
        private var loggedMaskFlags = Set<String>()
        private var maskingGeneration = 0
        private var hasAppliedLiveMasking = false

        private let networkPayloadLock = NSLock()
        private var remoteNetworkPayloadCapture = PostHogRemoteNetworkPayloadCapture(recordHeaders: false, recordBody: false)
        private var hasAppliedLiveNetworkPayloadCapture = false
        private var bufferedNetworkHeadersEpoch: Int?
        private var bufferedNetworkBodiesEpoch: Int?
        private var networkPayloadDisableGenerations = PostHogNetworkPayloadDisableGenerations()

        // Minimum duration buffering state
        private let bufferingLock = NSLock()
        private var hasPassedMinimumDuration: Bool = false
        private var cachedMinimumDuration: TimeInterval?

        // First-remote-config buffering state. While the first live `/config` is still pending,
        // snapshots are buffered (not persisted) so a stale cached flag can't record a window the
        // fresh config disallows. All reads/writes are guarded by `bufferingLock`.
        private var awaitingFirstRemoteConfig: Bool = false
        // Latched true once a `/config` attempt has been observed as complete: immediately when one
        // succeeds (via `applyRemoteConfig`), or on the next flags reload that sees `hasFetchedRemoteConfig`
        // after a failed attempt. Lets a buffer still awaiting after a failed first `/config` resolve from
        // a later flags reload.
        private var didResolveRemoteConfig: Bool = false
        // For linked-flag recording, a `/config` only counts as a later one, whose flag-off is a genuine
        // mid-session disable, once a flags load has followed a live `/config`. Until then the flag isn't
        // fresh: a retried `/config` after a failed first one, or a surveys reload racing the first one,
        // would otherwise stop recording that nothing restarts.
        private var didApplyRemoteConfig: Bool = false
        private var didLoadFlagsAfterRemoteConfig: Bool = false

        /**
         ### Mapping of SwiftUI Views to UIKit (up until iOS 18)

         This section summarizes findings on how SwiftUI views map to UIKit components

         #### Image-Based Views
         - **`AsyncImage` and `Image`**
           - Both views have a `CALayer` of type `SwiftUI.ImageLayer`.
           - The associated `UIView` is of type `SwiftUI._UIGraphicsView`.

         #### Graphic-based Views
         - **`Color`, `Divider`, `Gradient` etc
         - These are backed by `SwiftUI._UIGraphicsView` but have a different layer type than images

         #### Text-Based Views
         - **`Text`, `Button`, and `TextEditor`**
           - These views are backed by a `UIView` of type `SwiftUI.CGDrawingView`, which is a subclass of `SwiftUI._UIGraphicsView`.
           - CoreGraphics (`CG`) is used for rendering text content directly, making it challenging to access the value programmatically.

         #### UIKit-Mapped Views
         - **Views Hosted by `UIViewRepresentable`**
           - Some SwiftUI views map directly to UIKit classes or to a subclass:
             - **Control Images** (e.g., in `Picker` drop-downs) may map to `UIImageView`.
             - **Buttons** map to `SwiftUI.UIKitIconPreferringButton` (a subclass of `UIButton`).
             - **Toggle** maps to `UISwitch` (the toggle itself, excluding its label).
             - **Picker** with wheel style maps to `UIPickerView`. Other styles use combinations of image-based and text-based views.

         #### Layout and Structure Views
         - **`Spacer`, `VStack`, `HStack`, `ZStack`, and Lazy Stacks**
           - These views do not correspond to specific a `UIView`. Instead, they translate directly into layout constraints.

         #### List-Based Views
         - **`List` and Scrollable Container Views**
           - Backed by a subclass of `UICollectionView`

         #### Other SwiftUI Views
           - Most other SwiftUI views are *compositions* of the views described above

         SwiftUI Image Types:
           - [StackOverflow: Subviews of a Window or View in SwiftUI](https://stackoverflow.com/questions/57554590/how-to-get-all-the-subviews-of-a-window-or-view-in-latest-swiftui-app)
           - [StackOverflow: Detect SwiftUI Usage Programmatically](https://stackoverflow.com/questions/58336045/how-to-detect-swiftui-usage-programmatically-in-an-ios-application)

         ### Mapping of SwiftUI Views to UIKit (iOS 26)

         Starting on iOS 26 (Xcode 26 SwiftUI rendering engine), some SwiftUI primitives can be drawn
         without a dedicated backing `UIView` and may instead appear as `CALayer` sublayers of parent
         views.

         Observed additions/changes with iOS 26:
         - Text / Button drawing may appear as the sublayer class `_TtC7SwiftUIP33_863CCF9D49B535DAEB1C7D61BEE53B5914CGDrawingLayer`.
         - Image and AsyncImage appear as sublayer class `SwiftUI.ImageLayer` (instead of a host view).
         - `TextField` and `SecureTextField` are not affected by this change and still map to `UITextField`
         - `TextEditor` is not affected by this change and still maps to `UITextView`
         */

        /// `AsyncImage` and `Image`
        private static let swiftUIImageLayerTypes = [
            "SwiftUI.ImageLayer",
        ].compactMap(NSClassFromString)

        /// `Text`, `Button`, `TextEditor` views
        private static let swiftUITextBasedViewTypes = (iOS26OnlyClassNames([
            "_TtC7SwiftUIP33_863CCF9D49B535DAEB1C7D61BEE53B5914CGDrawingLayer", // Text, Button
        ]) + [
            "SwiftUI.CGDrawingView", // Text, Button
            "SwiftUI.TextEditorTextView", // TextEditor
            "SwiftUI.VerticalTextView", // TextField, vertical axis
        ]).compactMap(NSClassFromString)

        private let swiftUIGenericTypes = [
            "_TtC7SwiftUIP33_A34643117F00277B93DEBAB70EC0697122_UIShapeHitTestingView",
        ].compactMap(NSClassFromString)

        private let reactNativeTextView: AnyClass? = NSClassFromString("RCTTextView")
        private let reactNativeImageView: AnyClass? = NSClassFromString("RCTImageView")
        // React Native New Architecture (Fabric) renders text and images with these component views
        // instead of RCTTextView/RCTImageView; react-native-svg draws its node hierarchy into RNSVGSvgView
        private let reactNativeParagraphView: AnyClass? = NSClassFromString("RCTParagraphComponentView")
        private let reactNativeImageComponentView: AnyClass? = NSClassFromString("RCTImageComponentView")
        private let reactNativeSvgView: AnyClass? = NSClassFromString("RNSVGSvgView")
        private let reactNativeSvgRenderableView: AnyClass? = NSClassFromString("RNSVGRenderable")
        private let reactNativeSvgGroupView: AnyClass? = NSClassFromString("RNSVGGroup")
        private let reactNativeSvgTextView: AnyClass? = NSClassFromString("RNSVGText")
        // These are usually views that don't belong to the current process and are most likely sensitive
        private let systemSandboxedView: AnyClass? = NSClassFromString("_UIRemoteView")

        // These layer types should be safe to ignore while masking
        private let swiftUISafeLayerTypes: [AnyClass] = [
            "_TtC7SwiftUIP33_E19F490D25D5E0EC8A24903AF958E34115ColorShapeLayer", // Solid-color filled shapes (Circle, Rectangle, SF Symbols etc.)
            "SwiftUI.GradientLayer", // Views like LinearGradient, RadialGradient, or AngularGradient
        ].compactMap(NSClassFromString)

        private let maskWalkClassKindCache = PostHogMaskWalkClassKindCache()

        static let dispatchQueue = DispatchQueue(label: "com.posthog.PostHogReplayIntegration",
                                                 target: .global(qos: .utility))

        private func isNotFlutter() -> Bool {
            // for the Flutter SDK, screen recordings are managed by Flutter SDK itself
            postHogSdkName != "posthog-flutter"
        }

        private func isNotReactNative() -> Bool {
            // for the React Native SDK, event-trigger evaluation is owned by the JS layer
            postHogSdkName != "posthog-react-native"
        }

        func install(_ postHog: PostHogSDK) -> PostHogIntegrationInstallResult {
            installIfNeeded(using: Self.integrationInstallState) {
                self.postHog = postHog
                replayQueue = postHog.replayQueue

                // Wire up as buffer delegate for the replay queue
                replayQueue?.bufferDelegate = self

                // Resolve event triggers and minimum duration from cached remote config (if available)
                if let cachedRemoteConfig = postHog.remoteConfig?.getRemoteConfig() {
                    updateEventTriggers(from: cachedRemoteConfig)
                }
                updateCachedMinimumDuration()

                // Buffer snapshots until the first live remote config resolves (unless it already has),
                // so a stale cached flag can't leak a recording the fresh config disallows.
                let awaiting = shouldAwaitFirstRemoteConfig()
                bufferingLock.withLock { awaitingFirstRemoteConfig = awaiting }

                // Subscribe to remote config changes (needed before start to update triggers)
                subscribeToRemoteConfig(postHog)

                // Subscribe to feature flag reloads so the buffer also resolves after reset()/identity
                // changes, which reload flags but not `/config` (the only path that fires applyRemoteConfig).
                featureFlagsLoadedToken = postHog.remoteConfig?.onFeatureFlagsLoaded.subscribe { [weak self] _ in
                    self?.resolveBufferFromFeatureFlags()
                }

                // Subscribe to event captures for trigger matching (needed before start to detect triggers)
                eventCapturedToken = postHog.onEventCaptured.subscribe { [weak self] event in
                    self?.handleEventCaptured(event: event.event)
                    self?.handleTriggerGroupsEventCaptured(event: event)
                }

                // Session changes are watched for the whole install, not only while recording: a
                // session that samples out stops recording, and the next session must still be
                // evaluated on its own so it can resume.
                sessionIdChangedToken = postHog.sessionManager.onSessionIdChanged.subscribe { [weak self] in
                    self?.handleSessionChanged()
                }
                observeGPUCaptureLifecycle(postHog)

                start()
            }
        }

        func uninstall(_ postHog: PostHogSDK) {
            uninstallIfNeeded(from: postHog, installedPostHog: self.postHog, state: Self.integrationInstallState) {
                stop()
                // Clear the pre-start listeners
                remoteConfigLoadedToken = nil
                featureFlagsLoadedToken = nil
                eventCapturedToken = nil
                sessionIdChangedToken = nil
                releaseGPUCapture()
                self.postHog = nil
                statusNotifyLock.withLock { lastNotifiedStatusKey = nil }

                // Clear buffer delegate
                replayQueue?.bufferDelegate = nil
                replayQueue = nil
            }
        }

        /// Returns true if event triggers are configured and the current session has not been activated yet.
        private func shouldWaitForEventTriggers() -> Bool {
            guard let postHog else { return false }

            guard let currentSessionId = postHog.sessionManager.getSessionId(readOnly: true) else {
                return false
            }

            if let remoteConfig = postHog.remoteConfig, remoteConfig.hasSessionRecordingTriggerGroups() {
                return remoteConfig.hasPendingSessionRecordingTriggerGroups(sessionId: currentSessionId)
            }

            let (triggers, activatedSession) = eventTriggersLock.withLock {
                (eventTriggers, triggerActivatedSessionId)
            }

            guard let triggers = triggers, !triggers.isEmpty else {
                return false
            }

            // Wait if this session has not been activated yet
            return activatedSession != currentSessionId
        }

        /// Starts session replay recording from an explicit request (`startSessionRecording` or install).
        /// Automatic paths (remote config, sampling, event triggers, session change) call `startRecording()`
        /// instead, so only an explicit request can establish manual-start provenance.
        func start() {
            // Record the intent before the gates below: the event-trigger gate can defer the actual start.
            // `startSessionRecording()` has already lifted the React Native stop latch and the explicit-stop
            // marker; install, the other caller, starts from a fresh instance.
            bufferingLock.withLock {
                explicitlyStopped = false
                if let config, !config.sessionReplay {
                    startedWithAutomaticDisabled = true
                }
            }
            if let postHog, let sessionId = postHog.sessionManager.getSessionId(readOnly: true) {
                // A $screen seen while stopped was not checked, also in a session that evaluated events.
                checkTriggerGroupsForNewSession(postHog: postHog, sessionId: sessionId)
            }
            updateCachedMinimumDuration()
            startRecording()
            notifyRecordingStatusChanged()
        }

        /// `config.sessionReplay` controls automatic starts; a recording explicitly started while it was
        /// off is allowed to resume (e.g. into a new session) until an explicit stop. Under React Native an
        /// explicit stop blocks automatic starts until the next explicit start. Caller holds
        /// `bufferingLock` and passes `config?.sessionReplay` read before taking it: the `config` getter
        /// takes the SDK's setupLock, whose holders (optOut(), stopSessionRecording()) take `bufferingLock`.
        private func isAutomaticStartPermittedLocked(sessionReplay: Bool?) -> Bool {
            guard let sessionReplay, !stoppedByReactNative else { return false }
            return sessionReplay || startedWithAutomaticDisabled
        }

        /// Flips `isEnabled` and resets the buffering state in one lock acquisition, re-checking the
        /// automatic-start permission under that same lock: an explicit `stop()` that lands between the
        /// early gate in `startRecording()` and this claim clears the marker first, so it wins for `isEnabled`.
        /// With `respectExplicitStop`, an explicit stop landing after the caller's own check wins the same way.
        private func claimRecording(respectExplicitStop: Bool) -> Bool {
            let awaiting = shouldAwaitFirstRemoteConfig()
            let sessionReplay = config?.sessionReplay
            let claimed = bufferingLock.withLock { () -> Bool in
                guard !isEnabled, !(respectExplicitStop && explicitlyStopped),
                      isAutomaticStartPermittedLocked(sessionReplay: sessionReplay) else { return false }
                isEnabled = true
                // Recording is back on, so the stop no longer describes it: left set, the marker would
                // keep a later sampled-out session from handing over to the next sampled-in one.
                explicitlyStopped = false
                stoppedSessionId = nil
                hasPassedMinimumDuration = false
                awaitingFirstRemoteConfig = awaiting
                return true
            }
            if claimed {
                discardReplayBuffer()
            }
            return claimed
        }

        private func startRecording(respectExplicitStop: Bool = false) {
            guard let postHog, !isEnabled else { return }

            let sessionReplay = config?.sessionReplay
            guard bufferingLock.withLock({ isAutomaticStartPermittedLocked(sessionReplay: sessionReplay) }) else {
                hedgeLog("[Session Replay] Automatic replay is disabled in config and no manual start is pending. Skipping start.")
                return
            }

            // Check if we should wait for event triggers before starting
            if shouldWaitForEventTriggers() {
                if postHog.remoteConfig?.hasSessionRecordingTriggerGroups() == true {
                    hedgeLog("[Session Replay] Trigger groups configured. Integration will not start until one activates.")
                    return
                }
                let triggers = eventTriggersLock.withLock { eventTriggers } ?? []
                hedgeLog("[Session Replay] Event triggers configured. Integration will not start until any of these events are captured: \(triggers)")
                return
            }

            // Check sampling before starting timers and listeners
            if let sessionId = postHog.sessionManager.getSessionId(readOnly: true),
               !shouldRecordSession(postHog: postHog, sessionId: sessionId)
            {
                hedgeLog("[Session Replay] Session \(sessionId) not sampled for recording. Skipping start.")
                return
            }

            guard claimRecording(respectExplicitStop: respectExplicitStop) else { return }

            // flutter captures snapshots, so we don't need to capture them here
            if isNotFlutter() { startCaptureScheduler(postHog: postHog) }

            // Before dispatch, so a touch handler can't hide a masked view ahead of the mask check
            let applicationEventPublisher = DI.main.applicationEventPublisher
            applicationEventToken = applicationEventPublisher.onApplicationEventWillDispatch.subscribe { [weak self] event, date in
                self?.captureBackoff.wake()
                self?.handleApplicationEvent(event: event, date: date)
            }

            // Install plugins. The full remote config survives reset() (project-level), so plugin
            // enablement re-arms when the integration restarts after an identity change.
            let pluginTypes = postHog.config.sessionReplayConfig.getPluginTypes()
            let remoteConfig = postHog.remoteConfig?.getRemoteConfig()
            stopInstalledPlugins()
            let pluginsToStart = installedPluginsLock.withLock {
                for pluginType in pluginTypes {
                    if !pluginType.isEnabledRemotely(remoteConfig: remoteConfig) {
                        hedgeLog("[Session Replay] Plugin \(pluginType) skipped - disabled by cached remote config")
                        continue
                    }
                    let plugin = pluginType.init()
                    installedPlugins.append(plugin)
                }
                return installedPlugins
            }

            for plugin in pluginsToStart {
                plugin.start(postHog: postHog)
            }

            // Start listening to application background events and pause all plugins
            let applicationLifecyclePublisher = DI.main.appLifecyclePublisher
            applicationBackgroundedToken = applicationLifecyclePublisher.onDidEnterBackground.subscribe { [weak self] in
                self?.pauseAllPlugins()
                self?.sendPendingEvents(flush: true)
            }

            // Start listening to application foreground events and resume all plugins
            applicationForegroundedToken = applicationLifecyclePublisher.onDidBecomeActive.subscribe { [weak self] in
                // The screen has almost certainly changed while the app was away, so the first frame
                // back must not wait out an idle interval accrued before backgrounding.
                self?.captureBackoff.wake()
                self?.didBecomeActive()
            }

            // An out-of-memory kill often follows a memory warning and runs no crash handler, so write the pending
            // touches to the replay queue's files now. No flush: the upload would allocate while memory is short, and
            // the queued files are sent on the next launch.
            memoryWarningSendObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                               object: nil, queue: nil)
            { [weak self] _ in
                self?.sendPendingEvents()
            }

            prewarmGPUCapture(postHog)
            hedgeLog("Session replay recording started.")
            notifyRecordingStatusChanged()
        }

        /// The crash-context snapshot (`PostHogSDK.notifyContextDidChange`) is replayed verbatim on the
        /// next launch, so refresh it whenever `$recording_status` can change. Never call this while
        /// holding `bufferingLock`: it re-enters `debugProperties()`.
        private func notifyRecordingStatusChanged() {
            guard let postHog else { return }
            postHog.reconcileReplayNetworkLifecycle()
            // Every recording-state change comes through here: a stop, a remote disable or a released hold.
            revalidatePendingEvents()

            let key = Self.statusKey(debugProperties())
            let changed = statusNotifyLock.withLock { () -> Bool in
                guard lastNotifiedStatusKey != key else { return false }
                lastNotifiedStatusKey = key
                return true
            }
            guard changed else { return }

            postHog.notifyContextDidChange()
        }

        /// Stops session replay recording from an explicit request (`stopSessionRecording` or uninstall) and
        /// forgets any manual start, so with `config.sessionReplay == false` nothing restarts until the app
        /// calls `start()` again. Internal stops call `stopRecording()` so a manual recording can resume.
        func stop() {
            // `stop()` may hold the SDK's setup lock: reading the session only takes the session manager's own lock.
            let sessionId = postHog?.sessionManager.getSessionId(readOnly: true)
            // One acquisition with the `isEnabled` flip: an automatic start claiming between the two
            // would clear `explicitlyStopped` and then be stopped here with no marker left. Marking the stopped
            // session in it too means a batch timer that runs before the final send below still keeps the
            // records. Records of a session whose first remote config is pending would be cleared with its frames.
            let wasEnabled = bufferingLock.withLock { () -> Bool in
                startedWithAutomaticDisabled = false
                stoppedByReactNative = !isNotReactNative()
                explicitlyStopped = true
                let wasEnabled = isEnabled
                isEnabled = false
                stoppedSessionId = wasEnabled && !awaitingFirstRemoteConfig ? sessionId : nil
                return wasEnabled
            }
            if wasEnabled {
                tearDownRecording()
                sendPendingEvents(flush: true)
            }
            // Also stops plugins installed while the recorder was off, which `tearDownRecording()` never sees.
            stopInstalledPlugins()
            notifyRecordingStatusChanged()
        }

        /// An explicit `startSessionRecording()` request means the app wants recording, even when this
        /// call itself cannot start yet (flag not active, no session id): lift what the last explicit
        /// stop left behind, so a refused request doesn't keep automatic starts (under React Native) or
        /// the next session blocked until the app asks again.
        func clearExplicitStop() {
            bufferingLock.withLock {
                stoppedByReactNative = false
                explicitlyStopped = false
            }
            notifyRecordingStatusChanged()
        }

        /// Note: This does not clear remoteConfigLoadedToken, eventCapturedToken or sessionIdChangedToken
        /// as those are managed by install/uninstall.
        private func stopRecording() {
            guard isEnabled else { return }
            bufferingLock.withLock { isEnabled = false }
            postHog?.reconcileReplayNetworkLifecycle()
            tearDownRecording()
        }

        private func tearDownRecording() {
            resetViews()

            // stop listening to `UIApplication.sendEvent`
            applicationEventToken = nil
            // stop listening to Application lifecycle events
            applicationBackgroundedToken = nil
            applicationForegroundedToken = nil
            if let observer = memoryWarningSendObserver {
                NotificationCenter.default.removeObserver(observer)
                memoryWarningSendObserver = nil
            }
            // drop replay's demand on the shared run-loop publisher
            stopCaptureScheduler()
            stopInstalledPlugins()
            // Main thread only: a later start must not trust occluders settled before this stop.
            if Thread.isMainThread {
                lastSettledOccluders = [:]
            } else {
                DispatchQueue.main.async { [weak self] in self?.lastSettledOccluders = [:] }
            }

            hedgeLog("Session replay recording stopped.")
            notifyRecordingStatusChanged()
        }

        func isActive() -> Bool {
            bufferingLock.withLock { isEnabled }
        }

        /// Replay is intentionally off, locally (not installed, explicitly stopped, or automatic replay
        /// disabled with no manual start) or remotely. Not a `$recording_status` check: sampled-out and
        /// trigger-pending sessions also report `disabled` but keep their diagnostics.
        var isReplayOff: Bool {
            guard let postHog else { return true }
            // Read before `bufferingLock`, see isAutomaticStartPermittedLocked.
            let sessionReplay = config?.sessionReplay ?? false
            let (enabled, locallyOff) = bufferingLock.withLock {
                (isEnabled, explicitlyStopped || (!sessionReplay && !startedWithAutomaticDisabled))
            }
            // A running recorder is never off, so `disabled` never contradicts isSessionReplayActive().
            // Running means recording, not just enabled: the first `/config` leaves a remotely-off
            // recorder enabled with the capturer gated on the flag.
            if enabled, postHog.remoteConfig?.isSessionReplayFlagActive() ?? false { return false }
            return locallyOff || (postHog.remoteConfig?.isSessionRecordingRemotelyDisabled() ?? false)
        }

        private func resetViews() {
            // Ensure thread-safe access to windowViews
            windowViewsLock.withLock {
                windowViews.removeAllObjects()
            }
        }

        /// Determines whether the given session should be recorded based on sample rate configuration.
        /// Local config sample rate takes precedence over remote config.
        /// Returns `true` if no sample rate is configured (record everything).
        private func shouldRecordSession(postHog: PostHogSDK, sessionId: String) -> Bool {
            let localSampleRate = postHog.config.sessionReplayConfig.sampleRate?.doubleValue

            if let remoteConfig = postHog.remoteConfig, remoteConfig.hasSessionRecordingTriggerGroups() {
                // The local rate still takes precedence under v2: it caps whatever the groups allow.
                guard remoteConfig.isSessionRecordingPermittedByTriggerGroups(sessionId: sessionId) else {
                    return false
                }
                return localSampleRate.map { sampleOnProperty(sessionId, $0) } ?? true
            }

            let remoteSampleRate = postHog.remoteConfig?.getRecordingSampleRate()

            guard let sampleRate = localSampleRate ?? remoteSampleRate else {
                return true
            }

            return sampleOnProperty(sessionId, sampleRate)
        }

        private func reevaluateSampling(respectExplicitStop: Bool = false) {
            guard let postHog else { return }

            guard let sessionId = postHog.sessionManager.getSessionId(readOnly: true) else {
                return
            }

            let sampled = shouldRecordSession(postHog: postHog, sessionId: sessionId)

            if sampled, !isEnabled {
                hedgeLog("[Session Replay] Session \(sessionId) sampled for recording. Starting.")
                startRecording(respectExplicitStop: respectExplicitStop)
            } else if !sampled, isEnabled {
                hedgeLog("[Session Replay] Session \(sessionId) not sampled for recording. Stopping.")
                stopRecording()
            }
        }

        /// Called when session ID changes. Handles view reset, buffer clearing,
        /// sampling re-evaluation, and trigger state management.
        private func handleSessionChanged() {
            guard let postHog else { return }
            // Also when the session ends: the pending touches belong to the old one.
            revalidatePendingEvents()

            // The SDK's own session-change subscriber snapshots the crash context before this handler
            // runs, so re-snapshot once the buffering/trigger state below has settled.
            defer { notifyRecordingStatusChanged() }

            guard let currentSessionId = postHog.sessionManager.getSessionId(readOnly: true) else {
                return
            }

            // Always reset views on session change
            if isEnabled {
                resetViews()
                // An idle interval accrued in the previous session must not delay this one's first frame.
                captureBackoff.wake()
            }

            // Reset minimum duration buffering state for the new session
            resetBufferingState(for: postHog)

            // Before the pending check below, so a group matching the current screen records this session.
            // While stopped, the next explicit start() runs it instead.
            if !isExplicitlyStopped {
                checkTriggerGroupsForNewSession(postHog: postHog, sessionId: currentSessionId)
            }

            updateCachedMinimumDuration()

            if postHog.remoteConfig?.hasPendingSessionRecordingTriggerGroups(sessionId: currentSessionId) == true {
                if isEnabled {
                    hedgeLog("[Session Replay] New session \(currentSessionId), stopping until a trigger group matches")
                    stopRecording()
                }
                return
            }

            let (triggers, activatedSession) = eventTriggersLock.withLock {
                (eventTriggers, triggerActivatedSessionId)
            }

            // If triggers are configured and this session hasn't been activated, stop the integration
            if let triggers = triggers, !triggers.isEmpty, activatedSession != currentSessionId {
                if isEnabled {
                    hedgeLog("[Session Replay] New session \(currentSessionId), stopping until event trigger is matched")
                    stopRecording()
                }
                return
            }

            // An explicit stop holds until recording next starts; only a stop that sampling or
            // triggers caused is re-evaluated for the new session.
            guard isEnabled || !bufferingLock.withLock({ explicitlyStopped }) else { return }

            // A later `/config` that turned the flag off stopped recording; a new session must not
            // restart it. Only the remote config path resumes it, once the flag is back on.
            guard isEnabled || postHog.remoteConfig?.isSessionReplayFlagActive() == true else { return }

            #if TESTING
                Self.onSessionChangeGatesPassedForTesting?()
            #endif

            // An explicit stop can still land after the gate above, so the claim re-checks it.
            reevaluateSampling(respectExplicitStop: true)
        }

        /// Resets buffering state for a new session — clears the buffer, marks as not yet passed
        /// minimum duration, and re-arms the first-remote-config gate only while the first `/config`
        /// is still pending (e.g. a session rotation during an offline cold start). Once any `/config`
        /// attempt has completed the gate stays disarmed — including across reset(), which keeps the
        /// fetched config — so recording is not re-buffered. `claimRecording()` does the same reset
        /// while flipping `isEnabled`.
        private func resetBufferingState(for _: PostHogSDK) {
            let awaiting = shouldAwaitFirstRemoteConfig()
            bufferingLock.withLock {
                hasPassedMinimumDuration = false
                awaitingFirstRemoteConfig = awaiting
            }

            // Clear any buffered events from previous session
            discardReplayBuffer()
        }

        private func shouldAwaitFirstRemoteConfig() -> Bool {
            guard let remoteConfig = postHog?.remoteConfig else { return false }
            return !remoteConfig.hasFetchedRemoteConfig
        }

        func applyRemoteConfig(remoteConfig: [String: Any]?) {
            // Every branch below can move a reported value without calling startRecording()/stopRecording() — a changed
            // minimum duration or a replaced trigger list, say — so re-snapshot once at the end
            // regardless. `notifyRecordingStatusChanged` drops the call when nothing actually moved.
            defer { notifyRecordingStatusChanged() }

            // Before anything reads the groups: the screen the app is on may activate one this config loaded.
            recheckTriggerGroupsScreen()
            updatePlugins(from: remoteConfig)
            updateEventTriggers(from: remoteConfig)
            let droppedForMasking = updateMasking(from: remoteConfig)
            let droppedForNetworkPayload = updateRemoteNetworkPayloadCapture(from: remoteConfig)
            updateCachedMinimumDuration()

            // `processSessionRecordingConfig` flipped `sessionReplayFlagActive` before this callback,
            // so this reads the fresh decision.
            let flagActive = postHog?.remoteConfig?.isSessionReplayFlagActive() ?? false

            // Mark the authoritative `/config` as resolved (lets the feature-flags path resolve the
            // buffer after a failed first attempt), remembering whether this was the first one.
            let gatedOnLinkedFlag = postHog?.remoteConfig?.isRecordingGatedOnLinkedFlag() ?? false
            let wasFirstRemoteConfig = bufferingLock.withLock { () -> Bool in
                let first = !didApplyRemoteConfig || (gatedOnLinkedFlag && !didLoadFlagsAfterRemoteConfig)
                didApplyRemoteConfig = true
                didResolveRemoteConfig = true
                return first
            }

            // For linkedFlag-gated recording the flag value isn't fresh at `/config` — `/flags` lands
            // just after and re-evaluates it. Defer the first-config buffer resolve to that imminent
            // `/flags` reload so the opening window isn't migrated on a stale flag. Only defer when a
            // `/flags` reload will actually follow (preloadFeatureFlags); otherwise resolve here against
            // the cached flag, since nothing else would ever resolve the buffer (it would buffer then
            // drop the whole session).
            let deferToFeatureFlags = wasFirstRemoteConfig
                && (postHog?.config.preloadFeatureFlags ?? false)
                && gatedOnLinkedFlag

            if !deferToFeatureFlags {
                resolveFirstRemoteConfigBuffer(
                    flagActive: flagActive,
                    droppedForMasking: droppedForMasking,
                    droppedForNetworkPayload: droppedForNetworkPayload
                )
            }

            if !flagActive, !wasFirstRemoteConfig {
                // A later `/config` turning the flag off is a genuine mid-session disable (flags are
                // loaded by now), so stop immediately instead of waiting for session rotation. The
                // first `/config` is intentionally skipped: for a linkedFlag config it can evaluate
                // false before `/flags` lands, and the capturer self-gates on the flag meanwhile, so
                // recording resumes if `/flags` turns it on — a stopRecording() here would never restart.
                stopRecording()
            } else if postHog?.remoteConfig?.hasSessionRecordingTriggerGroups() == true {
                reevaluateTriggerGroups(respectExplicitStop: true)
            } else {
                reevaluateSampling(respectExplicitStop: true)
            }

            // Only after the fresh config has decided: a reload that lowers the minimum and also
            // excludes this session must leave the held window unpersisted.
            releaseHeldWindowIfDue()
        }

        /// Drops the buffer if recording isn't permitted, else hands it to the minimum-duration gate
        /// (not a force-flush). The `awaitingFirstRemoteConfig` flip is atomic under `bufferingLock`;
        /// the clear/migrate runs after the lock to keep buffer I/O out of the critical section.
        private func resolveFirstRemoteConfigBuffer(
            flagActive: Bool,
            droppedForMasking: Bool,
            droppedForNetworkPayload: Bool = false
        ) {
            // Read `isEnabled` in the same acquisition as the awaiting flip: an explicit stop() while
            // buffering must drop the window too, or the first `/config` migrates snapshots the
            // recorder was asked to stop.
            let (wasAwaiting, recordingPermitted) = bufferingLock.withLock { () -> (Bool, Bool) in
                guard awaitingFirstRemoteConfig else { return (false, false) }
                awaitingFirstRemoteConfig = false
                return (true, isEnabled)
            }

            guard wasAwaiting else { return }

            // The dropped window was unmasked or captured payloads now disabled remotely.
            // Kept activity starts again from the next frame.
            guard !droppedForMasking, !droppedForNetworkPayload else {
                notifyRecordingStatusChanged()
                return
            }

            // Keep the buffered opening window only if this session is recordable under the fresh
            // config — flag on, still sampled in, and not gated behind a not-yet-fired event trigger.
            // A stale cache that recorded the window for a session the fresh config now excludes (sampled
            // out, or newly trigger-gated) must drop it, not migrate it, or it leaks against the fresh
            // policy — `startRecording()` enforces the same gates. These mirror the flag-off discard path.
            if recordingPermitted, flagActive, isCurrentSessionSampledIn(), !shouldWaitForEventTriggers(), let replayQueue {
                migrateBufferIfMinimumDurationMet(replayQueue)
            } else {
                discardReplayBuffer()
            }
            notifyRecordingStatusChanged()
        }

        private func isCurrentSessionSampledIn() -> Bool {
            guard let postHog,
                  let sessionId = postHog.sessionManager.getSessionId(readOnly: true)
            else {
                return false
            }
            return shouldRecordSession(postHog: postHog, sessionId: sessionId)
        }

        /// A lowered minimum (an event or flags reload activating a group with a lower one, or a
        /// config reload) can end the hold with snapshots still buffered. `isBuffering` is then false, so
        /// later snapshots persist directly and the buffer callback never runs again, stranding the
        /// opening window. Run that callback's gated check once more: it still waits for the first
        /// config, requires active replay, and migrates only once the (new) minimum is met.
        private func releaseHeldWindowIfDue() {
            guard let replayQueue, replayQueue.bufferDepth > 0 else { return }
            replayQueueDidBufferSnapshot(replayQueue)
        }

        /// Migrates the buffer to the persisted queue when it should be flushed now — no minimum
        /// duration is configured, or the buffered window already spans it — and otherwise leaves it
        /// buffering for the minimum-duration window. The caller must have confirmed replay is active.
        /// Returns whether it migrated; the caller owns the crash-context re-snapshot.
        @discardableResult
        private func migrateBufferIfMinimumDurationMet(_ replayQueue: PostHogReplayQueue) -> Bool {
            let minimumDuration = bufferingLock.withLock { cachedMinimumDuration }

            let migratedEpoch = replayQueue.bufferEpoch
            guard let minimumDuration, minimumDuration > 0 else {
                bufferingLock.withLock { hasPassedMinimumDuration = true }
                if replayQueue.migrateBufferToQueue() {
                    clearBufferedNetworkPayloadEpochs(matching: migratedEpoch)
                }
                return true
            }

            guard (replayQueue.bufferDuration ?? 0) >= minimumDuration else { return false }

            hedgeLog("[Session Replay] Minimum duration met. Migrating \(replayQueue.bufferDepth) buffered events to replay queue.")
            // Flip state before migration so new snapshots don't keep entering the buffer during long-running migrations.
            bufferingLock.withLock { hasPassedMinimumDuration = true }
            guard replayQueue.migrateBufferToQueue() else {
                // The span came from frames a mask turn-on is about to drop.
                bufferingLock.withLock { hasPassedMinimumDuration = false }
                return false
            }
            clearBufferedNetworkPayloadEpochs(matching: migratedEpoch)
            return true
        }

        /// Resolves the buffer from a feature-flags reload — covers two paths:
        /// (a) the **fallback** path after a failed first `/config` (offline launch), where
        /// `applyRemoteConfig` never runs but a `/flags` reload still fires, and
        /// (b) the **linkedFlag-deferred** path where the first `/config` succeeded but routed the
        /// buffer resolve to the imminent `/flags` reload (the linkedFlag value isn't fresh until then).
        /// Only acts once a `/config` attempt has completed, so it never resolves from a
        /// pre-`/config` cache. The capturer self-gates on flag-off, so no stopRecording() is needed here.
        private func resolveBufferFromFeatureFlags() {
            bufferingLock.withLock {
                if didApplyRemoteConfig { didLoadFlagsAfterRemoteConfig = true }
            }
            reevaluateTriggerGroups(respectExplicitStop: true)
            // A flags reload can activate a flag-conditioned group with a lower minimum.
            releaseHeldWindowIfDue()

            // A completed `/config` attempt (success or failure) makes the cached recording config as
            // fresh as it will get; latch that locally so later reloads can still resolve.
            let configAttempted = postHog?.remoteConfig?.hasFetchedRemoteConfig == true
            // `wasResolved == false && canResolve == true` means applyRemoteConfig never ran for this
            // process — i.e. the first /config attempt terminally failed and this is the fallback path.
            let (canResolve, isFallback) = bufferingLock.withLock { () -> (Bool, Bool) in
                let wasResolved = didResolveRemoteConfig
                if configAttempted { didResolveRemoteConfig = true }
                let canResolve = didResolveRemoteConfig && awaitingFirstRemoteConfig
                return (canResolve, canResolve && !wasResolved)
            }
            // A reload that doesn't resolve the buffer can still flip the linked flag, which
            // `$sdk_debug_replay_linked_flag_trigger_status` reads live; keep the crash context current.
            guard canResolve else { return notifyRecordingStatusChanged() }

            if isFallback {
                hedgeLog("[Session Replay] First /config attempt did not complete. Falling back to the disk-cached recording config.")
            }

            // `/config` stores its result before posting `applyRemoteConfig` to main, so a flags reload
            // queued ahead of that post would otherwise resolve the buffer under the old mask.
            let latestRemoteConfig = postHog?.remoteConfig?.getRemoteConfig()
            let droppedForMasking = updateMasking(from: latestRemoteConfig)
            let droppedForNetworkPayload = updateRemoteNetworkPayloadCapture(from: latestRemoteConfig)
            let flagActive = postHog?.remoteConfig?.isSessionReplayFlagActive() ?? false
            resolveFirstRemoteConfigBuffer(
                flagActive: flagActive,
                droppedForMasking: droppedForMasking,
                droppedForNetworkPayload: droppedForNetworkPayload
            )
        }

        /// A lowered minimum releases the held window, a raised one leaves already released snapshots alone.
        func minimumDurationOverrideDidChange() {
            updateCachedMinimumDuration()
            releaseHeldWindowIfDue()
            notifyRecordingStatusChanged()
        }

        private func updateCachedMinimumDuration() {
            guard let postHog else { return }

            let minimumDuration: TimeInterval?
            // A hybrid host that evaluates trigger groups itself sets this; it wins over remote config.
            if let override = postHog.sessionReplayMinimumDurationOverride {
                minimumDuration = override
            } else if let remoteConfig = postHog.remoteConfig, remoteConfig.hasSessionRecordingTriggerGroups() {
                minimumDuration = postHog.sessionManager.getSessionId(readOnly: true)
                    .flatMap { remoteConfig.getSessionRecordingTriggerGroupsMinimumDuration(sessionId: $0) }
            } else {
                minimumDuration = postHog.remoteConfig?.getRecordingMinimumDuration()
            }
            bufferingLock.withLock {
                cachedMinimumDuration = minimumDuration
            }
        }

        func handleApplicationEvent(event: UIEvent, date: Date, window: UIWindow? = nil) {
            guard let postHog, postHog.config.sessionReplayConfig.captureTouches,
                  postHog.isSessionReplayActive()
            else {
                return
            }

            guard event.type == .touches else {
                return
            }

            guard let window = window ?? UIApplication.getCurrentWindow() else {
                return
            }

            guard let touches = event.touches(for: window) else {
                return
            }

            // capture necessary touch information on the main thread before performing any asynchronous operations
            // - this ensures that UITouch associated objects like UIView, UIWindow, or [UIGestureRecognizer] are still valid.
            // - these objects may be released or erased by the system if accessed asynchronously, resulting in invalid/zeroed-out touch coordinates
            // A layered frame is drawn in its base window's space, so its touches are too.
            let recorded = touches.compactMap { recordableTouch($0, in: window) }
            let space = recorded.isEmpty ? window : (Self.screenshotLayers(for: window).first ?? window)
            let touchInfo = recorded.map {
                (phase: $0.phase, location: window.convert($0.location, to: space))
            }

            // A touch is user activity, so this read can start a new session. The touch belongs to
            // that session, and the block below can run much later.
            guard let sessionId = postHog.sessionManager.getSessionId(at: date) else {
                return
            }
            let epoch = postHog.replayQueue?.bufferEpoch

            PostHogReplayIntegration.dispatchQueue.async { [touchInfo, weak self, weak postHog = postHog] in
                // captured weakly since integration may have uninstalled by now
                guard let postHog, postHog.isRecordingReplay(in: sessionId) else { return }

                var snapshotsData: [Any] = []
                for touch in touchInfo {
                    let type = touch.phase == .began ? 7 : 9

                    // we keep a failsafe here just in case, but this will likely never be triggered
                    guard touch.location != .zero else {
                        continue
                    }

                    let posX = touch.location.x.toInt() ?? 0
                    let posY = touch.location.y.toInt() ?? 0

                    // if the id is 0, BE transformer will set it to the virtual bodyId
                    let touchData: [String: Any] = ["id": 0, "pointerType": 2, "source": 2, "type": type, "x": posX, "y": posY]

                    let data: [String: Any] = ["type": 3, "data": touchData, "timestamp": date.toMillis()]
                    snapshotsData.append(data)
                }
                if !snapshotsData.isEmpty {
                    self?.bufferEvents(snapshotsData, sessionId: sessionId, epoch: epoch, date: date, postHog: postHog)
                }
            }
        }

        /// Sends rrweb records (console logs, network requests) as a replay `$snapshot` now, together with any
        /// touches still waiting in the batch. Any thread. `date` is when they happened, and `sessionId` the session
        /// they belong to. Not batched, so a log line or request doesn't wait in memory for up to the batch delay and
        /// get lost if the app crashes meanwhile. Capture is still asynchronous: a crash immediately after the record,
        /// such as in the request's own completion handler, can still lose it.
        func captureEvents(
            _ records: [Any],
            sessionId: String,
            date: Date,
            transform: (([Any]) -> [Any]?)? = nil,
            onComplete: (() -> Void)? = nil
        ) {
            let epoch = postHog?.replayQueue?.bufferEpoch
            Self.dispatchQueue.async { [weak self, weak postHog = postHog] in
                defer { onComplete?() }
                guard let self, let postHog, postHog.isRecordingReplay(in: sessionId) else { return }
                let payloadGenerations = networkPayloadLock.withLock { self.networkPayloadDisableGenerations }
                let resolvedRecords: [Any]
                if let transform {
                    guard let updated = transform(records), !updated.isEmpty else { return }
                    resolvedRecords = updated
                } else {
                    resolvedRecords = records
                }
                bufferEvents(
                    resolvedRecords,
                    sessionId: sessionId,
                    epoch: epoch,
                    date: date,
                    postHog: postHog,
                    sendNow: true,
                    payloadGenerations: payloadGenerations
                )
            }
        }

        /// How long a batch waits for another record before it is sent (`idle`), and how long it can wait after
        /// its first record (`max`), so a steady stream still sends regularly.
        #if TESTING
            static var batchDelays: (idle: TimeInterval, max: TimeInterval) = (idle: 0.5, max: 2)
        #else
            static let batchDelays: (idle: TimeInterval, max: TimeInterval) = (idle: 0.5, max: 2)
        #endif
        /// A batch is sent once it holds this many records, so a long stream of touches can't grow one event past
        /// the upload size limit, where the queue drops it along with the touches in it.
        static let maxBatchRecords = 100

        /// Holds touches and sends them as one `$snapshot`, instead of one event per touch. The queue writes each
        /// event to its own file, and touch-heavy use (Apple Pencil) would write thousands of them. Each record keeps
        /// its own timestamp. A batch never mixes sessions or recording windows. Records still pending when their
        /// session changes, their window is discarded, or remote config disallows them are dropped. `sendNow` adds
        /// `records` and sends the batch right away instead of scheduling it. Dispatch queue only.
        private func bufferEvents(_ records: [Any], sessionId: String, epoch: Int?, date: Date, postHog: PostHogSDK,
                                  sendNow: Bool = false,
                                  payloadGenerations: PostHogNetworkPayloadDisableGenerations? = nil)
        {
            if pendingEventsSessionId != sessionId || pendingEventsEpoch != epoch {
                sendBufferedEvents(postHog: postHog)
            }
            if pendingEvents.isEmpty {
                pendingEventsSessionId = sessionId
                pendingEventsEpoch = epoch
                pendingEventsDate = date
                pendingEventsDeadline = .now() + Self.batchDelays.max
            }
            recordBufferedNetworkPayloadFlags(records, epoch: epoch, postHog: postHog)
            pendingEvents.append(contentsOf: records)
            if sendNow || pendingEvents.count >= Self.maxBatchRecords {
                sendBufferedEvents(postHog: postHog, payloadGenerations: payloadGenerations)
                return
            }

            pendingEventsSend?.cancel()
            let send = DispatchWorkItem { [weak self, weak postHog] in
                self?.sendBufferedEvents(postHog: postHog)
            }
            pendingEventsSend = send
            Self.dispatchQueue.asyncAfter(deadline: min(.now() + Self.batchDelays.idle, pendingEventsDeadline), execute: send)
            mirrorPendingEvents(postHog: postHog)
        }

        /// Hands the pending records (only touches: other records are sent at once) to the crash report, so a crash
        /// before the batch is sent still delivers them on the next launch. Only records the send would keep, and
        /// not while the recording is held back (minimum duration, first remote config), so a crashed session that
        /// sent no frames doesn't get touches alone. Dispatch queue only.
        private func mirrorPendingEvents(postHog: PostHogSDK) {
            guard let sessionId = pendingEventsSessionId, let date = pendingEventsDate,
                  pendingEventsEpoch == postHog.replayQueue?.bufferEpoch, !isBuffering,
                  postHog.isRecordingReplay(in: sessionId)
            else {
                clearPendingEventsMirror(postHog: postHog)
                return
            }
            pendingEventsMirrored = true
            postHog.onPendingReplayTouchesChanged.invoke([
                // The user the send would use: a reset that changes it also changes the session, which drops the batch.
                "distinct_id": postHog.getDistinctId(),
                "$session_id": sessionId,
                "timestamp": date.toMillis(),
                "records": pendingEvents,
            ])
        }

        /// Re-checks the pending records after the recording state changed: drops them, and their copy in the crash
        /// report, once the send would drop them (stopped, disallowed, window discarded), and copies them to the crash
        /// report once a hold is released. Any thread.
        private func revalidatePendingEvents() {
            Self.dispatchQueue.async { [weak self] in
                guard let self, let postHog, let sessionId = pendingEventsSessionId else { return }
                if isSendable(sessionId: sessionId, epoch: pendingEventsEpoch, postHog: postHog) {
                    mirrorPendingEvents(postHog: postHog)
                } else {
                    sendBufferedEvents(postHog: postHog)
                }
            }
        }

        /// Whether a batch of `sessionId` recorded in `epoch` can still be sent. The replay queue decides from its
        /// state on arrival, so a batch sent after its session stopped recording, changed, had its window discarded or
        /// was disallowed by remote config would leak or land in the wrong buffer.
        private func isSendable(sessionId: String, epoch: Int?, postHog: PostHogSDK) -> Bool {
            guard epoch == postHog.replayQueue?.bufferEpoch else { return false }
            let stopped = bufferingLock.withLock { stoppedSessionId }
            let finalizesStop = sessionId == stopped
                && postHog.sessionManager.getSessionId(readOnly: true) == sessionId
                && postHog.remoteConfig?.isSessionReplayFlagActive() == true
            return finalizesStop || postHog.isRecordingReplay(in: sessionId)
        }

        /// Discards the held replay window, and the pending records recorded in it.
        private func discardReplayBuffer() {
            replayQueue?.clearBuffer()
            let currentEpoch = replayQueue?.bufferEpoch
            networkPayloadLock.withLock {
                if currentEpoch == nil || bufferedNetworkHeadersEpoch != currentEpoch {
                    bufferedNetworkHeadersEpoch = nil
                }
                if currentEpoch == nil || bufferedNetworkBodiesEpoch != currentEpoch {
                    bufferedNetworkBodiesEpoch = nil
                }
            }
            revalidatePendingEvents()
        }

        private func clearBufferedNetworkPayloadEpochs(matching epoch: Int) {
            networkPayloadLock.withLock {
                if bufferedNetworkHeadersEpoch == epoch {
                    bufferedNetworkHeadersEpoch = nil
                }
                if bufferedNetworkBodiesEpoch == epoch {
                    bufferedNetworkBodiesEpoch = nil
                }
            }
        }

        private func recordBufferedNetworkPayloadFlags(_ records: [Any], epoch: Int?, postHog: PostHogSDK) {
            guard isBuffering else { return }
            let presence = Self.networkPayloadPresence(in: records)
            guard presence.headers || presence.bodies else { return }
            guard let currentEpoch = postHog.replayQueue?.bufferEpoch,
                  epoch == nil || epoch == currentEpoch
            else {
                return
            }
            networkPayloadLock.withLock {
                if presence.headers {
                    bufferedNetworkHeadersEpoch = currentEpoch
                }
                if presence.bodies {
                    bufferedNetworkBodiesEpoch = currentEpoch
                }
            }
        }

        private static func networkPayloadPresence(in records: [Any]) -> (headers: Bool, bodies: Bool) {
            var hasHeaders = false
            var hasBodies = false
            for entry in records {
                guard let record = entry as? [String: Any],
                      let data = record["data"] as? [String: Any],
                      (data["plugin"] as? String) == "rrweb/network@1",
                      let payload = data["payload"] as? [String: Any],
                      let requests = payload["requests"] as? [[String: Any]]
                else {
                    continue
                }
                for request in requests {
                    if !hasHeaders,
                       !isNullValue(request["requestHeaders"]) || !isNullValue(request["responseHeaders"])
                    {
                        hasHeaders = true
                    }
                    if !hasBodies,
                       !isNullValue(request["requestBody"]) || !isNullValue(request["responseBody"])
                    {
                        hasBodies = true
                    }
                    if hasHeaders, hasBodies {
                        return (true, true)
                    }
                }
            }
            return (hasHeaders, hasBodies)
        }

        /// Dispatch queue only.
        private func clearPendingEventsMirror(postHog: PostHogSDK?) {
            guard pendingEventsMirrored else { return }
            pendingEventsMirrored = false
            postHog?.onPendingReplayTouchesChanged.invoke(nil)
        }

        /// Dispatch queue only.
        private func sendBufferedEvents(postHog: PostHogSDK?,
                                        payloadGenerations: PostHogNetworkPayloadDisableGenerations? = nil)
        {
            pendingEventsSend?.cancel()
            pendingEventsSend = nil
            let records = pendingEvents
            let sessionId = pendingEventsSessionId
            let epoch = pendingEventsEpoch
            let date = pendingEventsDate
            pendingEvents = []
            pendingEventsSessionId = nil
            pendingEventsEpoch = nil
            pendingEventsDate = nil
            // After the capture below, which queues the records, so a crash in between still has them in the report.
            defer { clearPendingEventsMirror(postHog: postHog) }

            guard let postHog, let sessionId, let date, !records.isEmpty,
                  isSendable(sessionId: sessionId, epoch: epoch, postHog: postHog) else { return }
            let capture = {
                postHog.capture(
                    "$snapshot",
                    properties: [
                        "$snapshot_source": "mobile",
                        "$snapshot_data": records,
                        "$session_id": sessionId,
                    ],
                    timestamp: date
                )
            }
            let presence = Self.networkPayloadPresence(in: records)
            if presence.headers || presence.bodies {
                let current = currentNetworkPayloadDisableGenerations
                let stamp = PostHogCapturedNetworkPayloadStamp(
                    generations: payloadGenerations ?? current,
                    hasHeaders: presence.headers,
                    hasBodies: presence.bodies
                )
                guard !stamp.isStale(against: current) else {
                    hedgeLog("[Session Replay] Skipping network snapshot: payload capture turned off after it was captured")
                    return
                }
                Self.withCaptureNetworkPayloadStamp(stamp, capture)
            } else {
                capture()
            }
        }

        /// Sends buffered records without waiting for the batch delay, then optionally flushes the replay queue,
        /// which a stop or backgrounding flushes before this send lands. Any thread. Reads the SDK's replay queue,
        /// not this integration's, which uninstall clears from another thread.
        func sendPendingEvents(flush: Bool = false) {
            Self.dispatchQueue.async { [weak self] in
                guard let self, let postHog else { return }
                sendBufferedEvents(postHog: postHog)
                if flush {
                    postHog.replayQueue?.flush()
                }
            }
        }

        /// `sessionId` is the session the frame was captured in. Defaults to the current one.
        func captureSnapshot(
            _ wireframe: RRScreenshotFrame,
            window: UIWindow,
            windowSize: CGSize,
            screenName: String?,
            postHog: PostHogSDK,
            timestampDate: Date,
            sessionId capturedSessionId: String? = nil,
            episodeFirstFrame: Bool = false
        ) {
            captureSnapshot([wireframe], window: window, windowSize: windowSize, screenName: screenName, postHog: postHog,
                            timestampDate: timestampDate, sessionId: capturedSessionId, episodeFirstFrame: episodeFirstFrame)
        }

        /// `wireframes` are one screen's window layers, bottom first. `window` is the bottom one: the meta event and the
        /// unchanged-frame check belong to it.
        func captureSnapshot(
            _ wireframes: [RRScreenshotFrame],
            window: UIWindow,
            windowSize: CGSize,
            screenName: String?,
            postHog: PostHogSDK,
            timestampDate: Date,
            sessionId capturedSessionId: String? = nil,
            episodeFirstFrame: Bool = false
        ) {
            let timestamp = timestampDate.toMillis()

            guard let sessionId = capturedSessionId ?? postHog.sessionManager.getSessionId(readOnly: true), !sessionId.isEmpty else {
                return
            }

            // Queued frames share this status; its fields are confined to dispatchQueue.
            let snapshotStatus = windowViewsLock.withLock {
                if let status = windowViews.object(forKey: window) {
                    return status
                }
                let status = ViewTreeSnapshotStatus()
                windowViews.setObject(status, forKey: window)
                return status
            }

            // Layers are stamped one by one, so a mask flag can turn on between them.
            let frameGenerations = wireframes.map(\.maskingGeneration)
            guard let oldestGeneration = frameGenerations.min() else {
                return
            }

            PostHogReplayIntegration.dispatchQueue.async { [weak self] in
                func maskTurnedOnSinceCollection() -> Bool {
                    let current = self?.currentMaskingGeneration
                    return frameGenerations.contains { $0 != current }
                }

                // A mask flag turned on after a layer was collected, so it may show content the
                // config now masks (fail closed).
                if maskTurnedOnSinceCollection() {
                    hedgeLog("[Session Replay] Skipping snapshot: a mask flag turned on after it was collected")
                    return
                }

                // A new bridge episode needs fresh metadata even if its opening render fails.
                if episodeFirstFrame {
                    snapshotStatus.sentMetaEvent = false
                    snapshotStatus.metaEventScreenName = nil
                }

                // Read-only first: between endSession() and startSession() the read below would create a session.
                guard postHog.isRecordingReplay(in: sessionId) else {
                    return
                }

                // Frames keep arriving on an idle screen and aren't user activity, so they can't rotate
                // an inactive session; the next touch or event does.
                guard postHog.sessionManager.getSessionId(at: timestampDate, keepingInactiveSession: true) == sessionId else {
                    return
                }

                // A session opens with its own meta event, whatever this window sent in the previous one.
                if snapshotStatus.sessionId != sessionId {
                    snapshotStatus.sessionId = sessionId
                    snapshotStatus.sentMetaEvent = false
                    snapshotStatus.metaEventScreenName = nil
                }

                let wireframeDicts = autoreleasepool { wireframes.map { $0.toDict() } }
                for wireframe in wireframes {
                    wireframe.image = nil
                    wireframe.maskableWidgets = nil
                }

                // Masking failed, so the only image left is the raw screenshot. Drop the
                // frame instead of sending content the config masks (fail closed).
                if wireframes.contains(where: \.maskRenderFailed) {
                    hedgeLog("[Session Replay] Skipping snapshot: the masked screenshot could not be rendered")
                    return
                }
                if wireframes.count > 1, !Self.canComposeLayers(wireframeDicts) {
                    hedgeLog("[Session Replay] Skipping snapshot: a window layer could not be encoded")
                    return
                }

                var snapshotsData: [Any] = []
                let width = windowSize.width.toInt() ?? 0
                let height = windowSize.height.toInt() ?? 0
                // Re-send the meta event when the screen changes too, so its `href` follows navigation
                // on a window that keeps its size. A frame without a screen name (nil or empty) keeps the last one.
                let frameScreenName = screenName?.isEmpty == false ? screenName : nil
                let screenNameChanged = frameScreenName != nil && frameScreenName != snapshotStatus.metaEventScreenName
                if !snapshotStatus.sentMetaEvent || snapshotStatus.metaEventSize != CGSize(width: width, height: height) || screenNameChanged {
                    var data: [String: Any] = ["width": width, "height": height]
                    if let frameScreenName = frameScreenName {
                        data["href"] = frameScreenName
                        snapshotStatus.metaEventScreenName = frameScreenName
                    }
                    let snapshotData: [String: Any] = ["type": 4, "data": data, "timestamp": timestamp]
                    snapshotsData.append(snapshotData)
                    snapshotStatus.sentMetaEvent = true
                    snapshotStatus.metaEventSize = CGSize(width: width, height: height)
                }

                // Re-arm the hash on an episode's first frame so a recurring native screen always
                // re-sends its opening frame, and when another window sent the last frame, since
                // the replay is showing that window and not this one's stored hash.
                if episodeFirstFrame || self?.lastSentSnapshotStatus !== snapshotStatus {
                    snapshotStatus.lastImageHash = nil
                }
                let verdict = PostHogReplayIntegration.frameVerdict(
                    wireframeDicts: wireframeDicts,
                    lastImageHash: snapshotStatus.lastImageHash,
                    hasPendingSnapshotData: !snapshotsData.isEmpty
                )
                if verdict.unchanged {
                    self?.captureBackoff.noteFrame(unchanged: true)
                    return
                }
                snapshotStatus.lastImageHash = verdict.hash
                self?.lastSentSnapshotStatus = snapshotStatus
                self?.captureBackoff.noteFrame(unchanged: false)

                let initialOffset = ["top": 0, "left": 0]
                let data: [String: Any] = ["initialOffset": initialOffset, "wireframes": wireframeDicts as [Any]]
                let snapshotData: [String: Any] = ["type": 2, "data": data, "timestamp": timestamp]
                snapshotsData.append(snapshotData)

                // The render above takes a while, so check again right before queueing.
                if maskTurnedOnSinceCollection() {
                    hedgeLog("[Session Replay] Skipping snapshot: a mask flag turned on after it was collected")
                    return
                }

                // The capture reaches the replay queue on this thread, which reads the stamp there.
                Self.withCaptureMaskingGeneration(oldestGeneration) {
                    postHog.capture(
                        "$snapshot",
                        properties: [
                            "$snapshot_source": "mobile",
                            "$snapshot_data": snapshotsData,
                            "$session_id": sessionId,
                        ],
                        timestamp: timestampDate
                    )
                }
            }
        }

        static func shouldSkipUnchangedScreenshot(imageHash: Int?, lastImageHash: Int?, hasPendingSnapshotData: Bool) -> Bool {
            guard let imageHash, !hasPendingSnapshotData else { return false }
            return imageHash == lastImageHash
        }

        /// - Parameter maskingGeneration: read before the frame's mask flags, so a flag that turns on in between drops the frame.
        private func createBasicWireframe(_ view: UIView, maskingGeneration: Int) -> RRScreenshotFrame {
            let wireframe = RRScreenshotFrame()
            wireframe.maskingGeneration = maskingGeneration

            // since FE will render each node of the wireframe with position: fixed
            // we need to convert bounds to global screen coordinates
            // otherwise each view of depth > 1 will likely have an origin of 0,0 (which is the local origin)
            let frame = view.toAbsoluteRect(view.window)

            wireframe.id = view.hash
            wireframe.posX = frame.origin.x.toInt() ?? 0
            wireframe.posY = frame.origin.y.toInt() ?? 0
            wireframe.width = frame.size.width.toInt() ?? 0
            wireframe.height = frame.size.height.toInt() ?? 0

            return wireframe
        }

        private func reactNativeSvgContent(in view: UIView) -> (hasText: Bool, hasGraphic: Bool) {
            var hasText = false
            var hasGraphic = false

            for subview in view.subviews {
                if let reactNativeSvgTextView, subview.isKind(of: reactNativeSvgTextView) {
                    hasText = true
                    continue
                }

                if let reactNativeSvgRenderableView, subview.isKind(of: reactNativeSvgRenderableView) {
                    let isGroup = reactNativeSvgGroupView.map { subview.isKind(of: $0) } ?? false
                    if !isGroup {
                        hasGraphic = true
                    }
                }

                let nestedContent = reactNativeSvgContent(in: subview)
                hasText = hasText || nestedContent.hasText
                hasGraphic = hasGraphic || nestedContent.hasGraphic
            }

            return (hasText, hasGraphic)
        }

        /// `replay`: the view's record in a GPU capture's walk, to visit its children from; nil reads its subviews.
        private func findMaskableWidgets(_ view: UIView, _ window: UIWindow, _ maskableWidgets: inout [MaskedRegion], _ maskChildren: Bool, _ culled: Culled,
                                         _ candidates: LayerCandidates?, _ replay: ViewReplay? = nil)
        {
            // One read of the accessibility identifier and label answers both.
            let marks = view.noMaskAndNoCapture()
            // Checked first so an explicit unmask wins over the sensitive-type early-returns
            // below, matching the modifier's precedence.
            if marks.noMask {
                // Secure-entry fields stay masked even under an explicit unmask.
                findSecureTextEntries(view, window, &maskableWidgets)
                return
            }

            let kinds = maskWalkClassKindCache.kinds(of: view, compute: maskWalkClassKinds(computedFor:))

            if kinds.contains(.textView), let textView = view as? UITextView { // TextEditor, SwiftUI.TextEditorTextView, SwiftUI.UIKitTextView
                if isTextViewSensitive(textView, noCapture: marks.noCapture) {
                    maskableWidgets.append(.init(view, in: window))
                    // an unclipped subview can draw outside the text view's mask
                    findMaskableWidgets(inSubviewsOf: view, window, &maskableWidgets, maskChildren || marks.noCapture, culled, candidates, replay)
                    return
                }
            }

            /// SwiftUI: `TextField`, `SecureField` will land here
            if kinds.contains(.textField), let textField = view as? UITextField {
                if isTextFieldSensitive(textField, noCapture: marks.noCapture) {
                    maskableWidgets.append(.init(view, in: window))
                    // an unclipped subview can draw outside the text field's mask
                    findMaskableWidgets(inSubviewsOf: view, window, &maskableWidgets, maskChildren || marks.noCapture, culled, candidates, replay)
                    return
                }
            }

            if kinds.contains(.reactNativeText), maskAllTextInputs {
                maskableWidgets.append(.init(view, in: window))
                return
            }

            if kinds.contains(.reactNativeParagraph), maskAllTextInputs {
                maskableWidgets.append(.init(view, in: window))
                return
            }

            /// SwiftUI: Some control images like the ones in `Picker` view may land here
            if kinds.contains(.imageView), let image = view as? UIImageView {
                if isImageViewSensitive(image, noCapture: marks.noCapture) || showsReplacedImage(image, noCapture: marks.noCapture) {
                    maskableWidgets.append(.init(view, in: window))
                    // subviews can draw outside the image view's bounds, so its mask may not cover them
                    findMaskableWidgets(inSubviewsOf: view, window, &maskableWidgets, maskChildren || marks.noCapture, culled, candidates, replay)
                    return
                }
            }

            if kinds.contains(.reactNativeImage), maskAllImages {
                maskableWidgets.append(.init(view, in: window))
                return
            }

            if kinds.contains(.reactNativeImageComponent), maskAllImages {
                maskableWidgets.append(.init(view, in: window))
                return
            }

            if kinds.contains(.reactNativeSvg) {
                let content = reactNativeSvgContent(in: view)
                let shouldMaskText = content.hasText && maskAllTextInputs
                let shouldMaskGraphics = content.hasGraphic && maskAllImages
                if shouldMaskText || shouldMaskGraphics {
                    // SVG nodes share a drawing surface, so mask the root when enabled content is present.
                    maskableWidgets.append(.init(view, in: window))
                    return
                }
            }

            if kinds.contains(.label), let label = view as? UILabel { // Text, this code might never be reachable in SwiftUI, see swiftUIImageTypes instead
                if isLabelSensitive(label, noCapture: marks.noCapture) {
                    maskableWidgets.append(.init(view, in: window))
                    // an unclipped subview can draw outside the label's mask
                    findMaskableWidgets(inSubviewsOf: view, window, &maskableWidgets, maskChildren || marks.noCapture, culled, candidates, replay)
                    return
                }
            }

            if kinds.contains(.webView) { // Link, this code might never be reachable in SwiftUI, see swiftUIImageTypes instead
                // since we cannot mask the webview content, if masking texts or images are enabled
                // we mask the whole webview as well
                if isAnyInputSensitive(noCapture: marks.noCapture) {
                    maskableWidgets.append(.init(view, in: window))
                    return
                }
            }

            // Compose Multiplatform draws text fields, text and images into one surface with no UIKit
            // view per element, so like a web view, mask the whole of it
            if kinds.contains(.composeMultiplatform), isAnyInputSensitive(noCapture: marks.noCapture) {
                maskableWidgets.append(.init(view, in: window))
                // an unclipped subview, such as a UIKit interop view, can draw outside the view's mask
                findMaskableWidgets(inSubviewsOf: view, window, &maskableWidgets, maskChildren || marks.noCapture, culled, candidates, replay)
                return
            }

            /// SwiftUI: `SwiftUI.UIKitIconPreferringButton` and other subclasses will land here
            if kinds.contains(.button), let button = view as? UIButton {
                if isButtonSensitive(button, noCapture: marks.noCapture) {
                    maskableWidgets.append(.init(view, in: window))
                    // title and image insets can lay the button's subviews out past its bounds
                    findMaskableWidgets(inSubviewsOf: view, window, &maskableWidgets, maskChildren || marks.noCapture, culled, candidates, replay)
                    return
                }
            }

            /// SwiftUI: `Toggle` (no text, labels are just rendered to Text (swiftUIImageTypes))
            if kinds.contains(.uiSwitch), let theSwitch = view as? UISwitch {
                if isSwitchSensitive(theSwitch, noCapture: marks.noCapture) {
                    maskableWidgets.append(.init(view, in: window))
                    return
                }
            }

            // detect any views that don't belong to the current process (likely system views)
            if kinds.contains(.sandboxed), config?.sessionReplayConfig.maskAllSandboxedViews == true {
                maskableWidgets.append(.init(view, in: window))
                return
            }

            // if its a generic type and has subviews, subviews have to be checked first
            let hasSubViews = !kinds.isDisjoint(with: .readsSubviews) && !view.subviews.isEmpty

            /// SwiftUI: `Picker` with .pickerStyle(.wheel) will land here
            if kinds.contains(.picker), let picker = view as? UIPickerView {
                if isTextInputSensitive(noCapture: marks.noCapture), !hasSubViews {
                    maskableWidgets.append(.init(picker, in: window))
                    return
                }
            }

            /// SwiftUI: Text based views like `Text`, `Button`, `TextEditor`
            if kinds.contains(.swiftUITextBased) {
                if isTextInputSensitive(noCapture: marks.noCapture), !hasSubViews {
                    maskableWidgets.append(.init(view, in: window))
                    return
                }
            }

            /// SwiftUI: Image based views like `Image`, `AsyncImage`. (Note: We check the layer type here)
            if kinds.contains(.swiftUIImageLayer) {
                if isSwiftUIImageSensitive(noCapture: marks.noCapture), !hasSubViews {
                    maskableWidgets.append(.init(view, in: window))
                    return
                }
            }

            /// SwiftUI: `.drawingGroup()` and `Canvas` content (up to iOS 18)
            if kinds.contains(.swiftUIFlattened), maskFlattenedContent(view, noCapture: marks.noCapture, window, &maskableWidgets) { return }

            // SwiftUI iOS 26 (new SwiftUI rendering engine in Xcode 26)
            //
            // Note: prior to iOS 26, primitive views like Text, Image, Button were drawn
            // inside a host view (subclass of UIView), however starting iOS 26 this seems
            // to no longer be the case and all SwiftUI primitives seem to be somehow drawn
            // without an underlying UIView host view (but as sublayers of other parent views).
            //
            // I could not find a consistent pattern to limit this layer search approach,
            // so for iOS 26 we'll need to iterate over the view's sublayers as well to find maskable elements.
            if #available(iOS 26.0, *) {
                findMaskableLayers(view.layer, view, noCapture: marks.noCapture, window, &maskableWidgets, culled, candidates)
            }

            // this can be anything, so better to be conservative
            if kinds.contains(.swiftUIGenericUnsafeLayer) {
                if isTextInputSensitive(noCapture: marks.noCapture), !hasSubViews {
                    maskableWidgets.append(.init(view, in: window))
                    return
                }
            }

            // Masked whole, even when it fills the window, and so is every descendant: an
            // unclipped descendant can draw outside the view's rect.
            let maskDescendants = marks.noCapture || maskChildren
            if maskDescendants {
                maskableWidgets.append(.init(view, in: window))
            }

            findMaskableWidgets(inSubviewsOf: view, window, &maskableWidgets, maskDescendants, culled, candidates, replay)
        }

        private func findMaskableWidgets(inSubviewsOf view: UIView, _ window: UIWindow, _ maskableWidgets: inout [MaskedRegion],
                                         _ maskChildren: Bool, _ culled: Culled, _ candidates: LayerCandidates?, _ replay: ViewReplay?)
        {
            if let replay {
                if replay.childrenMatchSubviews() {
                    // Skipped records are checked again with the live loop's rule and walked live.
                    let records = replay.records
                    var next = records[replay.index].firstChild
                    while next >= 0 {
                        let index = Int(next)
                        next = records[index].nextSibling
                        let child = records[index].view
                        switch records[index].walk {
                        case .replayed:
                            findMaskableWidgets(child, window, &maskableWidgets, maskChildren, culled, candidates, ViewReplay(records: records, index: index))
                        case .skipped, .live:
                            if !child.isVisibleForMasking() || isCulled(child.layer, culled) { continue }
                            findMaskableWidgets(child, window, &maskableWidgets, maskChildren, culled, candidates)
                        }
                    }
                    return
                }
                #if TESTING
                    ViewReplay.guardFallbacksForTesting += 1
                #endif
            }
            for child in view.subviews {
                if !child.isVisibleForMasking() || isCulled(child.layer, culled) {
                    continue
                }

                findMaskableWidgets(child, window, &maskableWidgets, maskChildren, culled, candidates)
            }
        }

        private func findSecureTextEntries(_ view: UIView, _ window: UIWindow, _ maskableWidgets: inout [MaskedRegion]) {
            if (view as? UITextInputTraits)?.isSecureTextEntry == true {
                maskableWidgets.append(.init(view, in: window))
                return
            }

            for child in view.subviews where child.isVisibleForMasking() {
                findSecureTextEntries(child, window, &maskableWidgets)
            }
        }

        /// Recursively iterate through layer hierarchy to find maskable layers (iOS 26+)
        ///
        /// On iOS 26, SwiftUI primitives (Text, Image, Button) are rendered as CALayer sublayers
        /// of parent views rather than having their own backing UIView, so the text/image
        /// heuristics below inspect layers as well. (`.postHogMask()` regions are collected
        /// separately via the mask-reporter registry.)
        @available(iOS 26.0, *)
        private func findMaskableLayers(_ layer: CALayer, _ view: UIView, noCapture: Bool, _ window: UIWindow, _ maskableWidgets: inout [MaskedRegion],
                                        _ culled: Culled)
        {
            layer.forEachSublayer { sublayer in
                // Skip layers tagged with .postHogNoMask(), and layers the GPU capture left out of the frame
                if sublayer.postHogNoMask || isCulled(sublayer, culled) {
                    return
                }

                // Skip backing layers for child UIViews. Those are visited when
                // findMaskableWidgets recurses into the child view, so traversing
                // them here would duplicate large layer subtrees on iOS 26.
                if let sublayerView = sublayer.delegate as? UIView, sublayerView !== view {
                    return
                }

                findMaskableLayers(at: sublayer, view, noCapture: noCapture, window, &maskableWidgets, culled)
            }
        }

        /// One layer `findMaskableLayers` visits, and its sublayers.
        @available(iOS 26.0, *)
        private func findMaskableLayers(at sublayer: CALayer, _ view: UIView, noCapture: Bool, _ window: UIWindow,
                                        _ maskableWidgets: inout [MaskedRegion], _ culled: Culled)
        {
            maskLayerIfSensitive(sublayer, noCapture: noCapture, window, &maskableWidgets)
            findMaskableLayers(sublayer, view, noCapture: noCapture, window, &maskableWidgets, culled)
        }

        @available(iOS 26.0, *)
        private func maskLayerIfSensitive(_ sublayer: CALayer, noCapture: Bool, _ window: UIWindow, _ maskableWidgets: inout [MaskedRegion]) {
            // Text-based layers
            if Self.swiftUITextBasedViewTypes.contains(where: sublayer.isKind(of:)) {
                if isTextInputSensitive(noCapture: noCapture) {
                    maskableWidgets.append(.init(sublayer, in: window))
                }
            }

            // Image layers
            if Self.swiftUIImageLayerTypes.contains(where: sublayer.isKind(of:)) {
                if isSwiftUIImageSensitive(noCapture: noCapture) {
                    maskableWidgets.append(.init(sublayer, in: window))
                }
            }

            // `.drawingGroup()` and `Canvas` layers
            maskFlattenedContent(sublayer, noCapture: noCapture, window, &maskableWidgets)
        }

        /// `findMaskableLayers` over what the GPU mirror's walk recorded under `layer`, a view's layer, or live when it
        /// recorded nothing there.
        @available(iOS 26.0, *)
        private func findMaskableLayers(_ layer: CALayer, _ view: UIView, noCapture: Bool, _ window: UIWindow, _ maskableWidgets: inout [MaskedRegion],
                                        _ culled: Culled, _ candidates: LayerCandidates?)
        {
            guard let recorded = candidates?[ObjectIdentifier(layer)] else {
                findMaskableLayers(layer, view, noCapture: noCapture, window, &maskableWidgets, culled)
                return
            }
            #if TESTING
                let first = maskableWidgets.count
                Self.recordedLayerWalksForTesting.insert(ObjectIdentifier(layer))
            #endif
            for candidate in recorded {
                switch candidate {
                case let .layer(sublayer):
                    if !isUnderNoMask(sublayer, below: layer) { maskLayerIfSensitive(sublayer, noCapture: noCapture, window, &maskableWidgets) }
                case let .subtree(sublayer):
                    if !isUnderNoMask(sublayer, below: layer) { findMaskableLayers(at: sublayer, view, noCapture: noCapture, window, &maskableWidgets, culled) }
                }
            }
            #if TESTING
                var live: [MaskedRegion] = []
                findMaskableLayers(layer, view, noCapture: noCapture, window, &live, culled)
                if !maskableWidgets[first...].map(\.owner).elementsEqual(live.map(\.owner)) {
                    assertionFailure("The layers the mirror walk recorded under \(layer) mask differently from findMaskableLayers")
                }
            #endif
        }

        /// Whether `layer`, or a layer between it and `owner`, is tagged `.postHogNoMask()`: `findMaskableLayers` skips it
        /// with its subtree.
        private func isUnderNoMask(_ layer: CALayer, below owner: CALayer) -> Bool {
            var current: CALayer? = layer
            while let candidate = current, candidate !== owner {
                if candidate.postHogNoMask { return true }
                current = candidate.superlayer
            }
            return false
        }

        func prepareScreenshotWireframe(_ window: UIWindow, overrideMaskRects: [CGRect]? = nil) -> RRScreenshotFrame? {
            // this will bail on view controller animations (interactive or not)
            if !window.isVisible() || isAnimatingTransition(window) || window.hasCameraForReplay() {
                return nil
            }
            // The mask walk checks the presentation tree can be read; rects passed in skip it, and the render still reads it.
            if overrideMaskRects != nil, window.hasUnreadablePresentationForReplay() {
                return nil
            }

            // nil = a mask reporter has no geometry yet; capturing now could show that
            // content unmasked. Skip the tick (fail closed), like the transition bail.
            // overrideMaskRects: the settle check's drift band passes swept-region rects
            // measured moments ago, so masks cover the travel path instead of one instant; its
            // still band can pass rects cut where an opaque view in front hides a masked one.
            let maskingGeneration = currentMaskingGeneration
            guard let maskableWidgets = overrideMaskRects ?? collectMaskableRects(in: window) else {
                hedgeLog("[Session Replay] Skipping snapshot: a masked view hasn't been laid out yet")
                return nil
            }

            let wireframe = createBasicWireframe(window, maskingGeneration: maskingGeneration)
            wireframe.maskableWidgets = maskableWidgets
            wireframe.screenshotPixelScale = config?.sessionReplayConfig.screenshotPixelScale(nativeScale: window.screen.scale) ?? 1
            wireframe.type = "screenshot"
            return wireframe
        }

        /// All regions to redact in `window`: heuristic widgets from the hierarchy walk plus the
        /// live regions of `postHogMask()` reporters. Returns nil when a reporter hasn't laid out
        /// yet — the caller must skip the frame rather than capture it under-masked.
        /// `portalSources` are views a GPU capture also draws through a portal: they're masked wherever they sit,
        /// culled or not, outside a cover too, and the whole portal is masked where it shows them unless the source is clean.
        /// `containsAppDefinedLayer` is the window layer's, when a GPU capture's walk already found it,
        /// `layerCandidates` what that walk found for `findMaskableLayers`, and `viewRecords` the views it met.
        func collectMaskedRegions(in window: UIWindow, culledLayers: Culled = [], portalSources: [PostHogPortalSource] = [],
                                  containsAppDefinedLayer: Bool? = nil, layerCandidates: LayerCandidates? = nil,
                                  viewRecords: [ViewRecord]? = nil) -> [MaskedRegion]?
        {
            CALayer.memoizingChains {
                walkMaskedRegions(in: window, culledLayers: culledLayers, portalSources: portalSources,
                                  containsAppDefinedLayer: containsAppDefinedLayer, layerCandidates: layerCandidates, viewRecords: viewRecords)
            }
        }

        private func walkMaskedRegions(in window: UIWindow, culledLayers: Culled, portalSources: [PostHogPortalSource],
                                       containsAppDefinedLayer: Bool?, layerCandidates: LayerCandidates?,
                                       viewRecords: [ViewRecord]?) -> [MaskedRegion]?
        {
            guard !window.hasCameraForReplay() else {
                return nil
            }

            #if TESTING
                if let containsAppDefinedLayer, containsAppDefinedLayer != window.layer.containsAppDefinedLayer {
                    assertionFailure("The mirror walk's app-defined layer flag differs from the window's containsAppDefinedLayer")
                }
            #endif
            // Under an app-defined layer, masks come from the model, which runs ahead of what's drawn until Core
            // Animation commits. A capture outside the run-loop opportunity (the bridge)
            // can land mid-turn, so commit first; at the opportunity there's nothing left to commit.
            let hasAppDefinedLayer = containsAppDefinedLayer ?? window.layer.containsAppDefinedLayer
            if hasAppDefinedLayer {
                CATransaction.flush()
            }
            guard !window.hasUnreadablePresentationForReplay() else {
                return nil
            }
            // App code that can change the tree after the mirror walked it, in `build`'s commit, runs only through an
            // app-defined layer class.
            let candidates = hasAppDefinedLayer ? nil : layerCandidates

            // A cover such as a SwiftUI `fullScreenCover` leaves the screen it hides attached to
            // the window, and rects from that screen would be redacted over the cover's own
            // pixels. Everything still on screen sits inside the cover, so both rect sources
            // read from it rather than from the window.
            let cover = PostHogPresentationCover.frontmostFullWindowCover(in: window)

            // The cheap registry read can veto the frame; keep it before the walk.
            let reporterCover = cover.flatMap { cover in portalSources.allSatisfy { $0.view.isDescendant(of: cover) } ? cover : nil }
            let masked = PostHogSessionReplayMaskRegistry.shared.maskedRects(in: window, insideCover: reporterCover)
            guard !masked.hasUnsettledReporters else {
                return nil
            }

            // A portal draws its source even where the source's own ancestors hide it, so the reporters under each
            // source are collected again, past those ancestors.
            var reporters = masked.regions
            let drawn = portalSources.map { PostHogSessionReplayMaskRegistry.shared.maskedRects(drawnWith: $0.view, in: window) }
            for region in drawn.flatMap(\.regions) where !reporters.contains(where: { $0.owner == region.owner }) {
                reporters.append(region)
            }

            var maskableWidgets: [MaskedRegion] = []
            // The records describe the tree as the walk met it, which only app code run through an app-defined layer can
            // have changed since.
            if cover == nil, !hasAppDefinedLayer, let viewRecords, viewRecords.first?.view === window, viewRecords.first?.walk == .replayed {
                findMaskableWidgets(window, window, &maskableWidgets, false, culledLayers, candidates, ViewReplay(records: viewRecords, index: 0))
                #if TESTING
                    ViewReplay.replaysForTesting += 1
                    var live: [MaskedRegion] = []
                    findMaskableWidgets(under: nil, in: window, &live, culledLayers, candidates)
                    if !maskableWidgets.map(\.owner).elementsEqual(live.map(\.owner)) {
                        assertionFailure("The mask walk's replay of the GPU mirror's views differs from the live walk")
                    }
                #endif
            } else {
                findMaskableWidgets(under: cover, in: window, &maskableWidgets, culledLayers, candidates)
            }
            if !portalSources.isEmpty {
                let mainWalk = maskableWidgets + reporters
                for (source, drawn) in zip(portalSources, drawn) {
                    maskableWidgets += maskedRegions(shownThrough: source, drawing: drawn, in: window, mainWalk: mainWalk)
                }
            }
            // A reporter inside a `ph-no-capture` view is also reached by the walk. Keep one
            // entry per reporter: a repeated owner reads as motion to the settle check.
            let reporterOwners = Set(reporters.map(\.owner))
            maskableWidgets.removeAll { reporterOwners.contains($0.owner) }
            maskableWidgets.append(contentsOf: reporters)
            return maskableWidgets
        }

        func collectMaskableRects(in window: UIWindow, culledLayers: Culled = [], portalSources: [PostHogPortalSource] = []) -> [CGRect]? {
            collectMaskedRegions(in: window, culledLayers: culledLayers, portalSources: portalSources)?.map(\.rect)
        }

        private struct ScreenshotCapture {
            let wireframe: RRScreenshotFrame
            let windowSize: CGSize
            let timestampDate: Date
            let image: UIImage?
        }

        // To be called from main thread
        private func collectScreenshotMetadata(
            _ window: UIWindow,
            renderer: PostHogScreenshotRenderer = .fidelity,
            overrideMaskRects: [CGRect]? = nil,
            renderImage: Bool = true
        ) -> ScreenshotCapture? {
            guard let wireframe = autoreleasepool(invoking: { prepareScreenshotWireframe(window, overrideMaskRects: overrideMaskRects) }) else {
                return nil
            }

            // The settled path renders here so the pixels come from the same main-thread tick that
            // measured the mask rects — any later and the presentation tree has moved on. Callers
            // that render themselves (the bridge's first frame) pass false.
            let image = renderImage ? renderScreenshot(window, renderer: renderer, uploadScale: wireframe.screenshotPixelScale) : nil
            // A render that was attempted and failed skips the tick; only a deferred render falls
            // through to renderAndEnqueueScreenshot's own draw.
            if renderImage, image == nil {
                return nil
            }

            return ScreenshotCapture(wireframe: wireframe, windowSize: window.bounds.size, timestampDate: Date(), image: image)
        }

        /// Main thread. The presentation-tree renderer draws at upload scale, since nothing finer is uploaded, and
        /// its duration sets how long motion frames skip it after this one.
        private func renderScreenshot(_ window: UIWindow, renderer: PostHogScreenshotRenderer, uploadScale: CGFloat) -> UIImage? {
            guard renderer == .presentationTree else {
                return window.toImage(renderer: Self.screenshotRenderer(renderer))
            }
            let start = CACurrentMediaTime()
            let image = window.toImage(renderer: Self.screenshotRenderer(renderer), presentationScale: uploadScale)
            let end = CACurrentMediaTime()
            presentationTreeResumeTime = end + (end - start) * Self.presentationTreePauseFactor
            return image
        }

        @discardableResult
        private func renderAndEnqueueScreenshot(
            _ wireframe: RRScreenshotFrame,
            window: UIWindow,
            windowSize: CGSize,
            screenName: String?,
            postHog: PostHogSDK,
            timestampDate: Date,
            image collectedImage: UIImage?,
            sessionId: String? = nil,
            episodeFirstFrame: Bool = false
        ) -> Bool {
            autoreleasepool {
                // Only the settle-checked path picks a renderer by band; every other path keeps
                // drawHierarchy. The bridge's first frame needs afterScreenUpdates: true on top —
                // a freshly-presented native VC renders black otherwise.
                let image = collectedImage ?? window.toImage(afterScreenUpdates: episodeFirstFrame)
                guard let image, image.size.hasSize() else {
                    return false
                }
                wireframe.image = image
                captureSnapshot(
                    wireframe,
                    window: window,
                    windowSize: windowSize,
                    screenName: screenName,
                    postHog: postHog,
                    timestampDate: timestampDate,
                    sessionId: sessionId,
                    episodeFirstFrame: episodeFirstFrame
                )
                return true
            }
        }

        @discardableResult
        private func performScreenshotCapture(
            window: UIWindow,
            screenName: String?,
            postHog: PostHogSDK,
            episodeFirstFrame: Bool = false,
            renderer: PostHogScreenshotRenderer = .fidelity,
            overrideMaskRects: [CGRect]? = nil
        ) -> Bool {
            defer { finishScreenshotRender() }

            // Ahead of the render, not just after it: collect() now renders the image, so a session
            // that stopped between the snapshot trigger and here would otherwise pay for a
            // full-window render and throw it away.
            guard postHog.isSessionReplayActive() else {
                return false
            }

            // The bridge's first frame needs its own `afterScreenUpdates: true` pass, so it renders
            // later in renderAndEnqueueScreenshot rather than in this tick. Both callers arrive on
            // main already; the sync below is defensive.
            let rendersInMeasuringTick = Thread.isMainThread && !episodeFirstFrame
            func collect() -> ScreenshotCapture? {
                collectScreenshotMetadata(
                    window,
                    renderer: renderer,
                    overrideMaskRects: overrideMaskRects,
                    renderImage: rendersInMeasuringTick
                )
            }
            let screenshotCapture = Thread.isMainThread ? collect() : DispatchQueue.main.sync(execute: collect)

            guard let screenshotCapture, postHog.isSessionReplayActive() else {
                return false
            }

            return renderAndEnqueueScreenshot(
                screenshotCapture.wireframe,
                window: window,
                windowSize: screenshotCapture.windowSize,
                screenName: screenName,
                postHog: postHog,
                timestampDate: screenshotCapture.timestampDate,
                image: screenshotCapture.image,
                episodeFirstFrame: episodeFirstFrame
            )
        }

        /// Check if any view controller in the hierarchy is animating a transition
        private func isAnimatingTransition(_ window: UIWindow) -> Bool {
            guard let rootViewController = window.rootViewController else { return false }
            return isAnimatingTransition(rootViewController)
        }

        private func isAnimatingTransition(_ viewController: UIViewController) -> Bool {
            // Check if this view controller is animating
            if viewController.transitionCoordinator?.isAnimated ?? false {
                return true
            }

            // Check if presented view controller is animating
            if let presented = viewController.presentedViewController, isAnimatingTransition(presented) {
                return true
            }

            // Check if any of the child view controllers is animating
            if viewController.children.first(where: isAnimatingTransition) != nil {
                return true
            }

            return false
        }

        private func isAssetsImage(_ image: UIImage) -> Bool {
            // https://github.com/daydreamboy/lldb_scripts#9-pimage
            // do not mask if its an asset image, likely not PII anyway
            image.imageAsset?.value(forKey: "_containingBundle") != nil
        }

        private func isAnyInputSensitive(noCapture: Bool) -> Bool {
            isTextInputSensitive(noCapture: noCapture) || maskAllImages
        }

        private func isTextInputSensitive(noCapture: Bool) -> Bool {
            maskAllTextInputs || noCapture
        }

        private func isLabelSensitive(_ view: UILabel, noCapture: Bool) -> Bool {
            // Cleared text stays on screen until the label redraws, and a content transition keeps drawing it after.
            (isTextInputSensitive(noCapture: noCapture) && (hasText(view.text) || view.layer.needsDisplay() || view.layer.animatesContents(outside: [])))
                || hasSensitiveImageAttachment(view.attributedText)
        }

        private func isButtonSensitive(_ view: UIButton, noCapture: Bool) -> Bool {
            isTextInputSensitive(noCapture: noCapture) && hasText(view.titleLabel?.text)
        }

        private func isTextViewSensitive(_ view: UITextView, noCapture: Bool) -> Bool {
            // textStorage rather than attributedText, which copies the whole text.
            // A content transition keeps drawing cleared text, as for labels.
            // Sensitive types are masked even when empty: autofill can fill them before the frame renders.
            view.isSensitiveText()
                || (isTextInputSensitive(noCapture: noCapture) && (hasText(view.text) || view.layer.animatesContents(outside: [])))
                || hasSensitiveImageAttachment(view.textStorage)
        }

        private func isSwitchSensitive(_ view: UISwitch, noCapture: Bool) -> Bool {
            isTextInputSensitive(noCapture: noCapture) && hasText(view.title)
        }

        private func isTextFieldSensitive(_ view: UITextField, noCapture: Bool) -> Bool {
            // Masked even when empty: autofill can fill the field after the mask rects are measured but before the frame renders.
            isTextInputSensitive(noCapture: noCapture) || view.isSensitiveText()
        }

        /// Image attachments in text are drawn by the label or text view itself, with no image view to
        /// mask, so masking images masks text that holds one. Like image views, symbols and
        /// asset-catalog images stay visible; an attachment whose image can't be read is masked.
        private func hasSensitiveImageAttachment(_ text: NSAttributedString?) -> Bool {
            guard maskAllImages, let text, text.length > 0 else {
                return false
            }
            var found = false
            text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, stop in
                guard let attachment = value as? NSTextAttachment else {
                    return
                }
                if let image = attachment.image, image.isSymbolImage || isAssetsImage(image) {
                    return
                }
                found = true
                stop.pointee = true
            }
            return found
        }

        private func isSwiftUILayerSafe(_ layer: CALayer) -> Bool {
            swiftUISafeLayerTypes.contains(where: { layer.isKind(of: $0) })
        }

        /// The class checks `findMaskableWidgets` makes of `view`, uncached.
        private func maskWalkClassKinds(computedFor view: UIView) -> PostHogMaskWalkClassKinds {
            func isKind(of cls: AnyClass?) -> Bool {
                cls.map { view.isKind(of: $0) } ?? false
            }
            var kinds: PostHogMaskWalkClassKinds = []
            if view is UITextView { kinds.insert(.textView) }
            if view is UITextField { kinds.insert(.textField) }
            if isKind(of: reactNativeTextView) { kinds.insert(.reactNativeText) }
            if isKind(of: reactNativeParagraphView) { kinds.insert(.reactNativeParagraph) }
            if view is UIImageView { kinds.insert(.imageView) }
            if isKind(of: reactNativeImageView) { kinds.insert(.reactNativeImage) }
            if isKind(of: reactNativeImageComponentView) { kinds.insert(.reactNativeImageComponent) }
            if isKind(of: reactNativeSvgView) { kinds.insert(.reactNativeSvg) }
            if view is UILabel { kinds.insert(.label) }
            if view is WKWebView { kinds.insert(.webView) }
            if Self.isComposeMultiplatformView(type(of: view)) { kinds.insert(.composeMultiplatform) }
            if view is UIButton { kinds.insert(.button) }
            if view is UISwitch { kinds.insert(.uiSwitch) }
            if isKind(of: systemSandboxedView) { kinds.insert(.sandboxed) }
            if view is UIPickerView { kinds.insert(.picker) }
            if Self.swiftUITextBasedViewTypes.contains(where: view.isKind(of:)) { kinds.insert(.swiftUITextBased) }
            if Self.swiftUIImageLayerTypes.contains(where: view.layer.isKind(of:)) { kinds.insert(.swiftUIImageLayer) }
            if Self.swiftUIFlattenedContentTypes.contains(where: view.isKind(of:)) { kinds.insert(.swiftUIFlattened) }
            if swiftUIGenericTypes.contains(where: { view.isKind(of: $0) }), !isSwiftUILayerSafe(view.layer) {
                kinds.insert(.swiftUIGenericUnsafeLayer)
            }
            return kinds
        }

        #if TESTING
            /// `view`'s kinds from the walk's cache, and computed afresh.
            func maskWalkClassKindsForTesting(_ view: UIView) -> (cached: PostHogMaskWalkClassKinds, uncached: PostHogMaskWalkClassKinds) {
                (maskWalkClassKindCache.kinds(of: view, compute: maskWalkClassKinds(computedFor:)), maskWalkClassKinds(computedFor: view))
            }
        #endif

        private func hasText(_ text: String?) -> Bool {
            if let text = text, !text.isEmpty {
                return true
            } else {
                // if there's no text, there's nothing to mask
                return false
            }
        }

        private func isSwiftUIImageSensitive(noCapture: Bool) -> Bool {
            // No way of checking if this is an asset image or not
            // No way of checking if there's actual content in the image or not
            maskAllImages || noCapture
        }

        private func isImageViewSensitive(_ view: UIImageView, noCapture: Bool) -> Bool {
            // UIKit can draw any of these depending on highlight and animation state, and an
            // animating view may have no `image`. Masking fails closed if any of them is private.
            let sources = [view.image, view.highlightedImage].compactMap { $0 }
                + (view.animationImages ?? []) + (view.highlightedAnimationImages ?? [])

            if sources.isEmpty {
                return false
            }

            // sensitive, regardless
            if noCapture {
                return true
            }

            // asset images and symbols are probably not sensitive
            return maskAllImages
                && sources.contains { !$0.isSymbolImage && !isAssetsImage($0) }
        }

        /// Captures the current native window for the native-screen bridge.
        /// [episodeFirstFrame] renders with `afterScreenUpdates` so a
        /// freshly-presented screen isn't captured black, and re-arms the
        /// meta/hash so a retried opening frame keeps its reset — pass it
        /// until the episode's first frame has been captured, and drop it
        /// afterwards (it flickers secure fields). The Boolean reports enqueueing,
        /// not the outcome of asynchronous masking; see captureSessionReplaySnapshot.
        @discardableResult
        func captureBridgeSnapshot(episodeFirstFrame: Bool, window: UIWindow? = nil) -> Bool {
            guard Thread.isMainThread else {
                return DispatchQueue.main.sync {
                    captureBridgeSnapshot(episodeFirstFrame: episodeFirstFrame, window: window)
                }
            }
            guard let postHog, postHog.isSessionReplayActive() else {
                return false
            }
            guard let window = window ?? UIApplication.getCurrentWindow() else {
                return false
            }
            // A mid-transition capture renders black; the next tick gets it.
            if isAnimatingTransition(window) {
                return false
            }
            guard tryStartScreenshotRender() else {
                return false
            }
            // Name the visible covering screen, not the window's root:
            // bridged frames show the presented native screen, and the replay
            // meta should say so. ph_topViewController also descends nav/tab
            // containers to their visible child. Type names only, as in snapshot():
            // a controller's title is display text and isn't masked.
            let screenName = UIViewController.ph_topViewController(base: window.rootViewController)
                .flatMap(UIViewController.getViewControllerTypeName)
                .flatMap { PostHogScreenNameSanitizer.sanitize(rawScreenName: $0) }
            return performScreenshotCapture(
                window: window,
                screenName: screenName,
                postHog: postHog,
                episodeFirstFrame: episodeFirstFrame
            )
        }

        /// After a presentation-tree render, motion frames skip for this many times its duration, so the CPU renderer
        /// holds at most 1/20 of the main thread. A 10ms render pauses it for less than the default throttle; a 2s
        /// render on a heavy screen pauses it for about 40s. Settled frames still capture with drawHierarchy meanwhile.
        static let presentationTreePauseFactor: CFTimeInterval = 19

        /// Settle-then-shoot: after one display-pipeline depth, unchanged mask geometry proves the
        /// displayed frame identical to the current tree, so full-fidelity drawHierarchy is safe
        /// (blur/video/Metal intact); drift within budget keeps drawHierarchy with masks swept to
        /// cover it, only motion or an unpairable sample drops to render(in:) for alignment, and
        /// skips instead until `presentationTreeResumeTime`. When still, and every window renders with
        /// drawHierarchy, masks are cut where an opaque view in front hides the masked view (see
        /// `maskOcclusion(of:in:)`).
        /// `layers` are the screen's windows, bottom first (see `screenshotLayers(for:)`); each is settle-checked on its
        /// own, and motion in any of them renders them all with the presentation tree.
        private func scheduleSettledCapture(layers: [UIWindow], screenName: String?, postHog: PostHogSDK) {
            // Same bails prepareScreenshotWireframe applies, hoisted ahead of the two sampling
            // walks: without this a view controller transition pays for both traversals and then
            // discards them, where before it walked the hierarchy zero times.
            guard layers.allSatisfy({ $0.isVisible() && !isAnimatingTransition($0) }) else {
                finishScreenshotRender()
                return
            }

            let sentinels = settleSamples(of: layers)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleWindowSeconds) { [weak self] in
                guard let self else { return }
                // Banded on mask geometry alone, not on layout-event counts: layout events arrive in
                // bursts, so a count false-positives on the very burst that triggered the capture.
                let (bands, maskRects, uncutMaskRects) = self.settledMasks(since: sentinels, in: layers)
                let renderer: PostHogScreenshotRenderer = bands.allSatisfy(\.usesFidelity) ? .fidelity : .presentationTree
                if renderer == .presentationTree, CACurrentMediaTime() < self.presentationTreeResumeTime {
                    hedgeLog("[Session Replay] Skipping snapshot: the motion renderer is paused after a slow render")
                    self.finishScreenshotRender()
                    return
                }
                guard layers.count > 1 else {
                    self.performScreenshotCapture(
                        window: layers[0],
                        screenName: screenName,
                        postHog: postHog,
                        renderer: renderer,
                        overrideMaskRects: maskRects[0]
                    )
                    return
                }
                self.performLayeredScreenshotCapture(layers: layers, screenName: screenName, postHog: postHog,
                                                     renderer: renderer, overrideMaskRects: maskRects,
                                                     upperMaskRects: uncutMaskRects)
            }
        }

        @objc private func snapshot() {
            guard let postHog, postHog.isSessionReplayActive() else {
                return
            }

            guard let window = UIApplication.getCurrentWindow() else {
                return
            }

            // The replay meta `href`: the visible screen, with SwiftUI hosting generics unwrapped.
            // Type names only: a controller's title is display text and isn't masked.
            let screenName = UIViewController.ph_topViewController(base: window.rootViewController)
                .flatMap(UIViewController.getViewControllerTypeName)
                .flatMap { PostHogScreenNameSanitizer.sanitize(rawScreenName: $0) }

            startScreenshotCapture(window: window, screenName: screenName, postHog: postHog)
        }
    }

    // MARK: - Event triggers

    extension PostHogReplayIntegration {
        /// With `respectExplicitStop`, a recorder the app stopped stays stopped until the app starts it again.
        private func reevaluateTriggerGroups(respectExplicitStop: Bool = false) {
            guard let postHog else { return }
            guard postHog.remoteConfig?.hasSessionRecordingTriggerGroups() == true else { return }

            updateCachedMinimumDuration()

            if shouldWaitForEventTriggers() {
                if isEnabled {
                    hedgeLog("[Session Replay] Trigger groups pending. Stopping until one activates.")
                    stopRecording()
                }
                return
            }

            if respectExplicitStop, isExplicitlyStopped {
                return
            }

            reevaluateSampling(respectExplicitStop: respectExplicitStop)
        }

        /// After `stopSessionRecording()` trigger group events neither activate a group nor restart
        /// recording until `startSessionRecording()`.
        private var isExplicitlyStopped: Bool {
            bufferingLock.withLock { explicitlyStopped }
        }

        private func handleEventCaptured(event: String) {
            guard let postHog else { return }

            guard let currentSessionId = postHog.sessionManager.getSessionId(readOnly: true) else {
                return
            }

            let (triggers, activatedSession) = eventTriggersLock.withLock {
                (eventTriggers, triggerActivatedSessionId)
            }

            guard let triggers = triggers, !triggers.isEmpty else {
                return
            }

            // Check if this session has already been activated
            guard activatedSession != currentSessionId else {
                return
            }

            if triggers.contains(event) {
                eventTriggersLock.withLock {
                    triggerActivatedSessionId = currentSessionId
                }
                hedgeLog("[Session Replay] Event trigger matched: \(event). Starting replay for session \(currentSessionId).")
                // Start the integration now that a trigger has matched. startRecording() re-snapshots the crash
                // context itself when it succeeds; when it bails (e.g. sampled out) the trigger status
                // still changed, so re-snapshot here.
                startRecording()
                if !isActive() {
                    notifyRecordingStatusChanged()
                }
            }
        }

        private func checkTriggerGroupsForNewSession(postHog: PostHogSDK, sessionId: String) {
            if postHog.remoteConfig?.hasSessionRecordingTriggerGroups() == true {
                _ = postHog.remoteConfig?.onSessionRecordingSessionChanged(sessionId: sessionId)
            }
        }

        /// Checks the screen the app is on again when a config loads groups or `reset()` drops their activation.
        /// While stopped, the next explicit start checks it instead.
        func recheckTriggerGroupsScreen() {
            guard let postHog, let remoteConfig = postHog.remoteConfig, remoteConfig.hasSessionRecordingTriggerGroups() else { return }
            if isExplicitlyStopped {
                remoteConfig.markSessionRecordingScreenUnchecked()
            } else if let sessionId = postHog.sessionManager.getSessionId(readOnly: true) {
                _ = remoteConfig.recheckSessionRecordingScreen(sessionId: sessionId)
            }
        }

        private func handleTriggerGroupsEventCaptured(event: PostHogEvent) {
            guard event.event != PostHogKnownUnsafeEditableEvent.snapshot.rawValue,
                  let postHog, !isExplicitlyStopped,
                  postHog.remoteConfig?.hasSessionRecordingTriggerGroups() == true,
                  let sessionId = postHog.sessionManager.getSessionId(readOnly: true)
            else { return }

            let newlyActivated = postHog.remoteConfig?.onSessionRecordingTriggerEvent(
                sessionId: sessionId,
                eventName: event.event,
                properties: event.properties
            ) ?? false

            guard newlyActivated else { return }

            if shouldRecordSession(postHog: postHog, sessionId: sessionId) {
                hedgeLog("[Session Replay] Trigger group activated by event \(event.event) for session \(sessionId). Starting replay.")
            } else {
                hedgeLog("[Session Replay] Trigger group activated by event \(event.event) for session \(sessionId). Recording is not permitted for it.")
            }
            updateCachedMinimumDuration()
            startRecording(respectExplicitStop: true)
            // After the start: this event may be what resumes the recorder, and the release only
            // migrates for an active one.
            releaseHeldWindowIfDue()
            // An active recorder can still change status here, e.g. a lower group minimum ends the hold.
            notifyRecordingStatusChanged()
        }

        /// Resolves event triggers from remote config payload.
        private func updateEventTriggers(from remoteConfig: [String: Any]?) {
            // Parse event triggers from remote config
            // Path: sessionRecording.eventTriggers ([String])
            let remoteEventTriggers: [String]? = {
                // React Native evaluates event triggers in its JS layer; RN-captured events never reach
                // the native capture() pipeline, so the native gate can't be satisfied. Don't store
                // triggers for RN — the JS layer owns them (linkedFlag and sampling gates still apply).
                guard isNotReactNative() else { return nil }
                guard postHog?.remoteConfig?.hasSessionRecordingTriggerGroups() != true else { return nil }
                guard let sessionRecording = remoteConfig?["sessionRecording"] as? [String: Any],
                      let triggers = sessionRecording["eventTriggers"] as? [String]
                else {
                    return nil
                }
                return triggers
            }()

            // Activation is per session and survives config updates (as in posthog-js and posthog-android),
            // so a session a trigger already activated keeps recording whatever the new trigger list is.
            let previousTriggers = eventTriggersLock.withLock {
                let prev = eventTriggers
                eventTriggers = remoteEventTriggers
                return prev
            }

            if shouldWaitForEventTriggers() {
                if isEnabled {
                    hedgeLog("[Session Replay] Event triggers updated. Stopping until trigger is matched.")
                    stopRecording()
                }
            } else if previousTriggers?.isEmpty == false, remoteEventTriggers?.isEmpty != false, !isEnabled {
                hedgeLog("[Session Replay] Event triggers removed. Starting replay.")
                startRecording(respectExplicitStop: true)
            }
        }
    }

    extension PostHogReplayIntegration {
        /// The mask flags capture applies now, resolved from the local config and the project's mobile masking setting.
        func resolvedMasking() -> (maskAllTextInputs: Bool, maskAllImages: Bool) {
            (maskAllTextInputs, maskAllImages)
        }

        /// Moves each time a mask flag turns on. Frames stamped with an older value are dropped.
        var currentMaskingGeneration: Int {
            maskingLock.withLock { maskingGeneration }
        }

        private var localMasking: (text: Bool, images: Bool) {
            (config?.sessionReplayConfig.maskAllTextInputs == true, config?.sessionReplayConfig.maskAllImages == true)
        }

        private var maskAllTextInputs: Bool {
            config?.sessionReplayConfig.maskAllTextInputs == true || maskingLock.withLock { remoteMasking.maskAllTextInputs }
        }

        private var maskAllImages: Bool {
            config?.sessionReplayConfig.maskAllImages == true || maskingLock.withLock { remoteMasking.maskAllImages }
        }

        private static let captureMaskingGenerationKey = "com.posthog.replay.captureMaskingGeneration"

        /// Runs `body` with `generation` as the current thread's capture stamp, which the replay queue reads when it adds the frame.
        static func withCaptureMaskingGeneration<T>(_ generation: Int, _ body: () -> T) -> T {
            let threadDictionary = Thread.current.threadDictionary
            threadDictionary[captureMaskingGenerationKey] = generation
            defer { threadDictionary.removeObject(forKey: captureMaskingGenerationKey) }
            return body()
        }

        var currentCaptureMaskingGeneration: Int? {
            Thread.current.threadDictionary[Self.captureMaskingGenerationKey] as? Int
        }

        private static let captureNetworkPayloadStampKey = "com.posthog.replay.captureNetworkPayloadStamp"

        /// Runs `body` with `stamp` as the current thread's network payload stamp, which the replay queue reads when it adds the event.
        static func withCaptureNetworkPayloadStamp<T>(_ stamp: PostHogCapturedNetworkPayloadStamp, _ body: () -> T) -> T {
            let threadDictionary = Thread.current.threadDictionary
            threadDictionary[captureNetworkPayloadStampKey] = stamp
            defer { threadDictionary.removeObject(forKey: captureNetworkPayloadStampKey) }
            return body()
        }

        var currentCaptureNetworkPayloadStamp: PostHogCapturedNetworkPayloadStamp? {
            Thread.current.threadDictionary[Self.captureNetworkPayloadStampKey] as? PostHogCapturedNetworkPayloadStamp
        }

        var currentNetworkPayloadDisableGenerations: PostHogNetworkPayloadDisableGenerations {
            networkPayloadLock.withLock { networkPayloadDisableGenerations }
        }

        #if TESTING
            /// Flags already logged as turned on by the project's setting, for tests.
            var loggedMaskFlagsForTesting: Set<String> {
                maskingLock.withLock { loggedMaskFlags }
            }

            /// Bumps the generation without clearing the buffer, for tests.
            func bumpMaskingGenerationForTesting() {
                maskingLock.withLock { maskingGeneration += 1 }
            }
        #endif

        /// Seeds the mask from the stored config after subscribing, so a `/config` that lands during
        /// install reaches either the listener or the seed.
        private func subscribeToRemoteConfig(_ postHog: PostHogSDK) {
            #if TESTING
                Self.beforeRemoteConfigSubscribeForTesting?()
            #endif
            remoteConfigLoadedToken = postHog.remoteConfig?.onRemoteConfigLoaded.subscribe { [weak self] config in
                self?.applyRemoteConfig(remoteConfig: config)
            }
            updateMasking(from: postHog.remoteConfig?.getRemoteConfig(), isInitial: true)
            updateRemoteNetworkPayloadCapture(from: postHog.remoteConfig?.getRemoteConfig(), isInitial: true)
        }

        /// - Parameter isInitial: seeds the stored value from the cached config, which is not a turn-off.
        /// - Returns: whether a payload capture flag turned off and the opening buffer was dropped.
        @discardableResult
        private func updateRemoteNetworkPayloadCapture(from remoteConfig: [String: Any]?, isInitial: Bool = false) -> Bool {
            let parsed = PostHogRemoteNetworkPayloadCapture.parse(from: remoteConfig)
            let remoteTimingEnabled = PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: remoteConfig)
            let remote = PostHogRemoteNetworkPayloadCapture(
                recordHeaders: remoteTimingEnabled && parsed.recordHeaders,
                recordBody: remoteTimingEnabled && parsed.recordBody
            )
            let localConfig = config?.sessionReplayConfig
            let local = (
                headers: (localConfig?.captureNetworkTelemetry ?? false) && (localConfig?.captureNetworkHeaders ?? false),
                bodies: (localConfig?.captureNetworkTelemetry ?? false) && (localConfig?.captureNetworkBodies ?? false)
            )
            let next = PostHogRemoteNetworkPayloadCapture.resolve(local: local, remote: remote)

            let currentEpoch = replayQueue?.bufferEpoch
            let turnedOff = networkPayloadLock.withLock { () -> Bool in
                // The seed's cached config is older than any live config already applied.
                if isInitial, hasAppliedLiveNetworkPayloadCapture { return false }
                if !isInitial { hasAppliedLiveNetworkPayloadCapture = true }
                let previousRemote = remoteNetworkPayloadCapture
                let previous = PostHogRemoteNetworkPayloadCapture.resolve(local: local, remote: previousRemote)
                let hadBufferedHeaders = currentEpoch != nil && bufferedNetworkHeadersEpoch == currentEpoch
                let hadBufferedBodies = currentEpoch != nil && bufferedNetworkBodiesEpoch == currentEpoch
                remoteNetworkPayloadCapture = remote
                if !isInitial {
                    if previousRemote.recordHeaders, !remote.recordHeaders {
                        networkPayloadDisableGenerations.headers += 1
                    }
                    if previousRemote.recordBody, !remote.recordBody {
                        networkPayloadDisableGenerations.bodies += 1
                    }
                }
                let headersTurnedOff = (previous.recordHeaders && !next.recordHeaders)
                    || (previousRemote.recordHeaders && !remote.recordHeaders && hadBufferedHeaders)
                let bodiesTurnedOff = (previous.recordBody && !next.recordBody)
                    || (previousRemote.recordBody && !remote.recordBody && hadBufferedBodies)
                return headersTurnedOff || bodiesTurnedOff
            }

            guard turnedOff, !isInitial else { return false }
            let hasOpeningBuffer = isBuffering || (replayQueue?.bufferDepth ?? 0) > 0
            guard hasOpeningBuffer else { return false }
            discardReplayBuffer()
            // The dropped frames carried the meta event and the last frame hash.
            resetViews()
            // An idle backoff must not delay the replacement opening frame.
            captureBackoff.wake()
            return true
        }

        /// - Parameter isInitial: seeds the stored value from the cached config, which is not a turn-on.
        /// - Returns: whether a mask flag turned on and the buffer was dropped.
        @discardableResult
        private func updateMasking(from remoteConfig: [String: Any]?, isInitial: Bool = false) -> Bool {
            let remote = PostHogRemoteMasking.parse(from: remoteConfig)
            let local = localMasking
            let next = PostHogRemoteMasking.resolve(local: local, remote: remote)
            #if TESTING
                if isInitial { Self.afterInitialMaskingParseForTesting?(self) }
            #endif

            let (turnedOn, flagsToLog) = maskingLock.withLock { () -> (Bool, [String]) in
                // The seed's cached config is older than any live config already applied.
                if isInitial, hasAppliedLiveMasking { return (false, []) }
                if !isInitial { hasAppliedLiveMasking = true }
                let previous = PostHogRemoteMasking.resolve(local: local, remote: remoteMasking)
                remoteMasking = remote
                let turnedOn = (next.maskAllTextInputs && !previous.maskAllTextInputs)
                    || (next.maskAllImages && !previous.maskAllImages)
                if turnedOn, !isInitial {
                    maskingGeneration += 1
                }

                var flags: [String] = []
                if remote.maskAllTextInputs, !local.text { flags.append("maskAllTextInputs") }
                if remote.maskAllImages, !local.images { flags.append("maskAllImages") }
                flags = flags.filter { loggedMaskFlags.insert($0).inserted }
                return (turnedOn, flags)
            }

            for flag in flagsToLog {
                hedgeLog("[Session Replay] The project's mobile masking setting turned on \(flag), which is off in the local config.")
            }

            guard turnedOn, !isInitial else { return false }
            discardReplayBuffer()
            // The dropped frames carried the meta event and the last frame hash.
            resetViews()
            // An idle backoff must not delay the replacement opening frame.
            captureBackoff.wake()
            return true
        }
    }

    // MARK: - Portals

    extension PostHogReplayIntegration {
        /// The masks under a portal's source where it sits and, for a portal that shows it elsewhere, the whole portal
        /// unless the source is clean (`portalDependencies`). A reporter under the source that hasn't been laid out
        /// masks all of it instead of skipping the frame: under an ancestor that hides it, it may never be laid out.
        private func maskedRegions(shownThrough source: PostHogPortalSource, drawing drawn: PostHogSessionReplayMaskRegistry.MaskedRects,
                                   in window: UIWindow, mainWalk: [MaskedRegion]) -> [MaskedRegion]
        {
            var regions: [MaskedRegion] = []
            // Live: the mirror recorded its candidates where the source sits, culled.
            findMaskableWidgets(under: source.view, in: window, &regions, [])
            // Rect pass only: the whole source, and the whole portal, are left to the black rects.
            if drawn.hasUnsettledReporters {
                regions.append(MaskedRegion(source.view, rect: source.view.toPresentationRect(window, outsets: source.view.drawnOutsets), inline: .rectOnly))
            }
            guard let portalRect = source.portalRect,
                  let coveredBy = portalDependencies(of: source, drawing: drawn, under: regions, in: window, mainWalk: mainWalk)
            else { return regions }
            regions.append(MaskedRegion(source.portal, rect: portalRect, inline: .portal(coveredBy: coveredBy)))
            return regions
        }

        /// The regions whose inline masking also masks the portal's copy of the source: those under the source and
        /// those in `mainWalk` over it, all of them when the source has no measurable rect. nil for a clean source,
        /// which needs no portal mask; empty when only the rect pass can mask it: a reporter under it unsettled or at no
        /// size, or an overlay over it while part of what the portal draws has no in-place copy to reach.
        private func portalDependencies(of source: PostHogPortalSource, drawing drawn: PostHogSessionReplayMaskRegistry.MaskedRects,
                                        under regions: [MaskedRegion], in window: UIWindow, mainWalk: [MaskedRegion]) -> Set<ObjectIdentifier>?
        {
            if drawn.hasUnsettledReporters || drawn.hasEmptyReporters { return [] }
            var owners = Set((regions + drawn.regions).map(\.owner))
            let sourceRect = source.view.toPresentationRect(window)
            let isMeasurable = [sourceRect.minX, sourceRect.minY, sourceRect.width, sourceRect.height].allSatisfy(\.isFinite) && !sourceRect.isEmpty
            let over = isMeasurable ? mainWalk.filter { $0.rect.intersects(sourceRect) } : mainWalk
            // An overlay's extent reaches the portal's copy only through the source's in-place copies.
            if !source.hasInPlaceCopies, over.contains(where: { $0.inline == .extent && !owners.contains($0.owner) }) { return [] }
            owners.formUnion(over.map(\.owner))
            return owners.isEmpty ? nil : owners
        }
    }

    private extension PostHogSDK {
        /// Whether replay is still recording `sessionId`. Never creates or rotates a session.
        func isRecordingReplay(in sessionId: String) -> Bool {
            isSessionReplayActive() && sessionManager.getSessionId(readOnly: true) == sessionId
        }
    }

    private extension PostHogReplayIntegration {
        /// An image replaced since the last commit stays on screen until then: the presentation layer still holds it.
        /// An animating view presents its current frames, which aren't replaced images.
        /// Once replaced, the old contents can't be classified, so even a symbol swapped for another symbol is masked
        /// until the commit. An animation drawing an image the view no longer holds, such as a transition from it,
        /// counts too.
        func showsReplacedImage(_ view: UIImageView, noCapture: Bool) -> Bool {
            guard noCapture || maskAllImages else { return false }
            if view.animatesReplacedImage {
                return true
            }
            // presentation() copies the layer through init(layer:), which an app-defined layer class may not support
            guard type(of: view.layer) == CALayer.self else { return false }
            guard let presented = view.layer.presentation()?.contents else { return false }
            let shown = presented as AnyObject
            if view.layer.contents as AnyObject? === shown {
                return false
            }
            return !view.imageSources.contains { $0.cgImage === shown }
        }
    }

    // MARK: - Plugins

    extension PostHogReplayIntegration {
        private func pauseAllPlugins() {
            updateAllPlugins { $0.pause() }
        }

        private func resumeAllPlugins() {
            updateAllPlugins { $0.resume() }
        }

        private func didBecomeActive() {
            resumeAllPlugins()
            if let postHog { prewarmGPUCapture(postHog) }
        }

        private func updateAllPlugins(_ update: (PostHogSessionReplayPlugin) -> Void) {
            let plugins = installedPluginsLock.withLock { installedPlugins }
            for plugin in plugins {
                update(plugin)
            }
        }

        func networkPlugin() -> PostHogSessionReplayNetworkPlugin? {
            installedPluginsLock.withLock {
                installedPlugins.first { $0 is PostHogSessionReplayNetworkPlugin } as? PostHogSessionReplayNetworkPlugin
            }
        }

        /// Updates plugin enablement based on remote config.
        private func updatePlugins(from remoteConfig: [String: Any]?) {
            guard let postHog else { return }

            let allPluginTypes = postHog.config.sessionReplayConfig.getPluginTypes()
            // While the recorder is off, `startRecording()` installs the enabled plugins when it claims.
            let isRecording = isActive()

            var pluginsToStop: [PostHogSessionReplayPlugin] = []
            var pluginsToStart: [PostHogSessionReplayPlugin] = []

            installedPluginsLock.withLock {
                for pluginType in allPluginTypes {
                    let isEnabled = pluginType.isEnabledRemotely(remoteConfig: remoteConfig)
                    let installedIndex = installedPlugins.firstIndex { type(of: $0) == pluginType }

                    if let index = installedIndex, !isEnabled {
                        // Installed, but disabled in remote
                        pluginsToStop.append(installedPlugins[index])
                        installedPlugins.remove(at: index)
                    } else if installedIndex == nil, isEnabled, isRecording {
                        // Not installed, but enabled in remote
                        let plugin = pluginType.init()
                        installedPlugins.append(plugin)
                        pluginsToStart.append(plugin)
                    }
                }
            }

            for plugin in pluginsToStop {
                plugin.stop()
                hedgeLog("[Session Replay] Plugin \(type(of: plugin)) uninstalled - disabled by remote config")
            }
            for plugin in pluginsToStart {
                plugin.start(postHog: postHog)
                hedgeLog("[Session Replay] Plugin \(type(of: plugin)) installed - enabled by remote config")
            }
        }

        private func stopInstalledPlugins() {
            let pluginsToStop = installedPluginsLock.withLock {
                defer { installedPlugins = [] }
                return installedPlugins
            }

            for plugin in pluginsToStop {
                plugin.stop()
            }
        }

        #if TESTING
            var installedPluginsForTesting: [PostHogSessionReplayPlugin] {
                installedPluginsLock.withLock { installedPlugins }
            }

            func installPluginForTesting(_ plugin: PostHogSessionReplayPlugin) {
                installedPluginsLock.withLock { installedPlugins.append(plugin) }
            }
        #endif
    }

    // MARK: - Debug properties

    extension PostHogReplayIntegration {
        /// `$sdk_debug_replay_capture_mode`, shared by `debugProperties()` and the no-integration
        /// fallback in `PostHogSDK.buildProperties`, so both stay in sync.
        static let captureMode = "screenshot"

        /// Clamps the host-set `throttleDelay`. A non-positive interval makes the trailing throttle re-dispatch
        /// to main on every opportunity, so an idle app never sleeps. Non-finite values fall back to 1.
        static func captureInterval(throttleDelay: TimeInterval) -> TimeInterval {
            guard throttleDelay.isFinite else { return 1 }
            return max(throttleDelay, PostHogReplayCaptureBackoff.minimumBaseInterval)
        }

        /// Shared by `$sdk_debug_replay_linked_flag_trigger_status` and `$sdk_debug_replay_event_trigger_status`.
        static func triggerStatus(isConfigured: Bool, isActivated: Bool) -> String {
            !isConfigured ? "trigger_disabled" : (isActivated ? "trigger_activated" : "trigger_pending")
        }

        /// Only the values the crash snapshot keeps: the point-in-time counters are stripped from it,
        /// so they must not force a rebuild on every flags reload.
        static func statusKey(_ props: [String: Any]) -> String {
            var parts = [
                "$recording_status",
                "$sdk_debug_replay_flush_hold_reason",
                "$sdk_debug_replay_linked_flag_trigger_status",
                "$sdk_debug_replay_event_trigger_status",
                "$sdk_debug_replay_capture_mode",
            ].map { props[$0] as? String ?? "" }
            parts.append((props["$sdk_debug_replay_pending_trigger_conditions"] as? [String] ?? []).joined(separator: ","))
            let matchedGroups = props["$sdk_debug_replay_matched_recording_trigger_groups"] as? [[String: Any]] ?? []
            parts.append(matchedGroups.map { "\($0["id"] ?? ""):\(($0["sampled"] as? Bool) == true)" }.joined(separator: ","))
            return parts.joined(separator: "|")
        }

        /// `$recording_status` / `$sdk_debug_*` replay properties for the event being captured. The
        /// buffering fields are read in one `bufferingLock` acquisition so a concurrent startRecording()/stopRecording()
        /// can't tear them across keys on the same event.
        func debugProperties() -> [String: Any] {
            debugSnapshot().properties
        }

        /// The off decision and the properties from one `isReplayOff` read, so a concurrent stop can't
        /// pair a full bundle with "off" or an off-shape map with "on".
        func debugSnapshot() -> (isReplayOff: Bool, properties: [String: Any]) {
            guard !isReplayOff else { return (true, ["$recording_status": "disabled"]) }

            let (enabled, awaitingConfig, passedMinimumDuration, minimumDuration) = bufferingLock.withLock {
                (isEnabled, awaitingFirstRemoteConfig, hasPassedMinimumDuration, cachedMinimumDuration)
            }

            // Read once under one lock acquisition so a /config or /flags reload landing mid-call can't
            // pair `flagActive` from one config generation with the linked-flag trigger status from another.
            let linkedFlagSnapshot = postHog?.remoteConfig?.sessionReplayLinkedFlagSnapshot()

            // Mirrors isSessionReplayActive(): a first `/config` with the flag off leaves `isEnabled`
            // true (the capturer self-gates on the flag), so gate on the flag too once the config has
            // resolved. js reports DISABLED whenever recording isn't enabled.
            let flagActive = linkedFlagSnapshot?.activated ?? false
            // Also mirrors the getter's session check: a backgrounded session timeout clears the id
            // without stopping the integration (handleSessionChanged ignores a nil id).
            let hasSession = !(postHog?.sessionManager.getSessionId(readOnly: true)).isNilOrEmpty
            let recording = enabled && hasSession && (awaitingConfig || flagActive)

            // Mirrors isBuffering's minimum-duration branch: only counts when a duration is configured,
            // since hasPassedMinimumDuration never flips otherwise and this would report "buffering"
            // forever. Also gates on `recording` so a not-yet-started integration reports "disabled".
            let buffering = recording && (awaitingConfig || ((minimumDuration ?? 0) > 0 && !passedMinimumDuration))
            var props: [String: Any] = [
                "$recording_status": !recording ? "disabled" : (buffering ? "buffering" : "active"),
            ]
            if buffering {
                props["$sdk_debug_replay_flush_hold_reason"] = awaitingConfig ? "awaiting_remote_config" : "below_minimum_duration"
            }

            // Config-derived and freshly-computed keys stay present regardless of `enabled` — they
            // never go stale, unlike a cached hold reason would.
            props["$sdk_debug_replay_capture_mode"] = Self.captureMode
            // The unsent snapshot count: the held buffer while buffering, else the persisted queue.
            props["$sdk_debug_replay_internal_buffer_length"] = (buffering ? replayQueue?.bufferDepth : replayQueue?.depth) ?? 0

            let linkedFlagTriggerStatus = Self.triggerStatus(
                isConfigured: linkedFlagSnapshot?.configured == true,
                isActivated: linkedFlagSnapshot?.activated == true
            )

            let triggers = eventTriggersLock.withLock { eventTriggers }
            let eventTriggerStatus = Self.triggerStatus(
                isConfigured: triggers?.isEmpty == false,
                // Reuses shouldWaitForEventTriggers()'s own semantics (a nil session id is "not
                // waiting"), so this can't disagree with the gate that actually decides startRecording().
                isActivated: !shouldWaitForEventTriggers()
            )

            props["$sdk_debug_replay_linked_flag_trigger_status"] = linkedFlagTriggerStatus
            props["$sdk_debug_replay_event_trigger_status"] = eventTriggerStatus

            var pendingConditions: [String] = []
            if eventTriggerStatus == "trigger_pending" { pendingConditions.append("event_trigger") }
            if linkedFlagTriggerStatus == "trigger_pending" { pendingConditions.append("linked_flag") }

            if let postHog,
               let sessionId = postHog.sessionManager.getSessionId(readOnly: true),
               let remoteConfig = postHog.remoteConfig,
               remoteConfig.hasSessionRecordingTriggerGroups()
            {
                let debug = remoteConfig.sessionRecordingTriggerGroupsDebug(sessionId: sessionId)
                for (key, value) in debug.properties {
                    props[key] = value
                }
                pendingConditions += debug.pendingConditions
            }

            if !pendingConditions.isEmpty {
                props["$sdk_debug_replay_pending_trigger_conditions"] = pendingConditions
            }

            return (false, props)
        }
    }

    // MARK: - PostHogReplayBufferDelegate

    extension PostHogReplayIntegration: PostHogReplayBufferDelegate {
        var isBuffering: Bool {
            bufferingLock.withLock { isBufferingLocked() }
        }

        /// A snapshot routed unheld means the session already went out, so a minimum raised later must not
        /// hold the rest of it. Marked with the route in one hold, so a snapshot added while another is still
        /// being written can't be buffered behind it and never migrate.
        func shouldBufferSnapshot() -> Bool {
            bufferingLock.withLock {
                let buffering = isBufferingLocked()
                if !buffering, isEnabled {
                    hasPassedMinimumDuration = true
                }
                return buffering
            }
        }

        private func isBufferingLocked() -> Bool {
            if awaitingFirstRemoteConfig {
                return true
            }
            guard let minimumDuration = cachedMinimumDuration, minimumDuration > 0 else {
                return false
            }
            return !hasPassedMinimumDuration
        }

        func replayQueueDidBufferSnapshot(_ replayQueue: PostHogReplayQueue) {
            guard let postHog else { return }

            let awaiting = bufferingLock.withLock { awaitingFirstRemoteConfig }

            // Never drain the buffer to the persisted queue while the first remote config is pending.
            // This callback fires on every buffered add; its migrate decision is duration-gated and
            // independent of the add-routing gate, so without this a cached minimumDuration could
            // migrate stale-cache snapshots before the flag decision and leak them to the network.
            guard !awaiting else { return }

            // Only persist the buffered window while replay is actually active. On a flag-off resolve
            // the buffer is cleared asynchronously; this stops an in-flight add() that began buffering
            // before the flag flipped from migrating the stale window into the persisted queue.
            guard postHog.isSessionReplayActive() else { return }

            if migrateBufferIfMinimumDurationMet(replayQueue) {
                notifyRecordingStatusChanged()
            }
        }
    }

    // MARK: - Structure fingerprint

    extension PostHogReplayIntegration {
        /// Bounds the walk, shared by views and viewless layers, so a huge tree cannot stall main on every
        /// backed-off opportunity. Changes past the limit go unseen until the next idle render.
        static let structureFingerprintNodeLimit = 1000
        /// Stops a pathologically nested branch early, leaving node budget for its siblings.
        static let structureFingerprintDepthLimit = 64

        /// Render-free summary of what the view and layer tree would draw. Compare only within one process (`Hasher` is seeded).
        static func structureFingerprint(
            of window: UIView,
            nodeLimit: Int = structureFingerprintNodeLimit,
            depthLimit: Int = structureFingerprintDepthLimit
        ) -> Int {
            var hasher = Hasher()
            hasher.combine(ObjectIdentifier(window))
            var budget = nodeLimit
            hashStructure(window, into: &hasher, budget: &budget, depthRemaining: depthLimit)
            return hasher.finalize()
        }

        static func currentStructureFingerprint() -> Int? {
            UIApplication.getCurrentWindow().map { structureFingerprint(ofLayers: screenshotLayers(for: $0)) }
        }

        /// A window under an alert changes without the alert changing, so a layered screen hashes every layer.
        static func structureFingerprint(ofLayers layers: [UIWindow]) -> Int {
            if layers.count == 1 {
                return structureFingerprint(of: layers[0])
            }
            var hasher = Hasher()
            for layer in layers {
                hasher.combine(structureFingerprint(of: layer))
            }
            return hasher.finalize()
        }

        private static func hashStructure(_ view: UIView, into hasher: inout Hasher, budget: inout Int, depthRemaining: Int) {
            guard budget > 0, depthRemaining > 0 else { return }
            budget -= 1

            hasher.combine(ObjectIdentifier(type(of: view)))
            // Model values only: this runs with no camera check, and copying a presentation layer can trap there.
            let invisible = view.isHidden || view.alpha == 0
            hasher.combine(invisible)
            // A hidden subtree draws nothing, so its churn must not count as a change.
            guard !invisible else { return }

            hasher.combine(view.alpha)
            hasher.combine(view.backgroundColor)
            let frame = view.frame
            hasher.combine(frame.origin.x)
            hasher.combine(frame.origin.y)
            hasher.combine(frame.size.width)
            hasher.combine(frame.size.height)
            // Scroll offset lives in bounds, not frame.
            hasher.combine(view.bounds.origin.x)
            hasher.combine(view.bounds.origin.y)
            if let label = view as? UILabel {
                hasher.combine(label.text)
                hasher.combine(label.textColor)
            } else if let imageView = view as? UIImageView {
                hasher.combine(imageView.image.map(ObjectIdentifier.init))
            }

            hashLayerContent(view.layer, into: &hasher, budget: &budget, depthRemaining: depthRemaining)

            let subviews = view.subviews
            hasher.combine(subviews.count)
            for subview in subviews {
                hashStructure(subview, into: &hasher, budget: &budget, depthRemaining: depthRemaining - 1)
            }
        }

        /// SwiftUI updates reach the screen through layers without touching any `UIView` property.
        /// Layers a view owns are left to `hashStructure`. `animationKeys()` is excluded because a
        /// running animation must not leave backoff.
        private static func hashLayerContent(_ layer: CALayer, into hasher: inout Hasher, budget: inout Int, depthRemaining: Int) {
            hasher.combine(layer.backgroundColor)
            hasher.combine((layer.contents as AnyObject?).map(ObjectIdentifier.init))

            for sublayer in layer.sublayers ?? [] where !(sublayer.delegate is UIView) {
                guard budget > 0, depthRemaining > 1 else { return }
                budget -= 1

                hasher.combine(sublayer.isHidden)
                guard !sublayer.isHidden else { continue }

                hasher.combine(sublayer.opacity)
                let bounds = sublayer.bounds
                hasher.combine(bounds.origin.x)
                hasher.combine(bounds.origin.y)
                hasher.combine(bounds.size.width)
                hasher.combine(bounds.size.height)
                hasher.combine(sublayer.position.x)
                hasher.combine(sublayer.position.y)
                hashLayerContent(sublayer, into: &hasher, budget: &budget, depthRemaining: depthRemaining - 1)
            }
        }
    }

    // MARK: - Frame change verdict

    extension PostHogReplayIntegration {
        /// One frame's change verdict, in the exact order the capture path applies it, so the backoff
        /// gets a real answer.
        static func frameVerdict(
            wireframeDict: [String: Any],
            lastImageHash: Int?,
            hasPendingSnapshotData: Bool
        ) -> (hash: Int?, unchanged: Bool) {
            frameVerdict(wireframeDicts: [wireframeDict], lastImageHash: lastImageHash, hasPendingSnapshotData: hasPendingSnapshotData)
        }

        static func frameVerdict(
            wireframeDicts: [[String: Any]],
            lastImageHash: Int?,
            hasPendingSnapshotData: Bool
        ) -> (hash: Int?, unchanged: Bool) {
            let hash = frameHash(for: wireframeDicts)
            let unchanged = shouldSkipUnchangedScreenshot(
                imageHash: hash,
                lastImageHash: lastImageHash,
                hasPendingSnapshotData: hasPendingSnapshotData
            )
            return (hash, unchanged)
        }

        /// Hashes the frame's encoded screenshot; `nil` when the frame carries no image.
        static func frameHash(for wireframeDict: [String: Any]) -> Int? {
            (wireframeDict["base64"] as? String)?.hashValue
        }

        /// Layers hash in order with where each sits, so a change in any of them, the base under an alert included, is a
        /// changed frame.
        static func frameHash(for wireframeDicts: [[String: Any]]) -> Int? {
            if wireframeDicts.count == 1 {
                return frameHash(for: wireframeDicts[0])
            }
            var hasher = Hasher()
            for dict in wireframeDicts {
                hasher.combine(frameHash(for: dict))
                for key in ["x", "y", "width", "height"] {
                    hasher.combine(dict[key] as? Int)
                }
            }
            return hasher.finalize()
        }

        /// Layers above the base must be WebP: the JPEG fallback has no alpha and would paint over the windows below.
        static func canComposeLayers(_ wireframeDicts: [[String: Any]]) -> Bool {
            wireframeDicts.enumerated().allSatisfy { index, dict in
                guard let base64 = dict["base64"] as? String else { return false }
                return index == 0 || base64.hasPrefix("data:image/webp")
            }
        }
    }

    // MARK: - Capture scheduling

    private extension PostHogReplayIntegration {
        var captureScheduler: RunLoopOpportunityPublishing {
            DI.main.runLoopPublisher
        }

        /// Replay owns its capture cadence: the shared run-loop publisher supplies the opportunities and
        /// the throttle stays on the multicast, so the interval stays replay's to change.
        func startCaptureScheduler(postHog: PostHogSDK) {
            let interval = PostHogReplayIntegration.captureInterval(throttleDelay: postHog.config.sessionReplayConfig.throttleDelay)
            captureBackoff.setBaseInterval(interval)
            // The token is the demand: holding it installs the shared observer, dropping it in
            // stop() removes it unless another product still subscribes.
            // `trailing: true` is load-bearing: its `main.asyncAfter` wake supplies the next opportunity, so an
            // idle screen keeps being offered frames.
            let starter = PostHogFrameAlignedStarter()
            frameAlignedStarter = starter
            captureOpportunityToken = captureScheduler.onOpportunity.subscribe(throttle: interval, trailing: true) { [weak self] in
                // called on main thread
                guard let self, captureBackoff.shouldCapture(structure: PostHogReplayIntegration.currentStructureFingerprint) else { return }
                // Turn 1 of a capture holds main for most of a 120 Hz frame: starting it just after a
                // commit gives it the whole interval.
                starter.schedule { [weak self] in self?.snapshot() }
            }
        }

        func stopCaptureScheduler() {
            captureOpportunityToken = nil
            frameAlignedStarter?.cancel()
            frameAlignedStarter = nil
        }
    }

    private extension PostHogReplayIntegration {
        /// Runs the heuristic walk over what the screen still draws: the whole window, or only
        /// `cover` when one holds it. The views between the window and the cover keep the masking
        /// rules for their subtree, and the cover sits inside that subtree, so the walk starting
        /// below them replays those rules first.
        /// `candidates`: what the GPU mirror's walk found under each view's layer, for `findMaskableLayers`.
        func findMaskableWidgets(under cover: UIView?, in window: UIWindow, _ maskableWidgets: inout [MaskedRegion], _ culled: Culled,
                                 _ candidates: LayerCandidates? = nil)
        {
            guard let cover else {
                findMaskableWidgets(window, window, &maskableWidgets, false, culled, candidates)
                return
            }

            // Top down, the order the walk would have met them in. Only the two rules that reach
            // a whole subtree are replayed: the sensitive-type checks describe an ancestor's own
            // pixels, and the cover hides those.
            var maskChildren = false
            for ancestor in ancestorsTopDown(of: cover, in: window) {
                // `ph-no-mask` drops every heuristic mask below it, the cover included,
                // except for secure-entry fields.
                if ancestor.isNoMask() {
                    findSecureTextEntries(cover, window, &maskableWidgets)
                    return
                }
                guard ancestor.isNoCapture() || maskChildren else {
                    continue
                }
                // Redacted as one rect, and the cover it holds is masked with its descendants.
                maskableWidgets.append(.init(ancestor, in: window))
                maskChildren = true
            }

            findMaskableWidgets(cover, window, &maskableWidgets, maskChildren, culled, candidates)
        }

        /// The views from the window down to `cover`'s superview.
        func ancestorsTopDown(of cover: UIView, in window: UIWindow) -> [UIView] {
            var ancestors: [UIView] = []
            var view = cover.superview
            while let current = view {
                ancestors.append(current)
                if current === window {
                    break
                }
                view = current.superview
            }
            return ancestors.reversed()
        }
    }

    /// Names of classes that only exist from iOS 26, or none below it. Looking up a mangled Swift name
    /// that isn't there makes the Swift runtime search every loaded image, and the miss isn't cached.
    private func iOS26OnlyClassNames(_ names: [String]) -> [String] {
        if #available(iOS 26.0, *) {
            return names
        }
        return []
    }

    // MARK: - Flattened SwiftUI content

    private extension PostHogReplayIntegration {
        /// `.drawingGroup()` and `Canvas` flatten their content (text, images, shapes) into one RenderBox surface
        static let swiftUIFlattenedContentTypes = (iOS26OnlyClassNames([
            "_TtC7SwiftUIP33_863CCF9D49B535DAEB1C7D61BEE53B5914RBDrawingLayer",
        ]) + [
            "SwiftUI.RBDrawingView", // up to iOS 18
        ]).compactMap(NSClassFromString)

        /// Whether `viewClass` is one of the views Compose Multiplatform draws its UI into: a container, a Metal
        /// surface and input views, all in the `androidx.compose.ui.window` Kotlin package. Kotlin/Native registers
        /// them under names such as `Sharedandroidx.compose.ui.window.ComposeContainerView3` (module name, Kotlin
        /// class name, counter), so they're matched by name.
        static func isComposeMultiplatformView(_ viewClass: AnyClass) -> Bool {
            let key = ObjectIdentifier(viewClass)
            if let cached = composeViewClasses[key] { return cached }
            let isCompose = NSStringFromClass(viewClass).contains("androidx.compose.ui.window.")
            // A class made at run time can be disposed and its address reused by another class.
            if class_getImageName(viewClass) != nil { composeViewClasses[key] = isCompose }
            return isCompose
        }

        /// Main thread only.
        private static var composeViewClasses: [ObjectIdentifier: Bool] = [:]

        /// Masks `content`, a view or a layer a view draws, when it is a `.drawingGroup()` or `Canvas` surface.
        /// `noCapture` is whether that view is marked `ph-no-capture`. Returns whether a mask was added.
        @discardableResult
        func maskFlattenedContent(_ content: NSObject, noCapture: Bool, _ window: UIWindow,
                                  _ maskableWidgets: inout [MaskedRegion]) -> Bool
        {
            guard Self.swiftUIFlattenedContentTypes.contains(where: content.isKind(of:)) else {
                return false
            }

            // The flattened surface can't be inspected and may hold text, images or both,
            // so like a web view, mask the whole of it when either category is masked
            guard isAnyInputSensitive(noCapture: noCapture) else {
                return false
            }

            if let layer = content as? CALayer {
                maskableWidgets.append(.init(layer, in: window))
            } else if let contentView = content as? UIView {
                maskableWidgets.append(.init(contentView, in: window))
            }
            return true
        }
    }

    #if canImport(Metal)
        extension PostHogReplayIntegration {
            /// How copies of a `viewClass` view (nil for a layer with no view of its own) whose layer is a `layerClass`
            /// are masked in the mirror, from the same view and layer types the mask walk matches.
            func inlineMaskTag(view viewClass: AnyClass?, layer layerClass: AnyClass) -> PostHogInlineMask.Tag {
                func isA(_ cls: AnyClass, _ types: [AnyClass?]) -> Bool {
                    types.contains { $0.map { (cls as? NSObject.Type)?.isSubclass(of: $0) == true } ?? false }
                }
                guard let viewClass else {
                    if isA(layerClass, Self.swiftUIFlattenedContentTypes) { return .opaque }
                    return isA(layerClass, Self.swiftUITextBasedViewTypes) ? .unreadableText : .container
                }
                if isA(viewClass, [UITextView.self]) { return .textView }
                if isA(viewClass, [UITextField.self]) { return .textField }
                if isA(viewClass, [reactNativeTextView, reactNativeParagraphView]) { return .unreadableText }
                if isA(viewClass, [UILabel.self]) { return .label }
                if isA(viewClass, [WKWebView.self, UISwitch.self, UIPickerView.self, reactNativeSvgView, systemSandboxedView] + swiftUIGenericTypes
                    + Self.swiftUIFlattenedContentTypes) || Self.isComposeMultiplatformView(viewClass)
                {
                    return .opaque
                }
                return isA(viewClass, Self.swiftUITextBasedViewTypes) ? .unreadableText : .container
            }
        }
    #endif

    extension PostHogReplayIntegration {
        /// Source layers whose whole subtree the GPU capture left out of the frame being captured.
        typealias Culled = Set<ObjectIdentifier>

        /// What `findMaskableLayers` visits under a view's layer, as the GPU mirror's walk found it, by that layer.
        typealias LayerCandidates = [ObjectIdentifier: [LayerCandidate]]

        enum LayerCandidate {
            /// A layer of a class `findMaskableLayers` can mask.
            case layer(CALayer)
            /// A layer the walk didn't descend into: `findMaskableLayers` visits it and its sublayers live.
            case subtree(CALayer)
        }

        /// A view whose layer the GPU mirror's walk met, linked to the views it met under it. Records are pre-order: a
        /// record's children are the views whose layers the walk met under its view's layer with no other view's between.
        struct ViewRecord {
            let view: UIView
            var firstChild: Int32 = -1
            var lastChild: Int32 = -1
            var nextSibling: Int32 = -1
            var walk = ViewRecordWalk.skipped
        }

        /// What the mask walk does with a recorded view.
        enum ViewRecordWalk {
            /// Visits it, then its children from the records.
            case replayed
            /// The mirror culled it or found it not visible for masking when it walked: the mask walk checks it again and
            /// visits it live if it's now visible and not culled in this capture.
            case skipped
            /// Visits it and its subtree live: the mirror didn't walk under its layer.
            case live
        }

        /// A view's record, for the mask walk to visit its children from the records rather than from its subviews.
        struct ViewReplay {
            let records: [ViewRecord]
            let index: Int

            private static let subviewsGetter = #selector(getter: UIView.subviews)

            #if TESTING
                static var replaysForTesting = 0
                static var guardFallbacksForTesting = 0
            #endif

            /// Whether the view's child records are its subviews, in order: only then does replaying them visit what
            /// reading the subviews would. Reads the array UIView returns, without bridging it to a Swift Array.
            func childrenMatchSubviews() -> Bool {
                let record = records[index]
                guard let object = record.view.perform(Self.subviewsGetter)?.takeUnretainedValue() else { return record.firstChild < 0 }
                let subviews = unsafeBitCast(object, to: CFArray.self)
                return withExtendedLifetime(subviews) {
                    let count = CFArrayGetCount(subviews)
                    var position = 0
                    var next = record.firstChild
                    while next >= 0 {
                        let child = Unmanaged.passUnretained(records[Int(next)].view).toOpaque()
                        guard position < count, CFArrayGetValueAtIndex(subviews, position) == UnsafeRawPointer(child) else { return false }
                        position += 1
                        next = records[Int(next)].nextSibling
                    }
                    return position == count
                }
            }
        }

        /// The classes `findMaskableLayers` can mask, as the GPU mirror's walk matches them; nil before iOS 26, where it
        /// doesn't run.
        static let maskableLayerClassFilter: ((AnyClass) -> Bool)? = {
            guard #available(iOS 26.0, *) else { return nil }
            let types = swiftUITextBasedViewTypes + swiftUIImageLayerTypes + swiftUIFlattenedContentTypes
            return { cls in (cls as? NSObject.Type).map { cls in types.contains { cls.isSubclass(of: $0) } } ?? false }
        }()

        /// Whether `layer`'s pixels can't appear in the GPU-captured frame, so neither it nor anything under it
        /// needs a mask. Always false outside a GPU capture.
        fileprivate func isCulled(_ layer: CALayer, _ culled: Culled) -> Bool {
            culled.contains(ObjectIdentifier(layer))
        }

        fileprivate func isCulledWithAncestors(_ layer: CALayer, _ culled: Culled) -> Bool {
            var current: CALayer? = layer
            while let layer = current {
                if isCulled(layer, culled) { return true }
                current = layer.superlayer
            }
            return false
        }
    }

    extension PostHogReplayIntegration {
        private func tryStartScreenshotRender() -> Bool {
            // Drop overlapping screenshot renders instead of queueing them up behind slow renders.
            screenshotRenderLock.withLock {
                if isScreenshotRenderInFlight {
                    return false
                }

                isScreenshotRenderInFlight = true
                return true
            }
        }

        private func finishScreenshotRender() {
            screenshotRenderLock.withLock {
                isScreenshotRenderInFlight = false
            }
        }
    }

    extension PostHogReplayIntegration {
        /// Main thread. Claims the render slot and starts a capture down the configured path;
        /// false when a capture is already in flight. The path owns the slot from here and gives it back when done.
        @discardableResult
        func startScreenshotCapture(window: UIWindow, screenName: String?, postHog: PostHogSDK) -> Bool {
            guard tryStartScreenshotRender() else {
                return false
            }

            let layers = Self.screenshotLayers(for: window)
            switch postHog.config.sessionReplayConfig.captureMethod {
            case .gpu where layers.count > 1:
                scheduleLayeredGPUCapture(layers: layers, screenName: screenName, postHog: postHog)
            case .gpu:
                scheduleGPUCapture(window: window, screenName: screenName, postHog: postHog)
            case .standard:
                scheduleSettledCapture(layers: layers, screenName: screenName, postHog: postHog)
            }
            return true
        }
    }

    #if canImport(Metal)
        extension PostHogReplayIntegration {
            /// Pixels per point of a GPU capture of `window`, masked or not (see `PostHogSessionReplayConfig.screenshotScale`).
            func gpuPixelScale(_ window: UIWindow) -> CGFloat {
                config?.sessionReplayConfig.screenshotPixelScale(nativeScale: window.screen.scale) ?? 1
            }

            /// Any thread. GPU capture's cached renderers are freed on memory warnings, not when recording stops: a new
            /// session would only build them again. Encodes are drained on every `didEnterBackground` while installed,
            /// whatever the capture method at install (it is read live per capture), since one queued before recording
            /// stopped can still run. Coming back to the foreground redraws the host layers whose backing stores a capture
            /// copied as a safety net, in case Core Animation discarded them while the app was suspended.
            func observeGPUCaptureLifecycle(_ postHog: PostHogSDK) {
                gpuEncodeDrainToken = DI.main.appLifecyclePublisher.onDidEnterBackground.subscribe {
                    Self.drainGPUEncodes()
                }
                guard postHog.config.sessionReplayConfig.captureMethod == .gpu else { return }
                memoryWarningObserver = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                                               object: nil, queue: .main)
                { [weak self] _ in
                    self?.gpuMirror?.purge()
                }
                willEnterForegroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification,
                                                                                     object: nil, queue: .main)
                { [weak self] _ in
                    self?.gpuMirror?.redrawSharedBackingStores()
                }
            }

            /// Any thread. Stops observing memory warnings, backgrounding and foregrounding, and frees GPU capture's cached renderers, on main.
            func releaseGPUCapture() {
                gpuEncodeDrainToken = nil
                if let observer = willEnterForegroundObserver {
                    NotificationCenter.default.removeObserver(observer)
                    willEnterForegroundObserver = nil
                }
                guard let observer = memoryWarningObserver else { return }
                NotificationCenter.default.removeObserver(observer)
                memoryWarningObserver = nil
                if Thread.isMainThread {
                    gpuMirror?.purge()
                } else {
                    DispatchQueue.main.async { self.gpuMirror?.purge() }
                }
            }

            /// Any thread. Gets the GPU capture's renderer ready before the first capture asks for it. Skipped in the
            /// background (no GPU work there); becoming active calls it again.
            func prewarmGPUCapture(_ postHog: PostHogSDK) {
                let replayConfig = postHog.config.sessionReplayConfig
                guard replayConfig.captureMethod == .gpu,
                      !DI.main.appLifecyclePublisher.isInBackground
                else { return }
                // Metal device creation stays off main.
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    _ = PostHogGPUMirrorCapture.shared
                    DispatchQueue.main.async {
                        // `isInBackground` reads false off main, so the check above can miss it.
                        guard let self, !DI.main.appLifecyclePublisher.isInBackground, let window = Self.prewarmWindow() else { return }
                        self.gpuMirror?.prewarm(size: window.bounds.size, scale: self.gpuPixelScale(window))
                    }
                }
            }

            #if TESTING
                /// Hostless tests have no scene for `getCurrentWindow()` to find a window in.
                static var prewarmWindowForTesting: UIWindow?
            #endif

            private static func prewarmWindow() -> UIWindow? {
                #if TESTING
                    prewarmWindowForTesting ?? UIApplication.getCurrentWindow()
                #else
                    UIApplication.getCurrentWindow()
                #endif
            }

            private struct SettledCaptureRequest {
                let layers: [UIWindow]
                let screenName: String?
                let postHog: PostHogSDK
            }

            /// Every GPU capture ends here, once: releases its frame and hands the render slot on, to the default
            /// capture path when `fallback` is set, otherwise back.
            private func endGPUCapture(_ frame: PostHogGPUMirrorCapture.Frame?, fallback: SettledCaptureRequest? = nil) {
                frame?.release()
                if let fallback {
                    scheduleSettledCapture(layers: fallback.layers, screenName: fallback.screenName, postHog: fallback.postHog)
                } else {
                    finishScreenshotRender()
                }
            }

            /// Main thread, with the render slot claimed.
            private func scheduleGPUCapture(window: UIWindow, screenName: String?, postHog: PostHogSDK) {
                guard let mirror = gpuMirror else {
                    endGPUCapture(nil, fallback: SettledCaptureRequest(layers: [window], screenName: screenName, postHog: postHog))
                    return
                }
                let scale = gpuPixelScale(window)
                guard mirror.needsPrewarm(for: window.bounds.size, scale: scale) else {
                    captureMirrored(window: window, screenName: screenName, postHog: postHog, mirror: mirror, scale: scale)
                    return
                }
                guard !DI.main.appLifecyclePublisher.isInBackground else {
                    endGPUCapture(nil)
                    return
                }
                // The renderer is built off-main (see `prewarm`); this capture keeps the slot and resumes once it's ready.
                let generation = mirror.purgeGeneration
                mirror.prewarm(size: window.bounds.size, scale: scale) { [weak self, weak window] in
                    guard let self else { return }
                    // A memory warning purged the warm-up: don't start another one under memory pressure.
                    guard let window, postHog.isSessionReplayActive(), mirror.purgeGeneration == generation else {
                        self.endGPUCapture(nil)
                        return
                    }
                    self.scheduleGPUCapture(window: window, screenName: screenName, postHog: postHog)
                }
            }

            /// Turn 1 of a GPU capture.
            enum MirroredFrame {
                /// The window can't be captured this tick.
                case skipped
                /// The mirror couldn't be built; the default path can still capture.
                case unbuilt
                /// A mask reporter hasn't laid out yet: the frame is dropped (fail closed).
                case unsettled(PostHogGPUMirrorCapture.Frame)
                /// The mirror left out the full-window cover, so the frame would show what it hides: the default capture path
                /// takes it instead.
                case fallback(PostHogGPUMirrorCapture.Frame)
                /// Frozen, with the regions the mirror couldn't mask itself left on the wireframe for the rect pass. `maskRects`
                /// are all the window's masked regions, inline ones included, when collected.
                case frozen(PostHogGPUMirrorCapture.Frame, RRScreenshotFrame, maskRects: [CGRect])
            }

            /// Main thread. Mirrors the window, walks it for masked regions, masks what it can in the mirror and freezes
            /// it, all in this turn: nothing may reach the mirror after `freeze`.
            /// `collectMaskRects` fills `.frozen`'s `maskRects`, which only a layer above the base needs: reading them measures
            /// every deferred region on main. Only the key layer notes the screen and spends the presented-text budget, so the
            /// layers under it can't reopen or close that window.
            func mirrorAndMask(_ window: UIWindow, mirror: PostHogGPUMirrorCapture, scale: CGFloat, collectMaskRects: Bool = false,
                               isKeyLayer: Bool = true) -> MirroredFrame
            {
                let signpost = Self.signposter.beginInterval("GPU capture turn 1")
                defer { Self.signposter.endInterval("GPU capture turn 1", signpost) }
                // Camera first: its layers can trap when presentation() copies them.
                guard window.isVisible(), !window.hasCameraForReplay(), !isAnimatingTransition(window) else { return .skipped }
                // `build` commits first. Committing here instead lets the check see the animations it would start.
                CATransaction.flush()
                guard !window.hasUnreadablePresentationForReplay() else { return .skipped }
                guard let frame = mirror.build(window: window, scale: scale) else { return .unbuilt }
                let maskingGeneration = currentMaskingGeneration
                let regions = MaskedRegion.deferringRects {
                    collectMaskedRegions(in: window, culledLayers: frame.culledLayers, portalSources: frame.portalSources,
                                         containsAppDefinedLayer: frame.containsAppDefinedLayer, layerCandidates: frame.layerCandidates,
                                         viewRecords: frame.viewRecords)
                }
                frame.releaseMaskWalkRecords()
                guard let regions else {
                    return .unsettled(frame)
                }
                if leftOutCover(of: frame, in: window) { return .fallback(frame) }
                if isKeyLayer {
                    mirror.inlineMask.noteScreen(UIViewController.ph_topViewController(base: window.rootViewController) ?? window)
                }
                let remaining = mirror.maskInline(regions, in: frame, usesPresentedBudget: isKeyLayer, tag: inlineMaskTag(view:layer:))
                let wholeFrame = frame.masksWholeFrame ? [window.bounds] : nil
                let remainingRects = wholeFrame ?? remaining.map(\.rect)
                let maskRects = collectMaskRects ? wholeFrame ?? regions.map(\.rect) : []
                frame.freeze()
                let wireframe = createBasicWireframe(window, maskingGeneration: maskingGeneration)
                wireframe.type = "screenshot"
                wireframe.maskableWidgets = remainingRects
                wireframe.screenshotPixelScale = frame.scale
                return .frozen(frame, wireframe, maskRects: maskRects)
            }

            /// One capture instead of settle-then-shoot: the settle check exists because drawHierarchy shows the render
            /// server's last frame rather than the current tree. The mirror copies the presentation tree the mask rects
            /// are measured from, in the same turn, so pixels and masks agree without waiting. The render starts a turn later, off main.
            private func captureMirrored(window: UIWindow, screenName: String?, postHog: PostHogSDK, mirror: PostHogGPUMirrorCapture, scale: CGFloat) {
                let timestampDate = Date()
                let frame: PostHogGPUMirrorCapture.Frame, wireframe: RRScreenshotFrame
                switch mirrorAndMask(window, mirror: mirror, scale: scale) {
                case .skipped:
                    endGPUCapture(nil)
                    return
                case .unbuilt:
                    endGPUCapture(nil, fallback: SettledCaptureRequest(layers: [window], screenName: screenName, postHog: postHog))
                    return
                case let .unsettled(unsettled):
                    hedgeLog("[Session Replay] Skipping snapshot: a masked view hasn't been laid out yet")
                    endGPUCapture(unsettled)
                    return
                case let .fallback(unused):
                    endGPUCapture(unused, fallback: SettledCaptureRequest(layers: [window], screenName: screenName, postHog: postHog))
                    return
                case let .frozen(frozen, frozenWireframe, _):
                    frame = frozen
                    wireframe = frozenWireframe
                }
                let capture = MirroredCapture(frame: frame, wireframe: wireframe, windowSize: window.bounds.size,
                                              screenName: screenName, timestampDate: timestampDate,
                                              sessionId: postHog.sessionManager.getSessionId(readOnly: true))
                // Split materialize onto a later turn so walk + masking and layer commits don't share one frame budget.
                PostHogGPUMirrorCapture.onNextRunLoopTurn { [weak self, weak window] in
                    frame.whenPreparedOnMain {
                        guard let self else {
                            frame.release()
                            return
                        }
                        self.encodeMirrored(capture, window: window, postHog: postHog)
                    }
                }
            }

            /// Instruments intervals for each GPU capture's main-thread turns and the off-main render between them.
            private static let signposter = OSSignposter(subsystem: "com.posthog", category: "SessionReplay")

            /// Main thread, after `freeze` and the foreground check, with the render slot claimed. Calls `completion` on
            /// `dispatchQueue` with `nil` if a background drain skipped the frame; keep the frame unreleased until then.
            static func encodeAndReadBack(_ frame: PostHogGPUMirrorCapture.Frame, completion: @escaping (PostHogGPUMirrorCapture.Readback?) -> Void) {
                let generation = PostHogGPUMirrorCapture.encodeGeneration
                frame.whenPreparedOnMain {
                    guard PostHogGPUMirrorCapture.encodeGeneration == generation else {
                        dispatchQueue.async { completion(nil) }
                        return
                    }
                    switch frame.materializeIfNeeded() {
                    case .ready:
                        break
                    case .drained:
                        dispatchQueue.async { completion(nil) }
                        return
                    case .failed:
                        dispatchQueue.async { completion(.failed) }
                        return
                    }
                    PostHogGPUMirrorCapture.encodeQueue.async {
                        let signpost = signposter.beginInterval("GPU capture encode")
                        defer { signposter.endInterval("GPU capture encode", signpost) }
                        guard PostHogGPUMirrorCapture.encodeGeneration == generation else {
                            dispatchQueue.async { completion(nil) }
                            return
                        }
                        #if TESTING
                            let encodeAllowed = beforeEncodeForTesting?() ?? true
                        #else
                            let encodeAllowed = true
                        #endif
                        guard encodeAllowed, frame.encode() else {
                            dispatchQueue.async { completion(.failed) }
                            return
                        }
                        frame.readbackResult(on: dispatchQueue, completion: completion)
                    }
                }
            }

            /// Main thread, on `didEnterBackground`. See `PostHogGPUMirrorCapture.drainEncodeQueue`.
            static func drainGPUEncodes() {
                PostHogGPUMirrorCapture.drainEncodeQueue()
            }

            #if TESTING
                static var gpuEncodeQueueForTesting: DispatchQueue { PostHogGPUMirrorCapture.encodeQueue }
                static var backgroundGenerationForTesting: Int { PostHogGPUMirrorCapture.encodeGeneration }
                /// Called on the encode queue before each encode; false fails it as a render failure would.
                static var beforeEncodeForTesting: (() -> Bool)?
            #endif

            /// The read-back pixels as the screenshot the rect pass and encode take.
            static func screenshot(_ pixels: CGImage, of frame: PostHogGPUMirrorCapture.Frame) -> UIImage {
                UIImage(cgImage: pixels, scale: frame.scale, orientation: .up)
            }

            /// What the mask walk of a GPU capture leaves its frame with, before any inline masking.
            enum GPUMaskWalk: Equatable {
                case rects([CGRect])
                /// A masked view hasn't been laid out yet.
                case skip
                /// The mirror left out the full-window cover, so the frame would show what it hides: the default
                /// capture path takes it instead.
                case fallback
            }

            /// The mask walk of a GPU capture, between `build` and `freeze`, without inline masking.
            func maskableRects(for frame: PostHogGPUMirrorCapture.Frame, in window: UIWindow) -> GPUMaskWalk {
                let regions = collectMaskedRegions(in: window, culledLayers: frame.culledLayers, portalSources: frame.portalSources,
                                                   containsAppDefinedLayer: frame.containsAppDefinedLayer, layerCandidates: frame.layerCandidates,
                                                   viewRecords: frame.viewRecords)
                frame.releaseMaskWalkRecords()
                guard let regions else {
                    return .skip
                }
                return leftOutCover(of: frame, in: window) ? .fallback : .rects(frame.masksWholeFrame ? [window.bounds] : regions.map(\.rect))
            }

            /// Whether the mirror left out the full-window cover, or a presented view that may be one, or an ancestor.
            private func leftOutCover(of frame: PostHogGPUMirrorCapture.Frame, in window: UIWindow) -> Bool {
                if let cover = PostHogPresentationCover.frontmostFullWindowCover(in: window, countsUnplaced: true)?.layer,
                   isCulledWithAncestors(cover, frame.culledLayers)
                {
                    return true
                }
                return PostHogPresentationCover.unreadablePresentedViews(in: window).contains {
                    isCulledWithAncestors($0.layer, frame.culledLayers)
                }
            }

            private struct MirroredCapture {
                let frame: PostHogGPUMirrorCapture.Frame
                let wireframe: RRScreenshotFrame
                let windowSize: CGSize
                let screenName: String?
                let timestampDate: Date
                let sessionId: String?
            }

            /// Main thread, with the render slot still claimed by `captureMirrored`. Hands the frozen mirror to the encode
            /// queue, then uploads its pixels.
            private func encodeMirrored(_ capture: MirroredCapture, window: UIWindow?, postHog: PostHogSDK) {
                let signpost = Self.signposter.beginInterval("GPU capture turn 2")
                defer { Self.signposter.endInterval("GPU capture turn 2", signpost) }
                let frame = capture.frame
                // The turn in between can stop replay, close the window or background the app (no GPU work allowed there).
                guard window != nil, postHog.isSessionReplayActive(), !DI.main.appLifecyclePublisher.isInBackground else {
                    endGPUCapture(frame)
                    return
                }

                let wireframe = capture.wireframe
                Self.encodeAndReadBack(frame) { [weak self, weak window] readback in
                    let image = readback?.image
                    if let self, let image, let window, let sessionId = capture.sessionId, postHog.isSessionReplayActive() {
                        self.renderAndEnqueueScreenshot(wireframe, window: window, windowSize: capture.windowSize, screenName: capture.screenName,
                                                        postHog: postHog, timestampDate: capture.timestampDate,
                                                        image: Self.screenshot(image, of: frame), sessionId: sessionId)
                    }
                    DispatchQueue.main.async {
                        guard let self else {
                            frame.release()
                            return
                        }
                        if readback != nil, image == nil, let window, postHog.isSessionReplayActive(),
                           !DI.main.appLifecyclePublisher.isInBackground
                        {
                            self.endGPUCapture(frame, fallback: SettledCaptureRequest(layers: [window], screenName: capture.screenName, postHog: postHog))
                        } else {
                            self.endGPUCapture(frame)
                        }
                    }
                }
            }
        }

        extension PostHogReplayIntegration {
            /// The layers of one GPU capture. Windows are held weakly, so a window's last release never lands on the replay
            /// queue the readback completes on.
            private final class LayeredGPUCapture {
                private let layers: [Weak<UIWindow>]
                let screenName: String?
                let postHog: PostHogSDK
                /// The session the layers are captured in; a frame that outlives it is dropped.
                let sessionId: String
                let timestampDate = Date()
                /// The base's size when the layers were picked; the frame is laid out in it.
                let baseSize: CGSize
                var captured: [(index: Int, wireframe: RRScreenshotFrame)] = []
                /// Every layer's masked regions, a blank layer's included, by layer index.
                var maskRects: [[CGRect]]
                var count: Int { layers.count }

                init(layers: [UIWindow], screenName: String?, postHog: PostHogSDK, sessionId: String) {
                    self.layers = layers.map { Weak($0) }
                    maskRects = Array(repeating: [], count: layers.count)
                    baseSize = layers.first?.bounds.size ?? .zero
                    self.screenName = screenName
                    self.postHog = postHog
                    self.sessionId = sessionId
                }

                var windows: [UIWindow]? {
                    let windows = layers.compactMap(\.value)
                    return windows.count == layers.count ? windows : nil
                }

                var fallback: SettledCaptureRequest? {
                    windows.map { SettledCaptureRequest(layers: $0, screenName: screenName, postHog: postHog) }
                }

                /// The windows of the captured layers, aligned with `captured`; nil once any window is gone.
                var capturedWindows: [UIWindow]? {
                    windows.map { windows in captured.map { windows[$0.index] } }
                }
            }

            /// Main thread, with the render slot claimed. Layers are captured one at a time because the mirror holds one frame
            /// per window size; the slot stays claimed until the last layer is read back.
            func scheduleLayeredGPUCapture(layers: [UIWindow], screenName: String?, postHog: PostHogSDK) {
                guard let sessionId = postHog.sessionManager.getSessionId(readOnly: true), !sessionId.isEmpty else {
                    endGPUCapture(nil)
                    return
                }
                let capture = LayeredGPUCapture(layers: layers, screenName: screenName, postHog: postHog, sessionId: sessionId)
                guard let mirror = gpuMirror else {
                    endGPUCapture(nil, fallback: capture.fallback)
                    return
                }
                captureLayer(0, of: capture, mirror: mirror)
            }

            private func captureLayer(_ index: Int, of capture: LayeredGPUCapture, mirror: PostHogGPUMirrorCapture) {
                guard let windows = capture.windows, capture.postHog.isRecordingReplay(in: capture.sessionId),
                      !DI.main.appLifecyclePublisher.isInBackground
                else {
                    endGPUCapture(nil)
                    return
                }
                let window = windows[index]
                let scale = gpuPixelScale(window)
                if mirror.needsPrewarm(for: window.bounds.size, scale: scale) {
                    let generation = mirror.purgeGeneration
                    mirror.prewarm(size: window.bounds.size, scale: scale) { [weak self] in
                        guard let self else { return }
                        // A memory warning purged the warm-up: don't start another one under memory pressure.
                        guard mirror.purgeGeneration == generation else {
                            self.endGPUCapture(nil)
                            return
                        }
                        self.captureLayer(index, of: capture, mirror: mirror)
                    }
                    return
                }
                switch mirrorAndMask(window, mirror: mirror, scale: scale, collectMaskRects: index > 0, isKeyLayer: index + 1 == capture.count) {
                case .skipped:
                    endGPUCapture(nil)
                case .unbuilt:
                    endGPUCapture(nil, fallback: capture.fallback)
                case let .unsettled(frame):
                    hedgeLog("[Session Replay] Skipping snapshot: a masked view hasn't been laid out yet")
                    endGPUCapture(frame)
                case let .fallback(frame):
                    endGPUCapture(frame, fallback: capture.fallback)
                case let .frozen(frame, wireframe, maskRects):
                    capture.maskRects[index] += maskRects
                    guard preMeasureUpperLayerMasks(above: index, windows: windows, into: capture) else {
                        hedgeLog("[Session Replay] Skipping snapshot: a masked view hasn't been laid out yet")
                        endGPUCapture(frame)
                        return
                    }
                    PostHogGPUMirrorCapture.onNextRunLoopTurn { [weak self] in
                        frame.whenPreparedOnMain {
                            guard let self else {
                                frame.release()
                                return
                            }
                            self.encodeLayer(index, frame: frame, wireframe: wireframe, of: capture, mirror: mirror)
                        }
                    }
                }
            }

            /// The layers above freeze later, so a shield removed in between would unmask this layer: measure theirs now, in this
            /// layer's turn. False when a masked view above isn't laid out yet.
            private func preMeasureUpperLayerMasks(above index: Int, windows: [UIWindow], into capture: LayeredGPUCapture) -> Bool {
                for upper in (index + 1) ..< windows.count {
                    guard let regions = collectMaskedRegions(in: windows[upper]) else { return false }
                    capture.maskRects[upper] += regions.map(\.rect)
                }
                return true
            }

            private func encodeLayer(_ index: Int, frame: PostHogGPUMirrorCapture.Frame, wireframe: RRScreenshotFrame, of capture: LayeredGPUCapture,
                                     mirror: PostHogGPUMirrorCapture)
            {
                let signpost = Self.signposter.beginInterval("GPU capture turn 2")
                defer { Self.signposter.endInterval("GPU capture turn 2", signpost) }
                guard capture.windows != nil, capture.postHog.isRecordingReplay(in: capture.sessionId), !DI.main.appLifecyclePublisher.isInBackground else {
                    endGPUCapture(frame)
                    return
                }
                Self.encodeAndReadBack(frame) { [weak self] readback in
                    DispatchQueue.main.async {
                        guard let self else {
                            frame.release()
                            return
                        }
                        guard let readback else {
                            self.endGPUCapture(frame)
                            return
                        }
                        switch readback {
                        case let .image(image):
                            wireframe.image = Self.screenshot(image, of: frame)
                            capture.captured.append((index, wireframe))
                        case .blank where index > 0 && index + 1 < capture.count:
                            // A clear window between the base and the key window, such as the surveys window, adds
                            // nothing. A blank key window may be a cover the mirror can't draw, so it falls back.
                            break
                        case .blank, .failed:
                            let canFallBack = capture.postHog.isRecordingReplay(in: capture.sessionId) && !DI.main.appLifecyclePublisher.isInBackground
                            self.endGPUCapture(frame, fallback: canFallBack ? capture.fallback : nil)
                            return
                        }
                        // Released before the next layer builds: a same-size window renders through this frame's target.
                        frame.release()
                        guard index + 1 == capture.count else {
                            self.captureLayer(index + 1, of: capture, mirror: mirror)
                            return
                        }
                        if let allWindows = capture.windows, let windows = capture.capturedWindows, windows.allSatisfy({ $0.isVisible() }) {
                            if windows[0].bounds.size == capture.baseSize {
                                let wireframes = capture.captured.map(\.wireframe)
                                Self.addUpperLayerMasks(to: wireframes, of: windows, maskRects: capture.maskRects, in: allWindows)
                                self.enqueueLayers(wireframes, of: windows, screenName: capture.screenName,
                                                   postHog: capture.postHog, timestampDate: capture.timestampDate,
                                                   sessionId: capture.sessionId)
                            } else {
                                hedgeLog("[Session Replay] Skipping snapshot: the app window resized during capture")
                            }
                        } else {
                            hedgeLog("[Session Replay] Skipping snapshot: a window layer went away during capture")
                        }
                        self.endGPUCapture(nil)
                    }
                }
            }
        }
    #else
        private extension PostHogReplayIntegration {
            func scheduleGPUCapture(window: UIWindow, screenName: String?, postHog: PostHogSDK) {
                scheduleSettledCapture(layers: [window], screenName: screenName, postHog: postHog)
            }

            func scheduleLayeredGPUCapture(layers: [UIWindow], screenName: String?, postHog: PostHogSDK) {
                scheduleSettledCapture(layers: layers, screenName: screenName, postHog: postHog)
            }

            func prewarmGPUCapture(_: PostHogSDK) {}

            func observeGPUCaptureLifecycle(_: PostHogSDK) {}

            func releaseGPUCapture() {}
        }
    #endif

    private extension PostHogReplayIntegration {
        static func screenshotRenderer(_ renderer: PostHogScreenshotRenderer) -> PostHogScreenshotRenderer {
            #if TESTING
                screenshotRendererForTesting ?? renderer
            #else
                renderer
            #endif
        }
    }

    #if TESTING
        extension PostHogReplayIntegration {
            /// The view layers whose `findMaskableLayers` walk was answered from the mirror's recorded candidates rather than live.
            static var recordedLayerWalksForTesting = Set<ObjectIdentifier>()

            /// drawHierarchy draws nothing without a window scene, so hostless tests route the default path's
            /// render through this renderer instead.
            static var screenshotRendererForTesting: PostHogScreenshotRenderer?

            /// Runs in `handleSessionChanged` after its explicit-stop and flag gates, before it re-evaluates sampling.
            static var onSessionChangeGatesPassedForTesting: (() -> Void)?

            var isScreenshotRenderInFlightForTesting: Bool {
                screenshotRenderLock.withLock { isScreenshotRenderInFlight }
            }

            var presentationTreeResumeTimeForTesting: CFTimeInterval {
                get { presentationTreeResumeTime }
                set { presentationTreeResumeTime = newValue }
            }
        }

        extension PostHogReplayIntegration {
            struct MaskCaptureForTesting {
                /// The final image the WebP encode is given: the pixels with the rect pass applied.
                let image: UIImage
                let rectRegions: [CGRect]
                let inlineRegionCount: Int
                /// Deferred region rects the mask walk's turn read, each a measurement of the view on main.
                let deferredMeasurements: Int
                let turn1Milliseconds: Double
                let turn2Milliseconds: Double
                var turn3Milliseconds: Double
                let webpBytes: Int
            }

            private static func result(encoding wireframe: RRScreenshotFrame, inlineRegionCount: Int, deferredMeasurements: Int = 0,
                                       turn1Milliseconds: Double, turn2Milliseconds: Double = 0) -> MaskCaptureForTesting?
            {
                let rects = wireframe.maskableWidgets ?? []
                guard let (image, base64) = wireframe.encodeImage(), let base64,
                      let data = Data(base64Encoded: base64.components(separatedBy: ",").last ?? "")
                else { return nil }
                return MaskCaptureForTesting(image: image, rectRegions: rects, inlineRegionCount: inlineRegionCount,
                                             deferredMeasurements: deferredMeasurements, turn1Milliseconds: turn1Milliseconds,
                                             turn2Milliseconds: turn2Milliseconds, turn3Milliseconds: 0, webpBytes: data.count)
            }

            /// The settled path as production runs it (rect collection, toImage, maskImage), then the upload's WebP encode.
            func defaultPathCaptureForTesting(window: UIWindow) -> MaskCaptureForTesting? {
                let start = CACurrentMediaTime()
                guard let capture = collectScreenshotMetadata(window), let image = capture.image else { return nil }
                let milliseconds = (CACurrentMediaTime() - start) * 1000
                capture.wireframe.image = image
                return Self.result(encoding: capture.wireframe, inlineRegionCount: 0, turn1Milliseconds: milliseconds)
            }

            /// The GPU path as production runs it, minus upload.
            func gpuPathCaptureForTesting(window: UIWindow, mirror: PostHogGPUMirrorCapture, scale: CGFloat,
                                          completion: @escaping (MaskCaptureForTesting?) -> Void)
            {
                let start = CACurrentMediaTime()
                let measuredBefore = MaskedRegion.deferredMeasurementsForTesting
                let mirrored = mirrorAndMask(window, mirror: mirror, scale: scale)
                let deferredMeasurements = MaskedRegion.deferredMeasurementsForTesting - measuredBefore
                let milliseconds = (CACurrentMediaTime() - start) * 1000
                guard case let .frozen(frame, wireframe, _) = mirrored else {
                    switch mirrored {
                    case let .unsettled(frame), let .fallback(frame): frame.release()
                    case .skipped, .unbuilt, .frozen: break
                    }
                    completion(nil)
                    return
                }
                let inlineCount = mirror.inlineMask.lastInlineRegionCountForTesting
                PostHogGPUMirrorCapture.onNextRunLoopTurn {
                    frame.whenPreparedOnMain {
                        let turn2Start = CACurrentMediaTime()
                        let materialized = frame.materializeIfNeeded() == .ready
                        let turn2Milliseconds = (CACurrentMediaTime() - turn2Start) * 1000
                        guard materialized else {
                            frame.release()
                            completion(nil)
                            return
                        }
                        Self.encodeAndReadBack(frame) { readback in
                            var encoded: MaskCaptureForTesting?
                            if let image = readback?.image {
                                wireframe.image = Self.screenshot(image, of: frame)
                                encoded = Self.result(encoding: wireframe, inlineRegionCount: inlineCount,
                                                      deferredMeasurements: deferredMeasurements, turn1Milliseconds: milliseconds,
                                                      turn2Milliseconds: turn2Milliseconds)
                            }
                            DispatchQueue.main.async {
                                let turn3Start = CACurrentMediaTime()
                                frame.release()
                                encoded?.turn3Milliseconds = (CACurrentMediaTime() - turn3Start) * 1000
                                completion(encoded)
                            }
                        }
                    }
                }
            }

            /// Every class the mask walk masks as text, an image, a web view or a sandboxed view, as (view, layer) class pairs.
            /// Not buttons: their chrome is kept and their title label masked as a label.
            var maskedClassesForTesting: [(view: AnyClass?, layer: AnyClass)] {
                let views: [AnyClass] = [UILabel.self, UITextField.self, UITextView.self, UIImageView.self, WKWebView.self, UISwitch.self,
                                         UIPickerView.self]
                    + [reactNativeTextView, reactNativeParagraphView, reactNativeImageView, reactNativeImageComponentView, reactNativeSvgView,
                       systemSandboxedView].compactMap { $0 } + (Self.swiftUITextBasedViewTypes + Self.swiftUIFlattenedContentTypes).filter { $0 is UIView.Type }
                let layers = (Self.swiftUITextBasedViewTypes + Self.swiftUIImageLayerTypes + Self.swiftUIFlattenedContentTypes).filter { $0 is CALayer.Type }
                return views.map { (view: $0, layer: CALayer.self) } + layers.map { (view: nil, layer: $0) }
            }
        }
    #endif

    // MARK: - Explicitly masked touches

    extension PostHogReplayIntegration {
        func unmaskedTouch(_ touch: UITouch, in window: UIWindow) -> (phase: UITouch.Phase, location: CGPoint)? {
            // Presentation-layer reads can trap on camera windows, and no frames are captured there.
            if window.hasCameraForReplay() || window.hasUnreadablePresentationForReplay() {
                return nil
            }
            let location = touch.location(in: window)
            return isInsideExplicitMask(location, in: window) ? nil : (phase: touch.phase, location: location)
        }
    }

    private extension PostHogReplayIntegration {
        /// Nil for other phases and for touches in an explicit mask. A touch that began masked stays dropped
        /// through its end, because a handler of its start may have removed or hidden the masked view.
        func recordableTouch(_ touch: UITouch, in window: UIWindow) -> (phase: UITouch.Phase, location: CGPoint)? {
            let id = ObjectIdentifier(touch)
            switch touch.phase {
            case .began:
                guard let recordable = unmaskedTouch(touch, in: window) else {
                    suppressedTouches.insert(id)
                    return nil
                }
                suppressedTouches.remove(id)
                return recordable
            case .ended:
                if suppressedTouches.remove(id) != nil {
                    return nil
                }
                return unmaskedTouch(touch, in: window)
            case .cancelled:
                suppressedTouches.remove(id)
                return nil
            default:
                return nil
            }
        }

        /// Whether `point` lands on a `ph-no-capture` view or a `postHogMask()` region. Masking
        /// heuristics such as `maskAllTextInputs` don't count, so taps on text fields are still recorded.
        func isInsideExplicitMask(_ point: CGPoint, in window: UIWindow) -> Bool {
            let cover = PostHogPresentationCover.frontmostFullWindowCover(in: window)
            let masked = PostHogSessionReplayMaskRegistry.shared.maskedRects(in: window, insideCover: cover)
            // An unsettled reporter's region is unknown yet, so fail closed like the frame masker.
            if masked.hasUnsettledReporters || masked.rects.contains(where: { $0.contains(point) }) {
                return true
            }

            guard let cover else {
                return noCaptureViewExists(in: window, at: point, of: window, ancestorAnimating: false)
            }
            let ancestors = ancestorsTopDown(of: cover, in: window)
            if let decision = coverAncestorMaskDecision(ancestors) {
                return decision
            }
            return noCaptureViewExists(in: cover, at: point, of: window, ancestorAnimating: ancestors.contains(where: \.hasRunningAnimation))
        }

        /// The frame masker draws masks at the presentation rect, so an animating view also
        /// matches where it is drawn.
        func noCaptureViewExists(in view: UIView, at windowPoint: CGPoint, of window: UIWindow, ancestorAnimating: Bool) -> Bool {
            let animating = ancestorAnimating || view.hasRunningAnimation
            let point = window.convert(windowPoint, to: view)
            guard view.bounds.contains(point) || (animating && view.toPresentationRect(window).contains(windowPoint)),
                  !view.isNoMask()
            else {
                return false
            }
            if view.isNoCapture() {
                return true
            }
            return view.subviews.contains { subview in
                subview.isVisibleForMasking()
                    && noCaptureViewExists(in: subview, at: windowPoint, of: window, ancestorAnimating: animating)
            }
        }

        /// The frame masker's subtree rules for the views above the cover, read top down so a
        /// `ph-no-mask` above a `ph-no-capture` ancestor wins. Nil when neither decides.
        func coverAncestorMaskDecision(_ ancestors: [UIView]) -> Bool? {
            for ancestor in ancestors {
                if ancestor.isNoMask() {
                    return false
                }
                if ancestor.isNoCapture() {
                    return true
                }
            }
            return nil
        }
    }

    // MARK: - Window layers

    extension PostHogReplayIntegration {
        #if TESTING
            /// Hostless tests have no scene to read the key window's siblings from.
            static var windowLayerCandidatesForTesting: [UIWindow]?
        #endif

        /// The windows a screenshot shows, bottom first. The key window alone, unless it sits above the app's own window, as
        /// React Native's alert does in a window of its own: then the app window and the windows between the two as well.
        static func screenshotLayers(for keyWindow: UIWindow) -> [UIWindow] {
            #if TESTING
                if let candidates = windowLayerCandidatesForTesting {
                    return screenshotLayers(keyWindow: keyWindow, candidates: candidates)
                }
            #endif
            return screenshotLayers(keyWindow: keyWindow, candidates: keyWindow.windowScene?.windows ?? [])
        }

        /// The base is the topmost visible `.normal` window. Windows above the key window are left out: nobody is using
        /// them, and an app with a permanent overlay window would otherwise pay for a second capture on every frame.
        static func screenshotLayers(keyWindow: UIWindow, candidates: [UIWindow]) -> [UIWindow] {
            guard keyWindow.windowLevel.rawValue > UIWindow.Level.normal.rawValue, candidates.count > 1 else {
                return [keyWindow]
            }
            let ordered = candidates.enumerated()
                .sorted { ($0.element.windowLevel.rawValue, $0.offset) < ($1.element.windowLevel.rawValue, $1.offset) }
                .map(\.element)
            guard let base = ordered.last(where: { $0.windowLevel == .normal && isLayerCandidate($0) }),
                  isLayerCandidate(keyWindow), keyWindow.screen === base.screen,
                  let keyIndex = ordered.firstIndex(where: { $0 === keyWindow })
            else {
                return [keyWindow]
            }
            let between = ordered[..<keyIndex].filter {
                $0.windowLevel.rawValue > base.windowLevel.rawValue && isLayerCandidate($0) && $0.screen === base.screen
            }
            let layers = [base] + between + [keyWindow]
            // A screen hidden behind an opaque window, such as a passcode cover, never leaves the device.
            guard let cover = layers.dropFirst().lastIndex(where: { isOpaqueCover($0, over: base) }) else { return layers }
            return Array(layers[cover...])
        }

        private static func isOpaqueCover(_ window: UIWindow, over base: UIWindow) -> Bool {
            // Failing closed: a window whose presentation can't be read hides what's under it, and its own capture is
            // skipped. A camera window is never walked: copying its layers traps.
            if !window.hasCameraForReplay(), window.hasUnreadablePresentationForReplay() { return true }
            if base.layer.hasUnreadableOwnPresentation { return true }
            guard isUnclippedCover(window, over: base) else { return false }
            if PostHogPresentationCover.hasOpaqueBackground(window) { return true }
            if let root = window.rootViewController?.viewIfLoaded, root.window === window, !root.isHidden,
               isUnclippedCover(root, over: base), PostHogPresentationCover.hasOpaqueBackground(root)
            {
                return true
            }
            return !window.hasCameraForReplay() && PostHogPresentationCover.frontmostFullWindowCover(in: window, countsUnplaced: true) != nil
        }

        /// Checks the presentation as well as the model: a cover fading or sliding in doesn't hide the base yet.
        private static func isUnclippedCover(_ view: UIView, over base: UIWindow) -> Bool {
            let layer = view.layer
            guard PostHogPresentationCover.isUnmodifiedRectangle(layer, in: base.layer),
                  view.convert(view.bounds, to: base).contains(base.bounds)
            else {
                return false
            }
            // Under an app-defined layer the presentation can't be read without copying it; the model is the screen only
            // while nothing in either chain animates.
            if layer.hasAppDefinedLayerInChain || base.layer.hasAppDefinedLayerInChain {
                return !layer.hasAnimationInChain && !base.layer.hasAnimationInChain
            }
            let presentation = layer.presentation() ?? layer
            let basePresentation = base.layer.presentation() ?? base.layer
            return PostHogPresentationCover.isUnmodifiedRectangle(presentation, in: basePresentation)
                && presentation.convert(presentation.bounds, to: basePresentation).contains(basePresentation.bounds)
        }

        /// For each layer, the mask rects of every layer above it, converted into its own coordinates by `convert(rect,
        /// sourceLayer, targetLayer)` and clipped to its `bounds`.
        static func upperLayerMaskRects(_ maskRects: [[CGRect]], bounds: [CGRect],
                                        convert: (CGRect, _ source: Int, _ target: Int) -> CGRect) -> [[CGRect]]
        {
            maskRects.indices.map { lower in
                maskRects.indices.dropFirst(lower + 1).flatMap { upper in
                    maskRects[upper].compactMap { rect -> CGRect? in
                        let clipped = convert(rect, upper, lower).intersection(bounds[lower])
                        return clipped.isNull || clipped.isEmpty ? nil : clipped
                    }
                }
            }
        }

        private static func isLayerCandidate(_ window: UIWindow) -> Bool {
            guard !window.isHidden, window.alpha > 0, !window.bounds.isEmpty else { return false }
            return !window.isKeyboardWindow && !NSStringFromClass(type(of: window)).hasPrefix("_UI")
        }

        /// Main thread, settled path. A layer that can't be captured drops the frame, so a window is never sent without
        /// the ones under it. `upperMaskRects` are each layer's masks without occlusion cuts, carried to the layers below
        /// it, which are uploaded without its occluders; a nil entry carries that layer's own masks.
        fileprivate func performLayeredScreenshotCapture(layers: [UIWindow], screenName: String?, postHog: PostHogSDK,
                                                         renderer: PostHogScreenshotRenderer, overrideMaskRects: [[CGRect]?],
                                                         upperMaskRects: [[CGRect]?])
        {
            defer { finishScreenshotRender() }
            guard postHog.isSessionReplayActive() else { return }

            let timestampDate = Date()
            var wireframes: [RRScreenshotFrame] = []
            for (layer, maskRects) in zip(layers, overrideMaskRects) {
                guard let capture = collectScreenshotMetadata(layer, renderer: renderer, overrideMaskRects: maskRects, renderImage: false) else {
                    return
                }
                wireframes.append(capture.wireframe)
            }

            // One pause covering every layer's render, so a slow scene backs the motion renderer off as a whole.
            let start = CACurrentMediaTime()
            defer {
                if renderer == .presentationTree {
                    let end = CACurrentMediaTime()
                    presentationTreeResumeTime = end + (end - start) * Self.presentationTreePauseFactor
                }
            }
            for (layer, wireframe) in zip(layers, wireframes) {
                guard let image = renderScreenshot(layer, renderer: renderer, uploadScale: wireframe.screenshotPixelScale),
                      image.size.hasSize()
                else {
                    return
                }
                wireframe.image = image
            }
            let carried = zip(wireframes, upperMaskRects).map { $1 ?? $0.maskableWidgets ?? [] }
            Self.addUpperLayerMasks(to: wireframes, of: layers, maskRects: carried, in: layers)
            enqueueLayers(wireframes, of: layers, screenName: screenName, postHog: postHog, timestampDate: timestampDate)
        }

        /// A mask hides what's under it, in the windows below too. A translucent or blur shield in an upper window isn't a
        /// mask, so the layers under it are still captured as drawn. `maskRects` are each of `maskLayers`' masked regions
        /// in its own coordinates; `maskLayers` are the windows picked for the frame, bottom first, any left out of
        /// `layers` included.
        static func addUpperLayerMasks(to wireframes: [RRScreenshotFrame], of layers: [UIWindow], maskRects: [[CGRect]],
                                       in maskLayers: [UIWindow])
        {
            let upperMaskRects = upperLayerMaskRects(maskRects, bounds: maskLayers.map(\.bounds)) { rect, source, target in
                maskLayers[target].convert(rect, from: maskLayers[source])
            }
            for (wireframe, layer) in zip(wireframes, layers) {
                guard let index = maskLayers.firstIndex(where: { $0 === layer }), !upperMaskRects[index].isEmpty else { continue }
                wireframe.maskableWidgets = (wireframe.maskableWidgets ?? []) + upperMaskRects[index]
            }
        }

        fileprivate func enqueueLayers(_ wireframes: [RRScreenshotFrame], of layers: [UIWindow], screenName: String?, postHog: PostHogSDK,
                                       timestampDate: Date, sessionId: String? = nil)
        {
            guard let base = layers.first, sessionId.map(postHog.isRecordingReplay(in:)) ?? postHog.isSessionReplayActive() else { return }
            for (wireframe, layer) in zip(wireframes, layers).dropFirst() {
                let frame = layer.convert(layer.bounds, to: base)
                wireframe.posX = frame.origin.x.toInt() ?? 0
                wireframe.posY = frame.origin.y.toInt() ?? 0
            }
            captureSnapshot(wireframes, window: base, windowSize: base.bounds.size, screenName: screenName, postHog: postHog,
                            timestampDate: timestampDate, sessionId: sessionId)
        }
    }

    #if TESTING
        extension PostHogReplayIntegration {
            static func clearInstalls() {
                integrationInstallState.clear()
            }

            /// Set synchronously, unlike the scheduler's observer, which is installed on the main thread.
            var hasCaptureSubscription: Bool {
                captureOpportunityToken != nil
            }

            /// Whether this integration's own capture subscription has reached the shared observer.
            /// The token is read first, so another product keeping the shared observer installed cannot
            /// make an unsubscribed integration report true. Main-confined, like
            /// `ApplicationRunLoopPublisher.isObserving`.
            var isCaptureSchedulerObserving: Bool {
                captureOpportunityToken != nil && captureScheduler.isObserving
            }

            var captureBackoffForTesting: PostHogReplayCaptureBackoff {
                captureBackoff
            }

            /// Runs during install just before the remote config listener is registered.
            static var beforeRemoteConfigSubscribeForTesting: (() -> Void)?

            /// Runs during install between the masking seed's read of the cached config and its commit.
            static var afterInitialMaskingParseForTesting: ((PostHogReplayIntegration) -> Void)?
        }
    #endif

    #if TESTING
        extension PostHogReplayIntegration {
            static var composeViewClassCountForTesting: Int { composeViewClasses.count }
        }
    #endif
#elseif os(iOS)
    // SPM builds with the `SessionReplay` trait disabled don't compile the replay engine, libwebp or
    // the replay API. This type only namespaces the mask-region helpers in PostHogMaskSettleAnalysis.swift,
    // which `postHogMask()` still uses to keep autocapture out of masked regions.
    enum PostHogReplayIntegration {}
#endif

// swiftlint:enable cyclomatic_complexity file_length
