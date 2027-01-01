// swiftlint:disable file_length cyclomatic_complexity

//
//  PostHogSDK.swift
//  PostHogSDK
//
//  Created by Ben White on 07.02.23.
//

import Foundation

#if os(iOS) || os(tvOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#elseif os(watchOS)
    import WatchKit
#endif

#if os(iOS) || os(macOS)
    import UserNotifications
#endif

// SDK compliance harness 0.9.0 validates retry timing against this base cadence.
let retryDelay = 1.0
let maxRetryDelay = 30.0

// renamed to PostHogSDK due to https://github.com/apple/swift/issues/56573
/// Main entry point for capturing analytics, feature flags, logs, surveys, and session replay.
///
/// Use `PostHogSDK.shared` for the default singleton instance, or `PostHogSDK.with(_:)`
/// to create an additional configured instance.
@objc public class PostHogSDK: NSObject { // swiftlint:disable:this type_body_length
    private var _config: PostHogConfig
    /// `config`/`remoteConfig`/`queue`/`replayQueue` are written under `setupLock` (setup/close) and
    /// read from arbitrary caller threads (capture(), debugProperties()) — guard the references
    /// themselves with the same (recursive) lock so a reader never races `close()`'s teardown.
    private(set) var config: PostHogConfig {
        get { setupLock.withLock { _config } }
        set { setupLock.withLock { _config = newValue } }
    }

    private let appLanguageLock = NSLock()
    private var appLanguageOverride: String?

    private init(_ config: PostHogConfig) {
        _config = config
    }

    private var enabled = false
    private let setupLock = NSRecursiveLock()
    private let optOutLock = NSLock()
    private let groupsLock = NSLock()
    private let flagCallReportedLock = NSLock()
    private let personPropsLock = NSLock()
    private let cachedPersonPropertiesLock = NSLock()
    private let identifyLock = NSLock()
    private let emptyEventNameLock = NSLock()
    private var warnedEmptyEventName = false
    var printWarning: (String) -> Void = hedgeLogWarning

    private let lastScreenLock = NSLock()
    private let replayDebugPropertiesLock = NSLock()
    private let wrapperSendLock = NSLock()
    /// Bumped by `setup` and `close`, so an event built before a reconfigure isn't sent through the new one.
    /// Guarded by `wrapperSendLock`; changed only while `setupLock` is held.
    private var setupGeneration = 0
    /// Test-only: runs after `captureInternal` builds an event and before it picks the queues.
    var onCapturePreparedForTesting: (() -> Void)?
    /// Test-only: runs after `setSessionReplayMinimumDuration` checks the SDK is enabled and before it writes.
    var onMinimumDurationCheckedForTesting: (() -> Void)?
    /// Bumped by `reset()`, so a wrapper send treats a reset that keeps the distinct ID as a new identity.
    private var wrapperResetGeneration = 0
    private var _lastScreenName: String?
    var lastScreenName: String? {
        lastScreenLock.withLock { _lastScreenName }
    }

    private var pushSubscriptionHandler: PostHogPushSubscriptionHandler?
    private var _queue: PostHogQueue<PostHogEvent>?
    private var queue: PostHogQueue<PostHogEvent>? {
        get { setupLock.withLock { _queue } }
        set { setupLock.withLock { _queue = newValue } }
    }

    private let exceptionStepsBufferLock = NSLock()
    private var _exceptionStepsBuffer: PostHogExceptionStepsBuffer?
    /// The reference is written under `setupLock` (setup/close/optIn) and read from arbitrary caller
    /// threads (addExceptionStep/capture), so guard the reference itself with its own lock.
    private var exceptionStepsBuffer: PostHogExceptionStepsBuffer? {
        get { exceptionStepsBufferLock.withLock { _exceptionStepsBuffer } }
        set { exceptionStepsBufferLock.withLock { _exceptionStepsBuffer = newValue } }
    }
    /// Fired with the buffer's current steps whenever they change. The error-tracking autocapture
    /// integration subscribes to mirror them into the crash reporter's `customData`.
    let onExceptionStepsChanged = PostHogMulticastCallback<[[String: Any]]>()
    private var _replayQueue: PostHogReplayQueue?
    private(set) var replayQueue: PostHogReplayQueue? {
        get { setupLock.withLock { _replayQueue } }
        set { setupLock.withLock { _replayQueue = newValue } }
    }

    private(set) var logsQueue: PostHogQueue<PostHogLogRecord>?
    private var _aiQueue: PostHogQueue<PostHogEvent>?
    private(set) var aiQueue: PostHogQueue<PostHogEvent>? {
        get { setupLock.withLock { _aiQueue } }
        set { setupLock.withLock { _aiQueue = newValue } }
    }
    private(set) var storage: PostHogStorage?
    private var surveyIdentityGeneration: String?
    #if !os(watchOS)
        private var reachability: Reachability?
    #endif
    private var flagCallReported: [String: [Any?]] = .init()
    private var _remoteConfig: PostHogRemoteConfig?
    private(set) var remoteConfig: PostHogRemoteConfig? {
        get { setupLock.withLock { _remoteConfig } }
        set { setupLock.withLock { _remoteConfig = newValue } }
    }

    private(set) var context: PostHogContext?
    private static var projectTokens = Set<String>()
    private var installedIntegrations: [PostHogIntegration] = []
    let sessionManager = PostHogSessionManager()
    let onEventCaptured = PostHogMulticastCallback<PostHogEvent>()
    /// Fired after the event context changes (identify, reset, group, register). Integrations such as
    /// crash reporting subscribe to snapshot the context for crash-time capture.
    let onEventContextChanged = PostHogMulticastCallback<[String: Any]>()
    private var sessionIdChangedToken: RegistrationToken?
    private var didEnterBackgroundToken: RegistrationToken?
    private var remoteConfigRetryTokens: [RegistrationToken] = []
    private var pushRemoteConfigToken: RegistrationToken?
    /// Public `onFeatureFlags` listeners. Owned by the SDK rather than `remoteConfig`, so listeners
    /// registered before `setup()` (or across `close()`/`setup()`) keep receiving updates.
    private let onFeatureFlagsLoaded = PostHogMulticastCallback<PostHogFeatureFlagsLoaded>()
    private let featureFlagsListenersLock = NSLock()
    private var featureFlagsListenerTokens: [UUID: RegistrationToken] = [:]
    /// The last update delivered to listeners, replayed to late subscribers. Nil until flags load.
    private var lastFeatureFlagsLoaded: PostHogFeatureFlagsLoaded?
    /// Bumped by `close()`, so a flags notification from the setup it ended is dropped.
    private var featureFlagsSetupGeneration = 0
    private var featureFlagsLoadedToken: RegistrationToken?

    /// Logger facade exposing `trace/debug/info/warn/error/fatal(_:attributes:)`.
    /// `nil` before `setup(_:)` is called.
    @objc public private(set) var logger: PostHogLogger?

    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
        private weak var _replayIntegration: PostHogReplayIntegration?
        /// Same shape as `queue`/`replayQueue` above: written under `setupLock` by install/uninstall,
        /// read from any caller thread by `buildProperties`.
        private var replayIntegration: PostHogReplayIntegration? {
            get { setupLock.withLock { _replayIntegration } }
            set { setupLock.withLock { _replayIntegration = newValue } }
        }

        /// Sends replay plugin records as a `$snapshot` now, with any touches still batched. Dropped when replay
        /// isn't installed.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func captureReplayEvents(_ records: [Any], sessionId: String, date: Date) {
            replayIntegration?.captureEvents(records, sessionId: sessionId, date: date)
        }

        @discardableResult
        func captureReplayNetworkEvents(
            _ records: [Any],
            sessionId: String,
            date: Date,
            transform: @escaping ([Any]) -> [Any]?,
            onComplete: @escaping () -> Void
        ) -> Bool {
            guard let replayIntegration else {
                return false
            }
            replayIntegration.captureEvents(
                records,
                sessionId: sessionId,
                date: date,
                transform: transform,
                onComplete: onComplete
            )
            return true
        }

        private let replayNetworkLifecycle = PostHogReplayNetworkLifecycle()
        private var remoteConfigNetworkLifecycleTokens: [RegistrationToken] = []

        func sessionReplayNetworkPlugin() -> PostHogSessionReplayNetworkPlugin? {
            replayIntegration?.networkPlugin()
        }

        func reconcileReplayNetworkLifecycle() {
            _ = replayNetworkLifecycle.reconcile(postHog: self)
        }

        @discardableResult
        func enqueueNetworkPostCopyRecord(_ record: PostHogPendingNetworkRecord) -> Bool {
            replayNetworkLifecycle.enqueue(record, postHog: self)
        }

        func subscribeToReplayNetworkStops(_ handler: @escaping @Sendable () -> Void) -> UUID {
            replayNetworkLifecycle.subscribeToStops(handler)
        }

        func unsubscribeFromReplayNetworkStops(_ token: UUID) {
            replayNetworkLifecycle.unsubscribeFromStops(token)
        }

        #if TESTING
            func drainNetworkPostCopyQueueForTesting() async {
                await replayNetworkLifecycle.drainForTesting()
            }
        #endif

        /// Fired with the replay touches waiting to be sent, or `nil` once they are sent or dropped. The error-tracking
        /// autocapture integration subscribes to keep them in the crash report, so a crash before the send doesn't lose them.
        let onPendingReplayTouchesChanged = PostHogMulticastCallback<[String: Any]?>()

        /// Whether `optIn()` starts session replay: whether the app wants it, from `config.sessionReplay`
        /// and the app's last `startSessionRecording()`/`stopSessionRecording()` while opted in, so consent
        /// doesn't override a stop. Internal stops don't change it. Guarded by `setupLock`.
        private var startSessionRecordingOnOptIn = true

        private var _sessionReplayMinimumDurationOverride: TimeInterval?
        /// Kept here rather than on the integration so it reaches one installed after the host set it.
        var sessionReplayMinimumDurationOverride: TimeInterval? {
            setupLock.withLock { _sessionReplayMinimumDurationOverride }
        }
    #endif

    #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
        private weak var surveysIntegration: PostHogSurveyIntegration?
    #endif

    /// Shared singleton SDK instance used by most applications.
    ///
    /// Call `setup(_:)` once with a `PostHogConfig` before using capture APIs.
    @objc public nonisolated(unsafe) static let shared: PostHogSDK = .init(PostHogConfig(projectToken: ""))

    deinit {
        #if !os(watchOS)
            self.reachability?.stopNotifier()
        #endif

        sessionIdChangedToken = nil
        uninstallIntegrations()
    }

    /// Enables or disables SDK debug logging at runtime.
    ///
    /// - Parameter enabled: Pass `true` to enable verbose logs or `false` to disable them.
    @objc public func debug(_ enabled: Bool = true) {
        if !isEnabled() {
            return
        }

        toggleHedgeLog(enabled)
    }

    private func withSetupLockAndDeferredReplayNotifications<T>(_ body: () -> T) -> T {
        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            return replayNetworkLifecycle.withDeferredNotifications {
                setupLock.withLock(body)
            }
        #else
            return setupLock.withLock(body)
        #endif
    }

    /// Initializes this SDK instance with the provided configuration.
    ///
    /// Call this once, as early as possible in app startup. Calls made before setup completes are ignored.
    /// Calling setup again on the same instance logs a warning and has no effect.
    ///
    /// - Parameter config: The configuration to install.
    @objc public func setup(_ config: PostHogConfig) {
        withSetupLockAndDeferredReplayNotifications {
            toggleHedgeLog(config.debug)
            if enabled {
                hedgeLog("Setup called despite already being setup!")
                return
            }

            if config.projectToken.isEmpty {
                printWarning("PostHog SDK will be disabled because projectToken is empty.")
                return
            }

            // PostHog rejects a personal API key for capture with a 401, and every event would be dropped.
            if config.projectToken.hasPrefix("phx_") {
                printWarning("PostHog SDK will be disabled because projectToken is a personal API key (phx_...), not a project token (phc_...).")
                return
            }

            if PostHogSDK.projectTokens.contains(config.projectToken) {
                hedgeLog("Project token: \(config.projectToken) already has a PostHog instance.")
            } else {
                PostHogSDK.projectTokens.insert(config.projectToken)
            }

            enabled = true
            self.config = config
            wrapperSendLock.withLock { setupGeneration += 1 }
            let theStorage = PostHogStorage(config)
            storage = theStorage
            let api = PostHogApi(config, storage: theStorage)

            config.storageManager = config.storageManager ?? PostHogStorageManager(config)

            // Ensure device_id is initialized before remote config loads, so it's
            // available for flag requests. Seeded from the anonymous ID on first init.
            _ = config.storageManager?.getDeviceId()

            let theRemoteConfig = PostHogRemoteConfig(config, theStorage, api) { [weak self] in
                self?.getDefaultPersonProperties() ?? [:]
            } currentSessionId: { [weak self] in
                // Read-only: takes only the session manager's lock and never rotates.
                self?.sessionManager.getSessionId(readOnly: true)
            }
            remoteConfig = theRemoteConfig

            #if !os(watchOS)
                reachability = Reachability()
                context = PostHogContext(reachability)
            #else
                context = PostHogContext()
            #endif

            let thePushSubscriptionHandler = PostHogPushSubscriptionHandler(
                api,
                theStorage,
                config,
                distinctIdProvider: { [weak self] in self?.getDistinctId() ?? "" },
                isConnectedProvider: { [weak self] in self?.isNetworkReachable() ?? true },
                isAllowedProvider: { [weak self] in
                    self.map { $0.isEnabled() && !$0.isOptOutState() } ?? false
                },
                isEnabledProvider: { [weak self] in self?.isEnabled() ?? false },
                pushAppIdsProvider: { [weak self] in self?.remoteConfig?.getPushAppIds() },
                onEventContextChanged: onEventContextChanged
            )
            pushSubscriptionHandler = thePushSubscriptionHandler

            // The two subscribers below run on the main queue. Reading `self.remoteConfig` there would take
            // setupLock and wait for setup() to finish, so they capture the instance: weakly, as it stores them.
            // Without the lock they can run while close() does, so each checks it still belongs to this setup.
            let flagsGeneration = featureFlagsListenersLock.withLock { featureFlagsSetupGeneration }

            // Invoked on the main queue, after the new flags are readable through the getters.
            featureFlagsLoadedToken = theRemoteConfig.onFeatureFlagsLoaded.subscribe { [weak self, weak theRemoteConfig] featureFlags in
                guard let self, let remoteConfig = theRemoteConfig else { return }
                let current = remoteConfig.getFeatureFlags() ?? [:]
                // Each notification carries the flags cached when it was sent. If the cache has moved on
                // since (reset() or a newer load), drop it: a newer notification follows if there is one.
                if let featureFlags, !NSDictionary(dictionary: featureFlags).isEqual(to: current) {
                    return
                }
                // nil means the request failed; report the last known flags, like posthog-js.
                // errorsLoading reflects the latest load, so a bootstrap notification after a failure still reports it.
                let loaded = PostHogFeatureFlagsLoaded(
                    featureFlags: featureFlags ?? current,
                    errorsLoading: featureFlags == nil || remoteConfig.didLatestFeatureFlagsLoadFail()
                )
                let isCurrentSetup = self.featureFlagsListenersLock.withLock { () -> Bool in
                    guard self.featureFlagsSetupGeneration == flagsGeneration else { return false }
                    self.lastFeatureFlagsLoaded = loaded
                    return true
                }
                guard isCurrentSetup else { return }
                self.onFeatureFlagsLoaded.invoke(loaded)
            }

            // A device whose project had no push integration was answered 200 and stopped asking.
            // Draining the transition here is the only signal that reaches it.
            pushRemoteConfigToken = theRemoteConfig.onRemoteConfigLoaded.subscribe { [weak self, weak theRemoteConfig, weak thePushSubscriptionHandler] _ in
                guard let thePushSubscriptionHandler,
                      let newlyRegisterable = theRemoteConfig?.consumeNewlyRegisterablePushAppIds(),
                      !newlyRegisterable.isEmpty
                else {
                    return
                }
                // Mark the one-time upgrade recovery done only after the handler has durably cleared
                // any delivered marker, so a crash in between re-runs recovery instead of stranding.
                // Runs on the handler's queue, also when close() released the handler before it cleared
                // anything: mark only while this instance is still the one the SDK is set up with.
                thePushSubscriptionHandler.onPushAppIdsChanged(newlyRegisterable) { [weak self, weak theRemoteConfig] in
                    guard let self, let theRemoteConfig, self.remoteConfig === theRemoteConfig else { return }
                    theRemoteConfig.markPushAppIdsMigrated()
                }
            }

            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                remoteConfigNetworkLifecycleTokens = [
                    theRemoteConfig.onRemoteConfigLoaded.subscribe { [weak self] _ in
                        guard let self else { return }
                        self.replayNetworkLifecycle.reconcileAsync(postHog: self)
                    },
                    theRemoteConfig.onFeatureFlagsLoaded.subscribe { [weak self] _ in
                        guard let self else { return }
                        self.replayNetworkLifecycle.reconcileAsync(postHog: self)
                    },
                ]
            #endif

            optOutLock.withLock {
                // Skipped when the layer above the SDK keeps its own consent store: config.optOut is
                // the truth, and a value this SDK stored on an earlier launch must not outrank it.
                if config.persistOptOut {
                    let optOut = theStorage.getBool(forKey: .optOut)
                    config.optOut = optOut ?? config.optOut
                }
            }

            // Snapshot resource attributes once so post-setup mutations of
            // `config.logs.resourceAttributes` aren't honored — matches the
            // doc contract on `PostHogLogsConfig`.
            let logsResourceAttributes = PostHogLogsOTLP.buildResourceAttributes(config.logs)
            let logsEndpoint = QueueEndpoint<PostHogLogRecord>.logs(
                api: api,
                resourceAttributes: logsResourceAttributes
            )

            #if !os(watchOS)
                queue = PostHogQueue(config, theStorage, .batch(api: api), reachability)
                replayQueue = PostHogReplayQueue(config, theStorage, api, reachability)
                logsQueue = PostHogQueue(config, theStorage, logsEndpoint, reachability)
                aiQueue = PostHogQueue(config, theStorage, .ai(api: api), reachability)
            #else
                queue = PostHogQueue(config, theStorage, .batch(api: api))
                replayQueue = PostHogReplayQueue(config, theStorage, api)
                logsQueue = PostHogQueue(config, theStorage, logsEndpoint)
                aiQueue = PostHogQueue(config, theStorage, .ai(api: api))
            #endif

            queue?.start(disableReachabilityForTesting: config.disableReachabilityForTesting,
                         disableQueueTimerForTesting: config.disableQueueTimerForTesting)

            replayQueue?.start(disableReachabilityForTesting: config.disableReachabilityForTesting,
                               disableQueueTimerForTesting: config.disableQueueTimerForTesting)

            logsQueue?.start(disableReachabilityForTesting: config.disableReachabilityForTesting,
                             disableQueueTimerForTesting: config.disableQueueTimerForTesting)

            aiQueue?.start(disableReachabilityForTesting: config.disableReachabilityForTesting,
                           disableQueueTimerForTesting: config.disableQueueTimerForTesting)

            // Create session manager instance for this PostHogSDK instance
            sessionManager.setup(config: config)
            sessionManager.startSession()
            // Listen for session changes to update crash context
            sessionIdChangedToken = sessionManager.onSessionIdChanged.subscribe { [weak self] in
                self?.notifyContextDidChange()
            }

            logger = PostHogLogger(sdk: self)

            // Reconcile an identified bootstrap against an existing local identity BEFORE
            // installing integrations. The app-lifecycle integration can replay
            // didFinishLaunching synchronously on install and capture Application
            // Installed/Updated, so the identify() merge has to run first for those early
            // events to carry the bootstrapped identity. Runs inside setupLock (recursive, so
            // identify()'s own setupLock reads are safe re-entrancy), after enabled/queue/
            // remoteConfig are ready. A fresh install is already seeded in PostHogStorageManager;
            // this only reconciles an existing local identity.
            reconcileBootstrapIdentityIfNeeded()

            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                // Launched opted out: optIn() starts replay only when the config does
                startSessionRecordingOnOptIn = config.sessionReplay
                replayNetworkLifecycle.recordSetup(
                    remoteConfig: theRemoteConfig.getRemoteConfig(),
                    isOptOut: config.optOut,
                    isReplayActive: false
                ).deliver()
            #endif

            #if (os(iOS) || os(macOS) || os(tvOS)) && (!SWIFT_PACKAGE || CrashReporting)
                PostHogErrorTrackingAutoCaptureIntegration.removeUnusedKillData(self)
            #endif

            if !config.optOut {
                // don't install integrations if in opt-out state. They subscribe to lifecycle events after
                // sessionManager.setup above on purpose: subscribers fire in subscription order, and the
                // session manager has to see a foreground before Application Opened is captured.
                installIntegrations()

                createExceptionStepsBufferIfNeeded()

                // Notify the integrations of the initial event context and buffered steps for crash reporting.
                notifyContextDidChange()
                notifyExceptionStepsDidChange()
            }

            #if os(iOS) || os(macOS)
                // Releases a prewarm this setup turns out not to want — including while opted out,
                // where the integrations above were never installed and so could never release it.
                if !config.installsPushNotificationOpenIntegration {
                    DI.main.pushNotificationPublisher.discardPrewarmedNotificationResponseCapture()
                }
            #endif

            // Next-launch retry for a persisted, not-yet-delivered push subscription (no-ops while
            // offline or when the record was already delivered). While opted out it unregisters a
            // still-delivered record instead, covering `config.optOut = true` set before `setup()`.
            pushSubscriptionHandler?.retryIfNeeded()

            // After every flags listener (ours and the integrations') is subscribed, so the bootstrap
            // notification isn't lost when setup runs off the main thread.
            remoteConfig?.notifyBootstrappedFlagsIfSeeded()

            // Flush the queue when the app enters background to ensure
            // pending events are sent before the app is suspended
            if !config.disableFlushOnBackgroundForTesting {
                didEnterBackgroundToken = DI.main.appLifecyclePublisher.onDidEnterBackground.subscribe { [weak self] in
                    self?.flush()
                }
            }

            // A failed `/config` is requested again when the network comes back or the app comes to
            // the foreground, so a first launch that started offline still gets session replay.
            remoteConfigRetryTokens = [
                DI.main.appLifecyclePublisher.onDidBecomeActive.subscribe { [weak self] in
                    self?.remoteConfig?.reloadRemoteConfigIfNotLoaded()
                },
            ]
            #if !os(watchOS)
                if let token = reachability?.onReachable.subscribe({ [weak self] _ in
                    self?.remoteConfig?.reloadRemoteConfigIfNotLoaded()
                }) {
                    remoteConfigRetryTokens.append(token)
                }
            #endif

            DispatchQueue.main.async {
                NotificationCenter.default.post(name: PostHogSDK.didStartNotification, object: nil)
            }
        }
    }

    /// Browser-style reconciliation for an identified bootstrap (`isIdentifiedId == true`), matching
    /// posthog-js: upgrade a matching anonymous id to identified without re-linking, merge a differing
    /// anonymous user into the bootstrapped identity, or preserve a different already-identified user
    /// and warn. Identity is persisted even while opted out (only event emission is suppressed).
    private func reconcileBootstrapIdentityIfNeeded() {
        guard let bootstrap = config.bootstrap, bootstrap.isIdentifiedId,
              let bootstrapId = bootstrap.distinctId,
              !bootstrapId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let storageManager = config.storageManager
        else {
            return
        }

        if storageManager.getDistinctId() == bootstrapId {
            // Same id: only the identified state needs upgrading. No identify() and no $identify
            // event, since the distinct id is unchanged. Persists even while opted out.
            if !storageManager.isIdentified() {
                storageManager.setIdentified(true)
            }
            return
        }

        // Differing id.
        if storageManager.isIdentified() {
            hedgeLog("Bootstrap distinctId differs from an already-identified user. The existing " +
                "identity is preserved. Call reset() before reinitializing to switch users.")
        } else if isOptOutState() {
            // Opted out: identify() would return early without persisting, so write the identity
            // directly to survive a later opt-in. Keep identify()'s personProfiles == .never gate,
            // so opt-out never changes whether the bootstrap identity is written.
            if config.personProfiles != .never {
                storageManager.setDistinctId(bootstrapId)
                storageManager.setIdentified(true)
            }
        } else {
            // Existing anonymous user: merge it into the identified bootstrap ID via identify(),
            // which no-ops when personProfiles == .never. The fresh-install path
            // (PostHogStorageManager.applyBootstrapIdentityIfNeeded) instead seeds the identity
            // directly, so under .never a returning anonymous user drops the bootstrap identity while a
            // fresh install keeps it. That asymmetry is intentional posthog-js parity: the browser SDK
            // reconciles the same paths through a gated identify() vs an ungated register().
            identify(bootstrapId)
        }
    }

    /// Returns the current PostHog distinct ID.
    ///
    /// Before `identify(_:)`, this is the anonymous ID. After identify, this is the identified user's ID.
    ///
    /// - Returns: The current distinct ID, or an empty string when the SDK is not set up.
    @objc public func getDistinctId() -> String {
        getStorageManagerValue { $0.getDistinctId() }
    }

    /// Returns the anonymous ID generated for this install.
    ///
    /// - Returns: The anonymous ID, or an empty string when the SDK is not set up.
    @objc public func getAnonymousId() -> String {
        getStorageManagerValue { $0.getAnonymousId() }
    }

    /// Returns the stable device identifier used for device-level feature flag bucketing.
    ///
    /// This ID persists across `identify()` and `reset()` calls, only changing on a fresh
    /// app install, manual cache clearing, or OS-initiated storage cleanup.
    ///
    /// - Returns: The stable device ID, or an empty string when the SDK is not set up.
    @objc public func getDeviceId() -> String {
        getStorageManagerValue { $0.getDeviceId() }
    }

    private func getStorageManagerValue(_ value: (PostHogStorageManager) -> String) -> String {
        guard isEnabled(), let storageManager = config.storageManager else {
            return ""
        }

        return value(storageManager)
    }

    /// Returns the current session ID without rotating or creating a session.
    ///
    /// - Returns: The current session ID, or `nil` if no session is active or the SDK is not set up.
    @objc public func getSessionId() -> String? {
        if !isEnabled() {
            return nil
        }

        return sessionManager.getSessionId(readOnly: true)
    }

    /// Starts or resumes the current analytics session.
    @objc public func startSession() {
        performWhenEnabled {
            sessionManager.startSession()
        }
    }

    /// Ends the current analytics session.
    @objc public func endSession() {
        performWhenEnabled {
            sessionManager.endSession()
        }
    }

    private func performWhenEnabled(_ action: () -> Void) {
        guard isEnabled() else {
            return
        }

        action()
    }

    // DEEP LINKS

    /// Manually capture a deep link opened event.
    ///
    /// - Parameters:
    ///   - url: The URL that was opened.
    ///   - referrer: The referrer that triggered the deep link (optional).
    @objc private func captureDeepLink(url: URL?, referrer: String? = nil) {
        if !isEnabled() {
            return
        }

        guard let url else { return }

        let properties = PostHogDeepLinkHelper.buildDeepLinkProperties(url: url, referrer: referrer)

        capture("Deep Link Opened", properties: properties)
    }

    /// Captures a deep link opened event for a URL.
    ///
    /// - Parameter url: The URL that was opened.
    @objc public func captureDeepLink(url: URL) {
        captureDeepLink(url: url as URL?, referrer: nil)
    }

    #if os(iOS) || os(tvOS) || os(macOS)
        /// Capture deep link events from an array of URLs.
        ///
        /// Use this method with macOS `NSApplicationDelegate.application(_:open:)`.
        /// File URLs are automatically filtered out; every other URL in the array is captured.
        ///
        /// - Parameter urls: The URLs that were opened.
        @objc public func captureDeepLink(urls: [URL]) {
            for url in urls where !url.isFileURL {
                captureDeepLink(url: url)
            }
        }

        /// Capture a deep link from an NSUserActivity (universal links).
        ///
        /// Use this method with `application(_:continue:restorationHandler:)` in your
        /// app delegate, or with SwiftUI's `.onContinueUserActivity()` modifier.
        /// Only activities of type `NSUserActivityTypeBrowsingWeb` are processed.
        ///
        /// - Parameter userActivity: The user activity containing the universal link.
        @objc public func captureDeepLink(userActivity: NSUserActivity) {
            if userActivity.activityType == NSUserActivityTypeBrowsingWeb, let url = userActivity.webpageURL {
                captureDeepLink(url: url, referrer: userActivity.referrerURL?.absoluteString)
            }
        }
    #endif

    #if os(iOS) || os(tvOS)
        /// Capture a deep link with UIKit open URL options.
        ///
        /// Use this method with `application(_:open:options:)` in your UIApplicationDelegate.
        /// The source application is extracted as the referrer.
        ///
        /// - Parameters:
        ///   - url: The URL that was opened.
        ///   - options: The options dictionary from UIKit containing source application info.
        @objc public func captureDeepLink(url: URL, options: [UIApplication.OpenURLOptionsKey: Any]) {
            let referrer = options[.sourceApplication] as? String
            captureDeepLink(url: url, referrer: referrer)
        }

        /// Capture a deep link from UIKit scene-based URL contexts.
        ///
        /// Use this method with `scene(_:openURLContexts:)` in your UISceneDelegate.
        /// Only the first URL context is captured.
        ///
        /// - Parameter openURLContexts: The set of URL contexts from the scene delegate.
        @objc public func captureDeepLink(openURLContexts: Set<UIOpenURLContext>) {
            if let context = openURLContexts.first {
                captureDeepLink(url: context.url, referrer: context.options.sourceApplication)
            }
        }
    #endif

    // EVENT CAPTURE

    private func currentAppLanguage() -> String? {
        if let override = appLanguageLock.withLock({ appLanguageOverride }) {
            return override
        }
        return config.detectAppLanguage ? PostHogContext.detectedAppLanguage : nil
    }

    /// Whether a flag value counts as active, for `$active_feature_flags` and a log's flag keys:
    /// a `false` flag or an empty variant is inactive.
    private static func isActiveFlagValue(_ value: Any) -> Bool {
        (value as? Bool ?? true) && (value as? String) != ""
    }

    private func dynamicContext() -> [String: Any] {
        var properties: [String: Any] = [:]

        guard let flags = remoteConfig?.getFeatureFlags() as? [String: Any] else {
            return properties
        }

        var keys: [String] = []
        for (key, value) in flags {
            properties["$feature/\(key)"] = value

            if Self.isActiveFlagValue(value) {
                keys.append(key)
            }
        }

        if !keys.isEmpty {
            properties["$active_feature_flags"] = keys
        }

        return properties
    }

    private func hasPersonProcessing() -> Bool {
        !(
            config.personProfiles == .never ||
                (
                    config.personProfiles == .identifiedOnly &&
                        config.storageManager?.isIdentified() == false &&
                        config.storageManager?.isPersonProcessing() == false
                )
        )
    }

    /// The event's options over the wrapper-registered ones, plus `process_person_profile: false` when
    /// the SDK doesn't process person profiles for this event, unless an option or the legacy
    /// `$process_person_profile` property already says otherwise. Nothing is added otherwise: PostHog
    /// processes person profiles by default. `personProcessingPending` counts a person-processing
    /// change a wrapper build defers to its send. An identity `event` skips the registered
    /// `process_person_profile`.
    private func optionsForEvent(
        _ options: [String: Any]?,
        properties: [String: Any],
        event: String? = nil,
        personProcessingPending: Bool = false
    ) -> [String: Any]? {
        // Storage writes aren't atomic, so a read racing a registration could see a partial file.
        var registered = personPropsLock.withLock { getRegisteredOptions() }
        if let event, Self.identityEvents.contains(event) {
            registered.removeValue(forKey: "process_person_profile")
        }
        let merged = registered.isEmpty ? options : registered.merging(options ?? [:]) { _, event in event }
        guard !hasPersonProcessing(), !(personProcessingPending && config.personProfiles != .never) else { return merged }
        if !isNullValue(properties["$process_person_profile"]) {
            return merged
        }
        var options = merged ?? [:]
        if isNullValue(options["process_person_profile"]) {
            options["process_person_profile"] = false
        }
        return options
    }

    @discardableResult
    private func requirePersonProcessing(functionName: String = #function) -> Bool {
        if config.personProfiles == .never {
            hedgeLog("\(functionName) was called, but `personProfiles` is set to `never`. This call will be ignored.")
            return false
        }
        config.storageManager?.setPersonProcessing(true)
        return true
    }

    private static let replayDebugPropertiesInterval: TimeInterval = 30

    /// The app reads these from individual events (recording buttons, capture diagnostics), so
    /// they go on every event. The rest of the replay bundle is gated and throttled.
    /// Events that change a person or group. PostHog drops or ignores them when person processing is
    /// off, so a registered `process_person_profile` option or `$process_person_profile` property
    /// doesn't apply to them. A value set on the call still does.
    private static let identityEvents: Set<String> = [
        "$identify", "$create_alias", "$merge_dangerously", "$groupidentify", "$set", "$set_once",
    ]

    private static let requiredReplayDebugPropertyKeys: Set<String> = [
        "$recording_status",
        "$sdk_debug_replay_event_trigger_status",
        "$sdk_debug_replay_linked_flag_trigger_status",
        "$sdk_debug_replay_internal_buffer_length",
    ]

    private var lastReplayDebugPropertiesAt: Date?
    private var hasOutstandingReplayDebugClaim = false

    /// Internal marker on built properties, stripped in `buildEvent` and carried on the event instead.
    private static let replayDebugClaimMarkerKey = "$__replay_debug_claim"

    private static func isBlank(_ value: String) -> Bool {
        value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Whether the event is sure to update the person profile. The setting is read as it is sent: a
    /// non-null option wins over the legacy `$process_person_profile` property. Only a missing setting
    /// or a Boolean `true` counts, so a value PostHog might read as false never records a hash.
    private static func surelyProcessesPersonProfile(_ event: PostHogEvent) -> Bool {
        let option = event.options["process_person_profile"]
        let value = isNullValue(option) ? event.properties["$process_person_profile"] : option
        return isNullValue(value) || value as? Bool == true
    }

    /// Fills the SDK's own `$lib` and `$lib_version` as a pair, so another library's `$lib` never
    /// gets this SDK's version and a `$lib_version` without a `$lib` is replaced.
    private static func fillLibraryIdentity(_ props: inout [String: Any], sdkInfo: [String: Any]) {
        guard let sdkLib = sdkInfo["$lib"] as? String else { return }
        let lib = props["$lib"] as? String
        if lib.isNilOrEmpty {
            props["$lib"] = sdkLib
            props["$lib_version"] = sdkInfo["$lib_version"]
        } else if lib == sdkLib, (props["$lib_version"] as? String).isNilOrEmpty {
            props["$lib_version"] = sdkInfo["$lib_version"]
        }
    }

    private static func isReplayDebugEvent(_ event: String?) -> Bool {
        guard let event else { return false }
        return event.hasPrefix("$")
            && event != PostHogKnownUnsafeEditableEvent.featureFlagCalled.rawValue
            && event != PostHogKnownUnsafeEditableEvent.snapshot.rawValue
    }

    /// At most one claim is outstanding, so an event captured from inside `beforeSend` can't also
    /// carry the bundle. It never expires by age (a slow claimer already carries the bundle), so
    /// every path out of a claiming capture must commit or release it.
    /// The window starts when the claimer is accepted (`commitReplayDebugPropertiesWindow`), not
    /// here, so time spent in `beforeSend` doesn't shorten it. Wall clock rather than the event's
    /// timestamp, so a future-dated capture can't hold the window shut.
    private func claimReplayDebugPropertiesWindow() -> Bool {
        replayDebugPropertiesLock.withLock {
            if hasOutstandingReplayDebugClaim {
                return false
            }
            if let last = lastReplayDebugPropertiesAt,
               now().timeIntervalSince(last) < Self.replayDebugPropertiesInterval
            {
                return false
            }
            hasOutstandingReplayDebugClaim = true
            return true
        }
    }

    /// Only a stored event that carried the bundle starts the window; it starts at acceptance.
    private func commitReplayDebugPropertiesWindow() {
        replayDebugPropertiesLock.withLock {
            lastReplayDebugPropertiesAt = now()
            hasOutstandingReplayDebugClaim = false
        }
    }

    /// Frees the claim of an event that carried the bundle but was dropped, deduplicated, or not stored.
    private func releaseReplayDebugPropertiesClaim() {
        replayDebugPropertiesLock.withLock {
            hasOutstandingReplayDebugClaim = false
        }
    }

    /// The replay-off decision and the replay debug properties from one read. While replay is off,
    /// only `$recording_status` is returned.
    private func replayDebugSnapshot() -> (isReplayOff: Bool, properties: [String: Any]) {
        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            let snapshot = replayIntegration?.debugSnapshot() ?? (isReplayOff: true, properties: ["$recording_status": "disabled"])
        #else
            let snapshot: (isReplayOff: Bool, properties: [String: Any]) = (true, ["$recording_status": "disabled"])
        #endif
        var properties = snapshot.properties
        if !snapshot.isReplayOff, let sessionStart = sessionManager.sessionStartTimestampSnapshot {
            properties["$sdk_debug_session_start"] = Int64(sessionStart * 1000)
        }
        return (snapshot.isReplayOff, properties)
    }

    private func buildProperties(event: String?,
                                 distinctId: String,
                                 properties: [String: Any]?,
                                 userProperties: [String: Any]? = nil,
                                 userPropertiesSetOnce: [String: Any]? = nil,
                                 groups: [String: String]? = nil,
                                 appendSharedProps: Bool = true,
                                 timestamp: Date? = nil,
                                 // Snapshot callers pass true: resolving the session read-only keeps a
                                 // background crash-context refresh from rotating an idle session.
                                 readOnlySession: Bool = false,
                                 // Wrapper builds pass false and claim at send instead: the claim never expires, so it
                                 // can't wait on a wrapper round trip.
                                 claimReplayDebugBundle: Bool = true) -> [String: Any]
    {
        var props: [String: Any] = [:]

        #if os(iOS)
            // Before the session resolves below: a $screen that rotates the session must check its own screen.
            if event == PostHogKnownUnsafeEditableEvent.screen.rawValue, !readOnlySession,
               let name = properties?["$screen_name"] as? String, !Self.isBlank(name)
            {
                remoteConfig?.rememberSessionRecordingScreen(name)
            }
        #endif

        // Resolve the session before any $sdk_debug_* snapshot below: getSessionId(at:) can rotate
        // here, so the debug keys must describe the session this event lands in (mirrors posthog-js).
        // A caller-supplied $session_id wins so replay snapshots never land in the wrong session.
        let eventTime = timestamp ?? now()
        let propSessionId = (properties?["$session_id"] as? String).flatMap { Self.isBlank($0) ? nil : $0 }
        let sessionId: String? = propSessionId.isNilOrEmpty
            ? sessionManager.getSessionId(at: eventTime, readOnly: readOnlySession)
            : propSessionId

        if appendSharedProps {
            let staticCtx = context?.staticContext()
            let dynamicCtx = context?.dynamicContext()
            let localDynamicCtx = dynamicContext()

            if staticCtx != nil {
                props = props.merging(staticCtx ?? [:]) { current, _ in current }
            }
            if dynamicCtx != nil {
                props = props.merging(dynamicCtx ?? [:]) { current, _ in current }
            }
            props = props.merging(localDynamicCtx) { current, _ in current }
            if let appLanguage = currentAppLanguage() {
                props["$app_language"] = appLanguage
            }

            // Only stamp if the caller didn't supply a non-empty value. Whitespace-only
            // caller values are treated as absent (almost always accidental).
            let trimmedCallerScreenName = (properties?["$screen_name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let name = lastScreenName, !name.isEmpty, trimmedCallerScreenName.isNilOrEmpty {
                props["$screen_name"] = name
            }
        }

        if let sessionId {
            if propSessionId.isNilOrEmpty {
                props["$session_id"] = sessionId
            }
            // only Session replay requires $window_id, so we set as the same as $session_id.
            // the backend might fallback to $session_id if $window_id is not present next.
            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                if !appendSharedProps, isSessionReplayActive() {
                    props["$window_id"] = sessionId
                }
            #endif
        }

        // only Session Replay needs distinct_id also in the props
        // remove after https://github.com/PostHog/posthog/issues/23275 gets merged
        let propDistinctId = properties?["distinct_id"] as? String
        if !appendSharedProps, propDistinctId.map(Self.isBlank) ?? true {
            props["distinct_id"] = distinctId
        }

        // Values the SDK sets itself. Registered super properties and then the caller's properties
        // override them below, and `beforeSend` has the final say.
        if appendSharedProps {
            if let isIdentified = config.storageManager?.isIdentified() {
                props["$is_identified"] = isIdentified
            }

            if config.disableGeoIp {
                props["$geoip_disable"] = true
            }

            let (isReplayOff, replayDebugProperties) = replayDebugSnapshot()
            // Read-only builds are the crash-context snapshot, refreshed on every status transition.
            // An event while replay is off carries no bundle, so it leaves the window for the next one.
            let claimedReplayDebugWindow = claimReplayDebugBundle && !readOnlySession && !isReplayOff && Self.isReplayDebugEvent(event)
                && claimReplayDebugPropertiesWindow()
            if readOnlySession || claimedReplayDebugWindow {
                props.merge(replayDebugProperties) { _, new in new }
                if claimedReplayDebugWindow {
                    props[Self.replayDebugClaimMarkerKey] = true
                }
            } else {
                for key in Self.requiredReplayDebugPropertyKeys {
                    if let value = replayDebugProperties[key] {
                        props[key] = value
                    }
                }
            }
            // nil below flushAt, so a healthy queue never reports a backlog.
            props["$sdk_debug_pending_queue_size"] = queue?.backedUpDepth
        }

        // Registered super properties win over everything the SDK set above.
        if appendSharedProps {
            props.merge(getRegisteredProperties()) { _, new in new }
            if let event, Self.identityEvents.contains(event) {
                props.removeValue(forKey: "$process_person_profile")
            }

            // Per-call values, and groups set with `group()`, win over registered ones.
            if userProperties != nil {
                props["$set"] = (userProperties ?? [:])
            }
            if userPropertiesSetOnce != nil {
                props["$set_once"] = (userPropertiesSetOnce ?? [:])
            }
            var mergedGroups: [String: String] = [:]
            groupsLock.withLock {
                mergedGroups = getGroups()
            }
            mergedGroups.merge(groups ?? [:]) { _, new in new }
            if !mergedGroups.isEmpty {
                props["$groups"] = mergedGroups
            }
        }

        // Caller-supplied properties win over registered super properties and SDK-set values.
        // A blank caller value for a key the SDK filled in above is treated as absent.
        var callerProps = properties ?? [:]
        for key in ["$screen_name", "distinct_id"] where props[key] != nil {
            if let value = callerProps[key] as? String, !Self.isBlank(value) {
                continue
            }
            callerProps.removeValue(forKey: key)
        }
        // A null caller $session_id counts as unset, so the SDK session fills it.
        if callerProps["$session_id"] is NSNull {
            callerProps.removeValue(forKey: "$session_id")
        }
        // A caller-supplied $groups adds to the registered and per-call groups instead of replacing them.
        if let callerGroups = callerProps["$groups"] as? [String: Any], let currentGroups = props["$groups"] as? [String: Any] {
            callerProps["$groups"] = currentGroups.merging(callerGroups) { _, new in new }.merging((groups ?? [:]) as [String: Any]) { _, new in new }
        }
        // A typed per-call value wins key by key over the same map in the caller's properties.
        for (key, typed) in [("$set", userProperties), ("$set_once", userPropertiesSetOnce)] where appendSharedProps {
            if let typed, let callerMap = callerProps[key] as? [String: Any] {
                callerProps[key] = callerMap.merging(typed) { _, new in new }
            }
        }
        props.merge(callerProps) { _, new in new }

        // The SDK's own library identity fills last, after every caller layer.
        if let sdkInfo = context?.sdkInfo() {
            Self.fillLibraryIdentity(&props, sdkInfo: sdkInfo)
        }

        return props
    }

    /// Trigger an immediate flush of every queue — events, AI events,
    /// session-replay snapshots, and structured logs.
    @objc public func flush() {
        if !isEnabled() {
            return
        }

        queue?.flush()
        replayQueue?.flush()
        logsQueue?.flush()
        aiQueue?.flush()
        pushSubscriptionHandler?.retryIfNeeded()
    }

    /// Sends queued analytics events for a process that is about to exit, and blocks until the
    /// requests finish or `timeout` passes.
    ///
    /// For wrappers that capture a fatal `$exception` right before the app is terminated, such as
    /// React Native's fatal JS errors. Without the wait, the app can exit after the server received
    /// the event but before it left the disk queue, so the next launch sends it again. posthog-android
    /// sends a fatal `$exception` synchronously the same way.
    ///
    /// It flushes only when the queue holds `flushAt` events or a flush is already running, then sends
    /// until every event queued before the call has been sent. It ignores a retry backoff (not a
    /// missing connection) and stops early if a request fails. Don't call it on the main thread.
    ///
    /// SPI, not public API: no stability guarantees.
    ///
    /// ```swift
    /// @_spi(PostHogInternal) import PostHog
    ///
    /// PostHogSDK.shared.capture("$exception", properties: ["$exception_level": "fatal"])
    /// PostHogSDK.shared.flushBeforeExit(timeout: 1.5)
    /// ```
    ///
    /// - Parameter timeout: The longest the call blocks, in seconds.
    /// - Returns: `false` if `timeout` passed before the flush finished, otherwise `true`.
    @_spi(PostHogInternal) @discardableResult
    public func flushBeforeExit(timeout: TimeInterval) -> Bool {
        if !isEnabled() {
            return true
        }
        return queue?.flushIfOverThresholdBeforeExit(timeout: timeout) ?? true
    }

    func surveyEventDistinctId(generation: String?) -> String? {
        guard let storage else { return nil }
        let snapshot = storage.withSurveyState { currentGeneration -> (epoch: String, distinctId: String?)? in
            guard generation == nil || generation == currentGeneration,
                  storage.isSurveyGenerationCurrent(currentGeneration) else { return nil }
            if surveyIdentityGeneration != currentGeneration {
                config.storageManager?.reset()
                surveyIdentityGeneration = currentGeneration
            }
            return (currentGeneration, storage.getString(forKey: .distinctId) ?? storage.getString(forKey: .anonymousId))
        }
        guard let snapshot else { return nil }
        if let distinctId = snapshot.distinctId { return distinctId }
        // Identity generation may call user code, so it cannot hold the shared file lock.
        _ = getDistinctId()
        return storage.withSurveyState { currentGeneration in
            guard currentGeneration == snapshot.epoch else { return nil }
            return storage.getString(forKey: .distinctId) ?? storage.getString(forKey: .anonymousId)
        }
    }

    /// Resets local identity, super properties, feature flag cache, and session state.
    ///
    /// Call this when a user logs out. The next captured event will use a new anonymous identity
    /// unless `PostHogConfig.reuseAnonymousId` is enabled. If a push token is registered, it is
    /// unregistered for the logged-out identity and re-registered under the new anonymous id.
    @objc public func reset() {
        if !isEnabled() {
            return
        }

        // Snapshot the push token + old identity BEFORE storage is cleared, so it can be unregistered
        // for the logged-out user and re-registered under the new anonymous id (decision 5/6).
        let pushResetContext: (oldDistinctId: String, deviceToken: String, appId: String)?
        if let record = pushSubscriptionHandler?.recordForReset() {
            pushResetContext = (getDistinctId(), record.deviceToken, record.appId)
        } else {
            pushResetContext = nil
        }

        #if (os(iOS) || TESTING) && (!SWIFT_PACKAGE || Surveys)
            let surveyIntegrations = setupLock.withLock { installedIntegrations.compactMap { $0 as? PostHogSurveyIntegration } }
            surveyIntegrations.forEach { $0.beginSurveyReset() }
        #endif
        // storage also removes all feature flags
        if let storage {
            storage.withSurveyState { _ in
                storage.reset(keepAnonymousId: config.reuseAnonymousId)
                config.storageManager?.reset(keepAnonymousId: config.reuseAnonymousId)
            }
        }
        #if (os(iOS) || TESTING) && (!SWIFT_PACKAGE || Surveys)
            // A survey still waiting out its popup delay belongs to the previous user.
            surveyIntegrations.forEach { $0.cancelPendingSurvey() }
        #endif
        flagCallReportedLock.withLock {
            flagCallReported.removeAll()
        }
        wrapperSendLock.withLock { wrapperResetGeneration += 1 }
        sessionManager.reset()

        // Clear all in-memory caches (feature flags, session replay state, etc.)
        remoteConfig?.clear()
        #if (os(iOS) || TESTING) && (!SWIFT_PACKAGE || Surveys)
            surveyIntegrations.forEach { $0.endSurveyReset() }
        #endif
        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            replayNetworkLifecycle.onReset(postHog: self)
            // The new session was checked against the screen before clear() dropped the trigger group activation.
            replayIntegration?.recheckTriggerGroupsScreen()
        #endif
        featureFlagsListenersLock.withLock { lastFeatureFlagsLoaded = nil }

        lastScreenLock.withLock { _lastScreenName = nil }

        // reload flags as anon user
        remoteConfig?.reloadFeatureFlags()

        // Notify integrations of context change (e.g., for crash reporting)
        notifyContextDidChange()

        if let ctx = pushResetContext {
            // Only unregister the old identity when it actually changed. When reset() keeps the same id
            // (reuseAnonymousId on an anonymous user), the DELETE would unregister the very id we
            // re-register under — and race the re-register on the same person.
            if ctx.oldDistinctId != getDistinctId() {
                pushSubscriptionHandler?.unregister(distinctId: ctx.oldDistinctId, deviceToken: ctx.deviceToken, appId: ctx.appId)
            }
            pushSubscriptionHandler?.reregisterAfterReset(deviceToken: ctx.deviceToken, appId: ctx.appId)
        }
    }

    private func getGroups() -> [String: String] {
        guard let groups = storage?.getDictionary(forKey: .groups) as? [String: String] else {
            return [:]
        }
        return groups
    }

    private func getRegisteredProperties() -> [String: Any] {
        guard let props = storage?.getDictionary(forKey: .registerProperties) as? [String: Any] else {
            return [:]
        }
        return props
    }

    // register is a reserved word in ObjC
    /// Registers super properties that are included with every subsequent event.
    ///
    /// New values overwrite existing values for the same keys and persist across app restarts
    /// until removed with `unregister(_:)` or cleared by `reset()`.
    ///
    /// A registered `$process_person_profile` isn't sent with `$identify`, `$create_alias`,
    /// `$merge_dangerously`, `$groupidentify`, `$set` or `$set_once`, so it can't stop those
    /// events from updating persons and groups. A value passed on the call still applies.
    ///
    /// - Parameter properties: Event properties to persist and attach to future captures.
    @objc(registerProperties:)
    public func register(_ properties: [String: Any]) {
        if !isEnabled() {
            return
        }

        let sanitizedProps = sanitizeDictionary(properties)
        if sanitizedProps == nil {
            return
        }

        personPropsLock.withLock {
            let props = getRegisteredProperties()
            let mergedProps = props.merging(sanitizedProps!) { _, new in new }
            storage?.setDictionary(forKey: .registerProperties, contents: mergedProps)
        }

        // Notify integrations of context change (e.g., for crash reporting)
        notifyContextDidChange()
    }

    /// Removes a previously registered super property.
    ///
    /// - Parameter key: The property key to stop attaching to future events.
    @objc(unregisterProperties:)
    public func unregister(_ key: String) {
        if !isEnabled() {
            return
        }

        personPropsLock.withLock {
            var props = getRegisteredProperties()
            props.removeValue(forKey: key)
            storage?.setDictionary(forKey: .registerProperties, contents: props)
        }

        // Notify integrations of context change (e.g., for crash reporting)
        notifyContextDidChange()
    }

    private func getRegisteredOptions() -> [String: Any] {
        storage?.getDictionary(forKey: .registerOptions) as? [String: Any] ?? [:]
    }

    /// For wrapper SDKs only (such as posthog-flutter); not for app code.
    ///
    /// Registers capture options sent with every later event, under each event's own options. New values
    /// overwrite existing ones for the same keys and persist across app restarts until removed with
    /// `unregisterOptionsForWrapper(_:)` or cleared by `reset()`. A registered `process_person_profile`
    /// isn't sent with identity events, as described on `register(_:)`.
    @_spi(PostHogInternal) @objc(registerOptionsForWrapper:) public func registerOptionsForWrapper(_ options: [String: Any]) {
        if !isEnabled() {
            return
        }

        guard let sanitizedOptions = sanitizeDictionary(options) else {
            return
        }

        personPropsLock.withLock {
            let merged = getRegisteredOptions().merging(sanitizedOptions) { _, new in new }
            storage?.setDictionary(forKey: .registerOptions, contents: merged)
        }

        // Crash events are sent with the options saved in the crash context.
        notifyContextDidChange()
    }

    /// For wrapper SDKs only (such as posthog-flutter); not for app code.
    ///
    /// Removes an option registered with `registerOptionsForWrapper(_:)`.
    @_spi(PostHogInternal) @objc(unregisterOptionsForWrapper:) public func unregisterOptionsForWrapper(_ key: String) {
        if !isEnabled() {
            return
        }

        personPropsLock.withLock {
            var options = getRegisteredOptions()
            options.removeValue(forKey: key)
            storage?.setDictionary(forKey: .registerOptions, contents: options)
        }

        notifyContextDidChange()
    }

    /// Sets the `$app_language` property: the language your app displays, sent with every event.
    ///
    /// Call it at startup and whenever the language changes, because the value is kept in memory only.
    /// It overrides the language the SDK detects, and survives `reset()` but not `close()`.
    ///
    /// By default the SDK sends the localization your app bundle resolved, from
    /// `Bundle.main.preferredLocalizations`. Use this if you translate your app some other way, such as
    /// with an in-app language setting. Compare `$locale`, which is the device's preferred language.
    ///
    /// ```swift
    /// PostHogSDK.shared.setAppLanguage("de")
    /// ```
    ///
    /// - Parameter language: A BCP 47 language tag, such as `de` or `pt-BR`. Pass `nil` to go back to
    ///   the detected language.
    @objc(setAppLanguage:)
    public func setAppLanguage(_ language: String?) {
        let normalized = language?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "_", with: "-")
        appLanguageLock.withLock {
            appLanguageOverride = normalized.isNilOrEmpty ? nil : normalized
        }

        notifyContextDidChange()
    }

    /// Identifies the current user with a stable distinct ID.
    ///
    /// By default, the first successful identify call links prior anonymous events to the provided ID.
    /// If `PostHogConfig.reuseAnonymousId` is `true`, prior anonymous events are not linked.
    /// Empty IDs and configurations with `personProfiles == .never` are ignored.
    /// While opted out, the distinct ID and feature flags still update, but no event is captured.
    ///
    /// - Parameter distinctId: Stable user identifier from your application.
    @objc public func identify(_ distinctId: String) {
        identify(distinctId, userProperties: nil, userPropertiesSetOnce: nil)
    }

    /// Identifies the current user and sets person properties.
    ///
    /// - Parameters:
    ///   - distinctId: Stable user identifier from your application.
    ///   - userProperties: Properties to set on the person profile. Existing values are overwritten.
    @objc(identifyWithDistinctId:userProperties:)
    public func identify(_ distinctId: String,
                         userProperties: [String: Any]? = nil)
    {
        identify(distinctId, userProperties: userProperties, userPropertiesSetOnce: nil)
    }

    /// Identifies the current user and sets person properties.
    ///
    /// - Parameters:
    ///   - distinctId: Stable user identifier from your application.
    ///   - userProperties: Properties to set on the person profile. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Properties to set only if they do not already exist.
    ///   - options: Optional settings that tell PostHog how to process the `$identify` or `$set` event it sends,
    ///     sent apart from its properties. Known keys are `process_person_profile` (`Bool`),
    ///     `cookieless_mode` (`Bool`), `disable_skew_correction` (`Bool`) and `product_tour_id`
    ///     (`String`), as described on
    ///     `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`.
    ///     An option wins over its legacy `$process_person_profile`, `$cookieless_mode`,
    ///     `$ignore_sent_at` or `$product_tour_id` property. `beforeSend` can change them through
    ///     `PostHogEvent.options`.
    @objc(identifyWithDistinctId:userProperties:userPropertiesSetOnce:options:)
    public func identify(_ distinctId: String,
                         userProperties: [String: Any]? = nil,
                         userPropertiesSetOnce: [String: Any]? = nil,
                         options: [String: Any]? = nil)
    {
        if !isEnabled() {
            return
        }

        if Self.isBlank(distinctId) {
            hedgeLog("identify call not allowed, distinctId is empty or whitespace-only.")
            return
        }

        if !requirePersonProcessing() {
            return
        }

        guard let queue, let storageManager = config.storageManager else {
            return
        }
        let oldDistinctId = getDistinctId()

        var isIdentified = false
        var hasDifferentDistinctId = false
        var shouldTransitionToIdentified = false

        // Read isIdentified, decide the transition, and persist it atomically so two
        // concurrent identify() calls on an anonymous user can't both see isIdentified
        // == false and each emit a person-processed event for the same transition.
        // Read before taking identifyLock: `config`'s getter takes setupLock, and setup() holds
        // setupLock while reaching identify(), so reading it inside would invert the two.
        let reuseAnonymousId = config.reuseAnonymousId
        identifyLock.withLock {
            isIdentified = storageManager.isIdentified()
            hasDifferentDistinctId = distinctId != oldDistinctId
            shouldTransitionToIdentified = !hasDifferentDistinctId && !isIdentified

            if hasDifferentDistinctId, !isIdentified {
                if !reuseAnonymousId {
                    // We keep the AnonymousId to be used by flags calls and identify to link the previousId
                    storageManager.setAnonymousId(oldDistinctId)
                }
                storageManager.setDistinctId(distinctId)
                storageManager.setIdentified(true)
            } else if shouldTransitionToIdentified {
                storageManager.setIdentified(true)
            }
        }

        if hasDifferentDistinctId, !isIdentified {
            // Opt-out gates capture only: identity and flags still follow the new distinct id.
            if !isOptOutState() {
                var props: [String: Any] = ["distinct_id": distinctId]

                if !config.reuseAnonymousId {
                    props["$anon_distinct_id"] = oldDistinctId
                }

                let eventName = PostHogKnownUnsafeEditableEvent.identify.rawValue
                let properties = buildProperties(
                    event: eventName,
                    distinctId: distinctId,
                    properties: props,
                    userProperties: sanitizeDictionary(userProperties),
                    userPropertiesSetOnce: sanitizeDictionary(userPropertiesSetOnce)
                )

                guard let event = buildEvent(
                    event: eventName,
                    distinctId: distinctId,
                    properties: properties,
                    options: optionsForEvent(sanitizeDictionary(options), properties: properties, event: eventName)
                ) else {
                    return
                }

                queueEvent(event, queue: queue)
            }

            // Automatically set person properties for feature flags during identify() call
            setPersonPropertiesForFlagsIfNeeded(userProperties, userPropertiesSetOnce: userPropertiesSetOnce)

            remoteConfig?.reloadFeatureFlags()

            // Notify integrations of context change (e.g., for crash reporting)
            notifyContextDidChange()

            // we need to make sure the user props update is for the same user
            // otherwise they have to reset and identify again
        } else if shouldTransitionToIdentified {
            // Matching id while still anonymous (e.g. a non-identified bootstrap seeded the same
            // id): upgrade to identified and emit one person-processed $set — there is no
            // anonymous id to merge, so no $identify (matches posthog-js).
            // setIdentified(true) already performed above under identifyLock.

            setPersonPropertiesForFlagsIfNeeded(userProperties, userPropertiesSetOnce: userPropertiesSetOnce)

            capture(PostHogKnownUnsafeEditableEvent.set.rawValue,
                    distinctId: distinctId,
                    userProperties: userProperties,
                    userPropertiesSetOnce: userPropertiesSetOnce,
                    options: options)

            // The identified state itself is not part of the flags request; reload only when the
            // caller supplied properties that can affect flag evaluation.
            if !(userProperties?.isEmpty ?? true) || !(userPropertiesSetOnce?.isEmpty ?? true) {
                remoteConfig?.reloadFeatureFlags()
            }

            notifyContextDidChange()
        } else if !hasDifferentDistinctId, !(userProperties?.isEmpty ?? true) || !(userPropertiesSetOnce?.isEmpty ?? true) {
            captureInternal(PostHogKnownUnsafeEditableEvent.set.rawValue,
                            distinctId: distinctId,
                            userProperties: userProperties,
                            userPropertiesSetOnce: userPropertiesSetOnce,
                            options: options,
                            deduplicatePersonProperties: true)

            // Automatically set person properties for feature flags during user property updates
            setPersonPropertiesForFlagsIfNeeded(userProperties, userPropertiesSetOnce: userPropertiesSetOnce)

            // Note we don't reload flags on property changes as these get processed async

        } else {
            hedgeLog("already identified with id: \(oldDistinctId)")
        }
    }

    // A separate Swift name keeps this out of Swift overload resolution.

    /// Identifies the current user and sets person properties from Objective-C.
    ///
    /// - Parameters:
    ///   - distinctId: Stable user identifier from your application.
    ///   - userProperties: Properties to set on the person profile. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Properties to set only if they do not already exist.
    @available(swift, obsoleted: 1.0, message: "Use identify(_:userProperties:userPropertiesSetOnce:options:) instead")
    @objc(identifyWithDistinctId:userProperties:userPropertiesSetOnce:)
    public func identifyObjC(_ distinctId: String,
                             userProperties: [String: Any]?,
                             userPropertiesSetOnce: [String: Any]?)
    {
        identify(distinctId, userProperties: userProperties, userPropertiesSetOnce: userPropertiesSetOnce, options: nil)
    }

    /// Sets properties on the person profile associated with the current distinct_id.
    ///
    /// Updates user properties that are stored with the person profile in PostHog.
    /// If `personProfiles` is set to `never`, this call will be ignored.
    ///
    /// This method sends a `$set` event to PostHog.
    ///
    /// - Parameters:
    ///   - userPropertiesToSet: Properties to store about the user. These will overwrite existing values.
    @objc(setPersonPropertiesWithUserPropertiesToSet:)
    public func setPersonProperties(
        userPropertiesToSet: [String: Any]?
    ) {
        setPersonProperties(userPropertiesToSet: userPropertiesToSet, userPropertiesToSetOnce: nil)
    }

    /// Sets properties on the person profile associated with the current distinct_id.
    ///
    /// Updates user properties that are stored with the person profile in PostHog.
    /// If `personProfiles` is set to `never`, this call will be ignored.
    ///
    /// This method sends a `$set` event to PostHog.
    ///
    /// - Parameters:
    ///   - userPropertiesToSet: Properties to store about the user. These will overwrite existing values.
    ///   - userPropertiesToSetOnce: Properties to store about the user only if not previously set.
    ///     Note: For feature flag evaluations, if the same key is present in both parameters,
    ///     the value from userPropertiesToSet will take precedence.
    ///   - options: Optional settings that tell PostHog how to process the `$set` event,
    ///     sent apart from its properties. Known keys are `process_person_profile` (`Bool`),
    ///     `cookieless_mode` (`Bool`), `disable_skew_correction` (`Bool`) and `product_tour_id`
    ///     (`String`), as described on
    ///     `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`.
    ///     An option wins over its legacy `$process_person_profile`, `$cookieless_mode`,
    ///     `$ignore_sent_at` or `$product_tour_id` property. `beforeSend` can change them through
    ///     `PostHogEvent.options`.
    @objc(setPersonPropertiesWithUserPropertiesToSet:userPropertiesToSetOnce:options:)
    public func setPersonProperties(
        userPropertiesToSet: [String: Any]?,
        userPropertiesToSetOnce: [String: Any]? = nil,
        options: [String: Any]? = nil
    ) {
        if !isEnabled() {
            return
        }

        if userPropertiesToSet?.isEmpty ?? true, userPropertiesToSetOnce?.isEmpty ?? true {
            return
        }

        if !requirePersonProcessing() {
            return
        }

        let currentDistinctId = getDistinctId()

        // Update person properties for flags (setOnce properties are applied first, then set properties override)
        var allProperties: [String: Any] = [:]
        if let userPropertiesToSetOnce {
            allProperties.merge(userPropertiesToSetOnce) { _, new in new }
        }
        if let userPropertiesToSet {
            allProperties.merge(userPropertiesToSet) { _, new in new }
        }
        if !allProperties.isEmpty {
            setPersonPropertiesForFlags(allProperties, reloadFeatureFlags: false)
        }

        // Send the $set event
        captureInternal(
            PostHogKnownUnsafeEditableEvent.set.rawValue,
            distinctId: currentDistinctId,
            userProperties: userPropertiesToSet,
            userPropertiesSetOnce: userPropertiesToSetOnce,
            options: options,
            deduplicatePersonProperties: true
        )
    }

    // A separate Swift name keeps this out of Swift overload resolution.

    /// Sets properties on the person profile associated with the current distinct_id from Objective-C.
    ///
    /// This method sends a `$set` event to PostHog.
    ///
    /// - Parameters:
    ///   - userPropertiesToSet: Properties to store about the user. These will overwrite existing values.
    ///   - userPropertiesToSetOnce: Properties to store about the user only if not previously set.
    @available(swift, obsoleted: 1.0, message: "Use setPersonProperties(userPropertiesToSet:userPropertiesToSetOnce:options:) instead")
    @objc(setPersonPropertiesWithUserPropertiesToSet:userPropertiesToSetOnce:)
    public func setPersonPropertiesObjC(
        userPropertiesToSet: [String: Any]?,
        userPropertiesToSetOnce: [String: Any]?
    ) {
        setPersonProperties(userPropertiesToSet: userPropertiesToSet, userPropertiesToSetOnce: userPropertiesToSetOnce, options: nil)
    }

    /// Computes a hash for deduplicating person properties calls.
    private func getPersonPropertiesHash(
        distinctId: String,
        userPropertiesToSet: [String: Any]?,
        userPropertiesToSetOnce: [String: Any]?
    ) -> String {
        var hashData: [String: Any] = ["distinct_id": distinctId]

        // Sanitize each dictionary on its own, the same way `capture` does. `sanitizeDictionary`
        // only converts Date/URL at the top level, so a raw dictionary nested under `hashData`
        // would be dropped whole and unrelated property sets would share one hash.
        if let userPropertiesToSet = sanitizeDictionary(userPropertiesToSet) {
            hashData["userPropertiesToSet"] = userPropertiesToSet
        }
        if let userPropertiesToSetOnce = sanitizeDictionary(userPropertiesToSetOnce) {
            hashData["userPropertiesToSetOnce"] = userPropertiesToSetOnce
        }

        // .sortedKeys option handles recursive key sorting for deterministic hashing
        if let jsonData = toJSONData(hashData, options: [.sortedKeys]),
           let jsonString = String(data: jsonData, encoding: .utf8)
        {
            return jsonString
        }

        // fallback
        return hashData.description
    }

    private func isOptOutState() -> Bool {
        if config.optOut {
            hedgeLog("PostHog is in OptOut state.")
            return true
        }
        return false
    }

    /// Best-effort connectivity check for deferring push registration while offline.
    /// Defaults to `true` when reachability isn't available (watchOS or disabled for testing).
    private func isNetworkReachable() -> Bool {
        #if !os(watchOS)
            if config.disableReachabilityForTesting {
                return true
            }
            guard let reachability else { return true }
            return reachability.connection != .unavailable
        #else
            return true
        #endif
    }

    private func setPersonPropertiesForFlagsIfNeeded(
        _ userProperties: [String: Any]?,
        userPropertiesSetOnce: [String: Any]? = nil
    ) {
        let sanitizedUserProperties = sanitizeDictionary(userProperties) ?? [:]
        let sanitizedUserPropertiesSetOnce = sanitizeDictionary(userPropertiesSetOnce) ?? [:]

        // Combine both types of properties for feature flag evaluation
        let allProperties = sanitizedUserProperties.merging(sanitizedUserPropertiesSetOnce) { current, _ in current }

        guard !allProperties.isEmpty else {
            return
        }

        remoteConfig?.setPersonPropertiesForFlags(allProperties)
    }

    private func setGroupPropertiesForFlagsIfNeeded(
        type: String,
        groupProperties: [String: Any]?
    ) {
        let sanitizedGroupProperties = sanitizeDictionary(groupProperties) ?? [:]

        guard !sanitizedGroupProperties.isEmpty else {
            return
        }

        remoteConfig?.setGroupPropertiesForFlags(type, properties: sanitizedGroupProperties)
    }

    /// Returns fresh default device and app properties for feature flag evaluation.
    /// This ensures feature flags can use current properties like $app_version, $os_version, etc.
    /// These properties are computed fresh each time they're needed.
    private func getDefaultPersonProperties() -> [String: Any] {
        guard config.setDefaultPersonProperties else { return [:] }
        guard isEnabled() else { return [:] }

        return context?.personPropertiesContext() ?? [:]
    }

    /// Captures a custom event for the current user.
    ///
    /// - Parameter event: Event name to capture.
    @objc public func capture(_ event: String) {
        capture(event, distinctId: nil, properties: nil, userProperties: nil, userPropertiesSetOnce: nil, groups: nil)
    }

    /// Captures a custom event with event properties.
    ///
    /// - Parameters:
    ///   - event: Event name to capture.
    ///   - properties: Event properties attached only to this event.
    @objc(captureWithEvent:properties:)
    public func capture(_ event: String,
                        properties: [String: Any]? = nil)
    {
        capture(event, distinctId: nil, properties: properties, userProperties: nil, userPropertiesSetOnce: nil, groups: nil)
    }

    /// Captures a custom event and updates person properties.
    ///
    /// - Parameters:
    ///   - event: Event name to capture.
    ///   - properties: Event properties attached only to this event.
    ///   - userProperties: Person properties to set. Existing values are overwritten.
    @objc(captureWithEvent:properties:userProperties:)
    public func capture(_ event: String,
                        properties: [String: Any]? = nil,
                        userProperties: [String: Any]? = nil)
    {
        capture(event, distinctId: nil, properties: properties, userProperties: userProperties, userPropertiesSetOnce: nil, groups: nil)
    }

    /// Captures a custom event and updates person properties.
    ///
    /// - Parameters:
    ///   - event: Event name to capture.
    ///   - properties: Event properties attached only to this event.
    ///   - userProperties: Person properties to set. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Person properties to set only if they do not already exist.
    @objc(captureWithEvent:properties:userProperties:userPropertiesSetOnce:)
    public func capture(_ event: String,
                        properties: [String: Any]? = nil,
                        userProperties: [String: Any]? = nil,
                        userPropertiesSetOnce: [String: Any]? = nil)
    {
        capture(event, distinctId: nil, properties: properties, userProperties: userProperties, userPropertiesSetOnce: userPropertiesSetOnce, groups: nil)
    }

    /// Captures a custom event with group context.
    ///
    /// - Parameters:
    ///   - event: Event name to capture.
    ///   - properties: Event properties attached only to this event.
    ///   - userProperties: Person properties to set. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Person properties to set only if they do not already exist.
    ///   - groups: Group type/key pairs to attach to this event.
    @objc(captureWithEvent:properties:userProperties:userPropertiesSetOnce:groups:)
    public func capture(_ event: String,
                        properties: [String: Any]? = nil,
                        userProperties: [String: Any]? = nil,
                        userPropertiesSetOnce: [String: Any]? = nil,
                        groups: [String: String]? = nil)
    {
        capture(event, distinctId: nil, properties: properties, userProperties: userProperties, userPropertiesSetOnce: userPropertiesSetOnce, groups: groups)
    }

    /// Captures a custom event for an explicit distinct ID.
    ///
    /// - Parameters:
    ///   - event: Event name to capture.
    ///   - distinctId: Optional distinct ID override. Defaults to the current SDK distinct ID when nil, empty or whitespace-only.
    ///   - properties: Event properties attached only to this event.
    ///   - userProperties: Person properties to set. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Person properties to set only if they do not already exist.
    ///   - groups: Group type/key pairs to attach to this event.
    @objc(captureWithEvent:distinctId:properties:userProperties:userPropertiesSetOnce:groups:)
    public func capture(_ event: String,
                        distinctId: String? = nil,
                        properties: [String: Any]? = nil,
                        userProperties: [String: Any]? = nil,
                        userPropertiesSetOnce: [String: Any]? = nil,
                        groups: [String: String]? = nil)
    {
        capture(event,
                distinctId: distinctId,
                properties: properties,
                userProperties: userProperties,
                userPropertiesSetOnce: userPropertiesSetOnce,
                groups: groups,
                timestamp: nil)
    }

    /// Captures a custom event for an explicit distinct ID, timestamp and options.
    ///
    /// - Parameters:
    ///   - event: Event name to capture.
    ///   - distinctId: Optional distinct ID override. Defaults to the current SDK distinct ID when nil, empty or whitespace-only.
    ///   - properties: Event properties attached only to this event.
    ///   - userProperties: Person properties to set. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Person properties to set only if they do not already exist.
    ///   - groups: Group type/key pairs to attach to this event.
    ///   - timestamp: Optional event timestamp. Defaults to the current time. The absolute instant
    ///     is serialized in UTC, regardless of the calendar or time zone used to create it.
    ///   - options: Optional settings that tell PostHog how to process this event, sent apart from
    ///     its properties. Known keys:
    ///     - `process_person_profile` (`Bool`): whether the event creates or updates a person profile.
    ///       Defaults to whether the SDK currently processes person profiles for this user (see
    ///       `personProfiles`).
    ///     - `cookieless_mode` (`Bool`): process the event in cookieless mode.
    ///     - `disable_skew_correction` (`Bool`): keep `timestamp` as sent, without correcting for
    ///       device clock skew.
    ///     - `product_tour_id` (`String`): the product tour the event belongs to.
    ///
    ///     These replace the `$process_person_profile`, `$cookieless_mode`, `$ignore_sent_at` and
    ///     `$product_tour_id` properties. Those properties still work: they are removed from the
    ///     event's properties and used as the option, unless you set that option here. A
    ///     `$process_person_profile` property you pass or register overrides the SDK's default,
    ///     except that a registered one doesn't apply to identity events (see `register(_:)`).
    ///     Other keys are sent unchanged and ignored by PostHog. PostHog drops an
    ///     event whose option value it can't read.
    ///     `beforeSend` can change them through `PostHogEvent.options`.
    @objc(captureWithEvent:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)
    public func capture(_ event: String,
                        distinctId: String? = nil,
                        properties: [String: Any]? = nil,
                        userProperties: [String: Any]? = nil,
                        userPropertiesSetOnce: [String: Any]? = nil,
                        groups: [String: String]? = nil,
                        timestamp: Date? = nil,
                        options: [String: Any]? = nil)
    {
        captureInternal(
            event,
            distinctId: distinctId,
            properties: properties,
            userProperties: userProperties,
            userPropertiesSetOnce: userPropertiesSetOnce,
            groups: groups,
            timestamp: timestamp,
            options: options,
            skipBuildProperties: false
        )
    }

    /// Captures an AI observability event, such as `$ai_generation`, `$ai_span`, `$ai_trace` or
    /// `$ai_embedding`, and sends it to PostHog's AI endpoint, which accepts much larger events than
    /// `capture`.
    ///
    /// Takes the same arguments as `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`
    /// and goes through the same `beforeSend` hooks. The event is queued on disk separately from other
    /// events and sent unchanged: the SDK doesn't redact or truncate prompts, outputs or media, unless the
    /// event is over the size limit. That limit is `captureAiMaxEventBytes` (12000000 bytes of serialized
    /// properties by default, plus 64 KiB for the rest of the event), lowered to your project's cap once
    /// PostHog reports it. An event over it, or one PostHog refuses for its size, loses `$ai_input`,
    /// `$ai_output`, `$ai_output_choices`, `$ai_input_state`, `$ai_output_state` and `$ai_tools`, and is
    /// sent once more; one that is still too large is dropped. PostHog drops an event sent here whose name
    /// doesn't start with `$ai_`, and the SDK logs a debug message when it's given one.
    /// `capture` never sends events here, even ones named `$ai_*`.
    ///
    /// AI events use `flushAt`, `maxBatchSize` and `flushIntervalSeconds` from `PostHogConfig`, like
    /// other events, and `captureAiCompression`, `captureAiMaxQueueSize` and `captureAiTimeout` instead
    /// of `compression`, `maxQueueSize` and the 10-second timeout. These limits are fixed:
    /// - Requests carry up to about 5 MiB of events, and the SDK sends as soon as that much is queued.
    /// - Up to 50 MiB of AI events are kept on disk. Beyond that, the oldest are dropped.
    ///
    /// - Parameters:
    ///   - event: AI event name, such as `$ai_generation`.
    ///   - distinctId: Optional distinct ID override. Defaults to the current SDK distinct ID.
    ///   - properties: Event properties attached only to this event.
    ///   - userProperties: Person properties to set. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Person properties to set only if they do not already exist.
    ///   - groups: Group type/key pairs to attach to this event.
    ///   - timestamp: Optional event timestamp. Defaults to the current time.
    ///   - options: Optional settings that tell PostHog how to process this event. Same keys as
    ///     `capture`'s `options`.
    ///
    /// - Returns: The event's UUID, or `nil` if the event wasn't queued: for example, the SDK is
    ///   opted out or disabled, its name is empty, `beforeSend` dropped it, or it's over `captureAiMaxEventBytes` even without its content.
    @discardableResult
    @objc(captureAiWithEvent:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)
    public func captureAi(_ event: String,
                          distinctId: String? = nil,
                          properties: [String: Any]? = nil,
                          userProperties: [String: Any]? = nil,
                          userPropertiesSetOnce: [String: Any]? = nil,
                          groups: [String: String]? = nil,
                          timestamp: Date? = nil,
                          options: [String: Any]? = nil) -> String?
    {
        warnIfNotAiEvent(event)

        return captureInternal(
            event,
            distinctId: distinctId,
            properties: properties,
            userProperties: userProperties,
            userPropertiesSetOnce: userPropertiesSetOnce,
            groups: groups,
            timestamp: timestamp,
            options: options,
            aiLane: true
        )
    }

    // A separate Swift name keeps this out of Swift overload resolution.

    /// Captures a custom event for an explicit distinct ID and timestamp from Objective-C.
    ///
    /// - Parameters:
    ///   - event: Event name to capture.
    ///   - distinctId: Optional distinct ID override. Defaults to the current SDK distinct ID when nil, empty or whitespace-only.
    ///   - properties: Event properties attached only to this event.
    ///   - userProperties: Person properties to set. Existing values are overwritten.
    ///   - userPropertiesSetOnce: Person properties to set only if they do not already exist.
    ///   - groups: Group type/key pairs to attach to this event.
    ///   - timestamp: Optional event timestamp. Defaults to the current time.
    @available(swift, obsoleted: 1.0, message: "Use capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:) instead")
    @objc(captureWithEvent:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:)
    public func captureObjC(_ event: String, // swiftlint:disable:this function_parameter_count
                            distinctId: String?,
                            properties: [String: Any]?,
                            userProperties: [String: Any]?,
                            userPropertiesSetOnce: [String: Any]?,
                            groups: [String: String]?,
                            timestamp: Date?)
    {
        capture(event,
                distinctId: distinctId,
                properties: properties,
                userProperties: userProperties,
                userPropertiesSetOnce: userPropertiesSetOnce,
                groups: groups,
                timestamp: timestamp,
                options: nil)
    }

    // MARK: - Logs capture

    /// Capture a structured log record at `.info` severity.
    ///
    /// Log records ship to PostHog via a separate `/i/v1/logs` endpoint and
    /// are persisted to disk so they survive app restarts. The call performs
    /// a **synchronous disk write on the calling thread**, then the network
    /// send happens asynchronously — same contract as `capture(_:)` for
    /// events. Avoid calling from the main thread on hot paths. Records run
    /// through `config.logs.beforeSend` and the per-window rate cap before
    /// enqueueing — both can drop a record silently. An empty or
    /// whitespace-only `body` is always dropped.
    ///
    /// - Parameter body: The log message. Required and non-empty.
    @objc(captureLogWithBody:)
    public func captureLog(_ body: String) {
        captureLogInternal(body, level: .info, attributes: nil, traceId: nil, spanId: nil, traceFlags: nil)
    }

    /// Capture a structured log record at the given severity.
    ///
    /// - Parameters:
    ///   - body: The log message. Required and non-empty.
    ///   - level: Severity. Use `.trace`/`.debug` for diagnostic detail,
    ///     `.info` for regular events, `.warn`/`.error`/`.fatal` for problems.
    @objc(captureLogWithBody:level:)
    public func captureLog(_ body: String, level: PostHogLogSeverity) {
        captureLogInternal(body, level: level, attributes: nil, traceId: nil, spanId: nil, traceFlags: nil)
    }

    /// Capture a structured log record with caller-supplied attributes.
    ///
    /// - Parameters:
    ///   - body: The log message. Required and non-empty.
    ///   - level: Severity.
    ///   - attributes: Per-record attributes (request id, duration, etc.).
    ///     Values must be JSON-serializable; non-serializable entries are
    ///     dropped.
    @objc(captureLogWithBody:level:attributes:)
    public func captureLog(_ body: String, level: PostHogLogSeverity, attributes: [String: Any]?) {
        captureLogInternal(body, level: level, attributes: attributes, traceId: nil, spanId: nil, traceFlags: nil)
    }

    /// Capture a structured log record with W3C trace context. Intended for
    /// callers correlating logs with distributed traces; most apps should use
    /// the simpler overload.
    ///
    /// - Parameters:
    ///   - body: The log message. Required and non-empty.
    ///   - level: Severity.
    ///   - attributes: Per-record attributes. Same rules as the simpler overload.
    ///   - traceId: 32-character lowercase hex W3C trace id.
    ///   - spanId: 16-character lowercase hex W3C span id.
    ///   - traceFlags: W3C trace flags bitfield (bit 0 is the `sampled` flag).
    ///     `nil` omits the field on the wire; `0` emits an explicit zero.
    @objc(captureLogWithBody:level:attributes:traceId:spanId:traceFlags:)
    public func captureLog(_ body: String,
                           level: PostHogLogSeverity,
                           attributes: [String: Any]?,
                           traceId: String?,
                           spanId: String?,
                           traceFlags: NSNumber?)
    {
        captureLogInternal(body, level: level, attributes: attributes, traceId: traceId, spanId: spanId, traceFlags: traceFlags?.intValue)
    }

    /// Swift-native variant of `captureLog` with default values for every
    /// argument except `body`. Most call sites can write `captureLog("...")`
    /// or `captureLog("...", level: .warn, attributes: [...])`.
    ///
    /// - Parameters:
    ///   - body: The log message. Required and non-empty.
    ///   - level: Severity. Defaults to `.info`.
    ///   - attributes: Per-record attributes. Values must be JSON-serializable.
    ///   - traceId: Optional 32-character lowercase hex W3C trace ID.
    ///   - spanId: Optional 16-character lowercase hex W3C span ID.
    ///   - traceFlags: Optional W3C trace flags bitfield.
    public func captureLog(_ body: String,
                           level: PostHogLogSeverity = .info,
                           attributes: [String: Any]? = nil,
                           traceId: String? = nil,
                           spanId: String? = nil,
                           traceFlags: Int? = nil)
    {
        captureLogInternal(body, level: level, attributes: attributes, traceId: traceId, spanId: spanId, traceFlags: traceFlags)
    }

    private func captureLogInternal(_ body: String,
                                    level: PostHogLogSeverity,
                                    attributes: [String: Any]?,
                                    traceId: String?,
                                    spanId: String?,
                                    traceFlags: Int?)
    {
        if !isEnabled() { return }
        if isOptOutState() { return }
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            hedgeLog("captureLog: empty body, dropping")
            return
        }
        guard let logsQueue else { return }

        // Capture-time context snapshot — cheap reads only, safe from any
        // thread. Identity/session changes between capture and flush will not
        // alter the record because the snapshot is frozen here.
        let distinctId = getDistinctId()
        let sessionId = sessionManager.getSessionId(readOnly: true)
        let screenName = lastScreenName
        let appState: PostHogLogRecord.AppState = sessionManager.isAppInBackgroundSnapshot ? .background : .foreground
        let featureFlagKeys: [String] = (remoteConfig?.getFeatureFlags() as? [String: Any])?.compactMap { key, value in
            Self.isActiveFlagValue(value) ? key : nil
        }.sorted() ?? []

        let nanos = nanosNow()
        let record = PostHogLogRecord(
            body: body,
            level: level,
            attributes: attributes ?? [:],
            traceId: traceId,
            spanId: spanId,
            traceFlags: traceFlags.map { NSNumber(value: $0) },
            timeUnixNano: nanos,
            observedTimeUnixNano: nanos,
            distinctId: distinctId.isEmpty ? nil : distinctId,
            sessionId: sessionId,
            screenName: screenName,
            appState: appState.rawValue,
            featureFlagKeys: featureFlagKeys
        )

        // `runBeforeSend` enforces the empty-body drop, so we don't need a
        // post-callback check here.
        guard let processed = config.logs.runBeforeSend(record) else { return }
        logsQueue.add(processed)
    }

    /// Internal capture method that handles all event capture logic.
    ///
    /// - Parameters:
    ///   - skipBuildProperties: When true, skips buildProperties call and uses properties as-is.
    ///     Used by crash reporting to capture events with pre-built crash-time context.
    /// - Returns: The queued event's UUID, or `nil` when the event isn't queued.
    @discardableResult
    func captureInternal(
        _ event: String,
        distinctId: String? = nil,
        properties: [String: Any]? = nil,
        userProperties: [String: Any]? = nil,
        userPropertiesSetOnce: [String: Any]? = nil,
        groups: [String: String]? = nil,
        timestamp: Date? = nil,
        options: [String: Any]? = nil,
        skipBuildProperties: Bool = false,
        propertyAllowlist: Set<String>? = nil,
        deduplicatePersonProperties: Bool = false,
        aiLane: Bool = false,
        bypassReplayBuffer: Bool = false
    ) -> String? {
        let buildSetup = currentSetupGeneration()
        guard let prepared = prepareCaptureEvent(
            event,
            distinctId: distinctId,
            properties: properties,
            userProperties: userProperties,
            userPropertiesSetOnce: userPropertiesSetOnce,
            groups: groups,
            timestamp: timestamp,
            options: options,
            skipBuildProperties: skipBuildProperties,
            propertyAllowlist: propertyAllowlist,
            aiLane: aiLane
        ) else {
            return nil
        }
        onCapturePreparedForTesting?()
        guard let queues = captureQueues(aiLane: aiLane, setupGeneration: buildSetup) else {
            releaseClaimIfCarried(prepared)
            hedgeLog("PostHog event \(event) was built before the SDK was closed or set up again, so it was dropped")
            return nil
        }
        return finishCaptureEvent(prepared, aiLane: aiLane, queues: queues, deduplicatePersonProperties: deduplicatePersonProperties,
                                  bypassReplayBuffer: bypassReplayBuffer)?
            .uuid.postHogUuidString
    }

    /// Builds the event a capture would queue, without running `beforeSend` or queueing it.
    /// Returns `nil` when the capture is skipped.
    private func prepareCaptureEvent( // swiftlint:disable:this function_parameter_count
        _ event: String,
        distinctId: String?,
        properties: [String: Any]?,
        userProperties: [String: Any]?,
        userPropertiesSetOnce: [String: Any]?,
        groups: [String: String]?,
        timestamp: Date?,
        options: [String: Any]?,
        skipBuildProperties: Bool,
        propertyAllowlist: Set<String>?,
        aiLane: Bool,
        forWrapper: Bool = false
    ) -> PostHogEvent? {
        if !isEnabled() {
            return nil
        }

        if isOptOutState() {
            return nil
        }

        guard (aiLane ? aiQueue : queue) != nil else {
            return nil
        }

        // $exception_list only ever comes from the caller, so raw properties are sufficient here
        if event == "$exception" {
            let ignored = config.errorTrackingConfig.ignoredExceptionTypes
            if !ignored.isEmpty,
               PostHogErrorTrackingAutoCaptureIntegration.exceptionListMatchesIgnoredTypes(properties ?? [:], ignoredTypes: ignored)
            {
                hedgeLog("$exception skipped: exception type is in errorTrackingConfig.ignoredExceptionTypes")
                return nil
            }
        }

        let isSnapshotEvent = !aiLane && event == "$snapshot"
        let eventTimestamp = timestamp ?? now()
        // A blank distinct ID falls back to the current one, like nil, instead of PostHog dropping the event.
        let eventDistinctId = distinctId.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 } ?? getDistinctId()

        // if the user isn't identified but passed userProperties, userPropertiesSetOnce or groups,
        // we should still enable person processing since this is intentional
        let hasPersonData = userProperties?.isEmpty == false
            || userPropertiesSetOnce?.isEmpty == false
            || groups?.isEmpty == false

        // A wrapper build defers this to its send, so a build the wrapper drops changes no state.
        if !skipBuildProperties, hasPersonData, !forWrapper {
            requirePersonProcessing()
        }

        var finalProperties: [String: Any]
        if skipBuildProperties {
            // Use properties as-is (already built at crash time)
            finalProperties = properties ?? [:]
        } else {
            finalProperties = buildProperties(
                event: event,
                distinctId: eventDistinctId,
                properties: sanitizeDictionary(properties),
                userProperties: sanitizeDictionary(userProperties),
                userPropertiesSetOnce: sanitizeDictionary(userPropertiesSetOnce),
                groups: groups,
                appendSharedProps: !isSnapshotEvent,
                timestamp: timestamp,
                claimReplayDebugBundle: !forWrapper
            )
        }

        // Filtering after the full build stays robust as new context properties are added later:
        // anything not explicitly allowlisted is stripped. beforeSend hooks run later (in
        // buildEvent) and may re-add keys — an accepted escape hatch, codified in the
        // minimal-event contract.
        if let propertyAllowlist {
            finalProperties = finalProperties.filter {
                propertyAllowlist.contains($0.key) || $0.key == Self.replayDebugClaimMarkerKey
            }
        }

        // Attach the session-scoped step buffer to a `$exception` unless the caller provided their own.
        // The buffer is left intact; recording is synchronous, so a step added just before this capture
        // on the same thread is already present.
        let isExceptionEvent = event == "$exception" && !skipBuildProperties
        if isExceptionEvent, finalProperties[PostHogExceptionStepFields.stepsKey] == nil,
           let steps = attachableExceptionSteps
        {
            finalProperties[PostHogExceptionStepFields.stepsKey] = steps
        }

        // Snapshots don't carry the SDK's person-processing option; pre-built crash events carry the
        // one saved with their crash context.
        let eventOptions = skipBuildProperties || isSnapshotEvent
            ? sanitizeDictionary(options)
            : optionsForEvent(sanitizeDictionary(options), properties: finalProperties, event: event, personProcessingPending: forWrapper && hasPersonData)

        let posthogEvent = makeEvent(
            event: event,
            distinctId: eventDistinctId,
            properties: finalProperties,
            options: eventOptions,
            timestamp: eventTimestamp
        )
        if !skipBuildProperties {
            posthogEvent.flagUserProperties = userProperties
            posthogEvent.flagUserPropertiesSetOnce = userPropertiesSetOnce
        }
        if forWrapper {
            posthogEvent.wrapperRequiresPersonProcessing = hasPersonData
        }
        return posthogEvent
    }

    /// The queues of one setup, read together so a concurrent `close()`/`setup()` can't mix setups.
    private struct CaptureQueues {
        let lane: PostHogQueue<PostHogEvent>?
        let replay: PostHogReplayQueue?
    }

    private func captureQueues(aiLane: Bool) -> CaptureQueues {
        setupLock.withLock { CaptureQueues(lane: aiLane ? _aiQueue : _queue, replay: _replayQueue) }
    }

    private func currentSetupGeneration() -> Int {
        wrapperSendLock.withLock { setupGeneration }
    }

    /// The queues of the setup `setupGeneration` names, or `nil` once `close()`/`setup()` has replaced it.
    /// Checked under `setupLock`, which `setup()` and `close()` hold to change the generation and the queues,
    /// so an event that passes goes to the queues of the setup it was built for.
    private func captureQueues(aiLane: Bool, setupGeneration expected: Int) -> CaptureQueues? {
        setupLock.withLock {
            currentSetupGeneration() == expected ? captureQueues(aiLane: aiLane) : nil
        }
    }

    /// Runs `beforeSend` on an event from `prepareCaptureEvent` and queues the result in `queues`.
    /// - Returns: The queued event, as `beforeSend` returned it, or `nil` when the event isn't queued.
    private func finishCaptureEvent(
        _ prepared: PostHogEvent,
        aiLane: Bool,
        queues: CaptureQueues,
        deduplicatePersonProperties: Bool = false,
        bypassReplayBuffer: Bool = false
    ) -> PostHogEvent? {
        guard let queue = queues.lane else {
            releaseClaimIfCarried(prepared)
            return nil
        }

        let distinctIdBeforeHooks = getDistinctId()
        guard let posthogEvent = applyBeforeSend(prepared) else {
            return nil
        }

        // PostHog drops an event with an empty name, so it's dropped here instead. Checked after
        // beforeSend, which can rename the event.
        if posthogEvent.event.isEmpty {
            warnEmptyEventNameOnce()
            releaseClaimIfCarried(posthogEvent)
            return nil
        }

        // Reevaluate if this is a snapshot event because the event might have been updated by the beforeSend hook.
        // The AI lane always uses its own queue.
        let isSnapshotEvent = !aiLane && posthogEvent.event == "$snapshot"

        // A $snapshot without a usable $session_id can't be attached to a recording, so it's dropped.
        if isSnapshotEvent, (posthogEvent.properties["$session_id"] as? String).map(Self.isBlank) ?? true {
            releaseClaimIfCarried(posthogEvent)
            return nil
        }

        // Automatically set person properties for feature flags during capture event, unless a
        // `beforeSend` hook called `reset()` or `identify()`: they belong to the earlier user.
        if getDistinctId() == distinctIdBeforeHooks {
            setPersonPropertiesForFlagsIfNeeded(prepared.flagUserProperties, userPropertiesSetOnce: prepared.flagUserPropertiesSetOnce)
        }

        // Session Replay has its own queue
        if isSnapshotEvent {
            releaseClaimIfCarried(posthogEvent)
            queues.replay?.add(posthogEvent, bypassBuffer: bypassReplayBuffer)
            onEventCaptured.invoke(posthogEvent)
            return queues.replay == nil ? nil : posthogEvent
        }
        let stored = queueEvent(posthogEvent, queue: queue, aiLane: aiLane, deduplicatePersonProperties: deduplicatePersonProperties)
        return stored ? posthogEvent : nil
    }

    private func warnIfNotAiEvent(_ event: String) {
        if !event.hasPrefix("$ai_") {
            hedgeLog("captureAi event '\(event)' doesn't start with '$ai_', so PostHog will drop it. Use capture for non-AI events.")
        }
    }

    /// For wrapper SDKs only (such as posthog-flutter); not for app code.
    ///
    /// Builds the event `capture` (or `captureAi` when `ai` is true) would queue, with SDK, registered and
    /// caller properties already merged, but doesn't run `beforeSend` or queue it. A `$screen` event is built
    /// like `screen(_:properties:options:)` instead: it needs a non-blank `$screen_name` in `properties`, and
    /// `distinctId`, person properties, groups and `timestamp` are ignored. It becomes the current screen once sent. This lets a wrapper run
    /// its own `beforeSend` on the final event, then hand it back with `sendBuiltEventForWrapper(_:ai:)`.
    /// Edit the returned event in place; its `uuid` and `timestamp` are kept. An event the wrapper drops needs no
    /// cleanup. Distinct ID, session and person processing are read here, at build time.
    ///
    /// - Parameters:
    ///   - event: Event name.
    ///   - distinctId: Optional distinct ID. Defaults to the current one when nil, empty or whitespace-only.
    ///   - properties: The call's event properties.
    ///   - userProperties: Person properties to `$set`.
    ///   - userPropertiesSetOnce: Person properties to `$set_once`.
    ///   - groups: Groups for the event, keyed by group type.
    ///   - options: Event options, the same keys as `capture`'s `options`.
    ///   - timestamp: Optional event timestamp. Defaults to the current time.
    ///   - ai: True for an AI event, sent on the AI lane.
    /// - Returns: The built event, or `nil` when the capture is skipped: the SDK isn't set up, is disabled or
    ///   opted out, the event is an ignored exception type, or a `$screen` event has no `$screen_name`.
    ///
    /// ```swift
    /// @_spi(PostHogInternal) import PostHog
    ///
    /// if let event = PostHogSDK.shared.buildEventForWrapper(event: "signed_up", distinctId: nil, properties: ["plan": "pro"],
    ///                                                       userProperties: nil, userPropertiesSetOnce: nil, groups: nil,
    ///                                                       options: nil, ai: false) {
    ///     event.properties["source"] = "flutter"
    ///     PostHogSDK.shared.sendBuiltEventForWrapper(event, ai: false)
    /// }
    /// ```
    @_spi(PostHogInternal) public func buildEventForWrapper( // swiftlint:disable:this function_parameter_count
        event: String,
        distinctId: String?,
        properties: [String: Any]?,
        userProperties: [String: Any]?,
        userPropertiesSetOnce: [String: Any]?,
        groups: [String: String]?,
        options: [String: Any]?,
        timestamp: Date? = nil,
        ai: Bool // swiftlint:disable:this identifier_name
    ) -> PostHogEvent? {
        let buildSetup = currentSetupGeneration()
        if ai {
            warnIfNotAiEvent(event)
        } else if event == "$screen" {
            let screen = buildScreenEventForWrapper(properties: properties, options: options)
            screen?.wrapperBuiltAsScreen = true
            stampWrapperBuild(screen, event: event, setupGeneration: buildSetup)
            return screen
        }
        let built = prepareCaptureEvent(
            event,
            distinctId: distinctId,
            properties: properties,
            userProperties: userProperties,
            userPropertiesSetOnce: userPropertiesSetOnce,
            groups: groups,
            timestamp: timestamp,
            options: options,
            skipBuildProperties: false,
            propertyAllowlist: nil,
            aiLane: ai,
            forWrapper: true
        )
        onCapturePreparedForTesting?()
        built?.wrapperAiLane = ai
        stampWrapperBuild(built, event: event, setupGeneration: buildSetup)
        return built
    }

    /// Records the build-time state a wrapper send checks: this SDK and its setup, the identity, and the
    /// replay debug values, so a `close()`/`setup()`, `reset()` or new session during the round trip doesn't
    /// leak into the event. `setupGeneration` is read before the build, so a `close()`/`setup()` during it
    /// leaves the event on the old setup.
    private func stampWrapperBuild(_ built: PostHogEvent?, event: String, setupGeneration: Int) {
        guard let built else { return }
        built.wrapperBuildSDK = ObjectIdentifier(self)
        built.wrapperBuildSetupGeneration = setupGeneration
        built.wrapperBuildDistinctId = getDistinctId()
        built.wrapperBuildResetGeneration = wrapperSendLock.withLock { wrapperResetGeneration }
        if Self.isReplayDebugEvent(event) {
            // An event while replay is off carries no bundle, so it leaves the window for the next one.
            let (isReplayOff, properties) = replayDebugSnapshot()
            if !isReplayOff {
                built.wrapperDeferredReplayDebug = properties.filter { !Self.requiredReplayDebugPropertyKeys.contains($0.key) }
            }
        }
    }

    /// Builds a wrapper's `$screen` event like `screen(_:properties:options:)`, from its required `$screen_name`.
    /// The screen is recorded at send, from the final event, so a wrapper hook that renames or drops it is respected.
    private func buildScreenEventForWrapper(properties: [String: Any]?, options: [String: Any]?) -> PostHogEvent? {
        guard let screenName = properties?["$screen_name"] as? String, !Self.isBlank(screenName) else {
            hedgeLog("PostHog $screen event without a $screen_name was dropped")
            return nil
        }
        guard let prepared = prepareScreenEvent(screenName, properties: properties, options: options, forWrapper: true) else {
            return nil
        }
        prepared.event.wrapperAiLane = false
        return prepared.event
    }

    /// For wrapper SDKs only (such as posthog-flutter); not for app code.
    ///
    /// Sends an event from `buildEventForWrapper`: runs the native
    /// `beforeSend` chain on it, then queues it on the analytics lane, or the AI lane when `ai` is true.
    /// The SDK adds only the throttled replay debug properties a normal capture would, and keeps the event's
    /// `uuid` and `timestamp`. An event built and sent as `$screen` becomes the current screen.
    ///
    /// - Parameters:
    ///   - event: The built event, as edited by the wrapper.
    ///   - ai: True to send on the AI lane. Pass the same value given to `buildEventForWrapper`; this one wins,
    ///     with a log, if they differ.
    /// - Returns: The queued event's UUID, or `nil` when it isn't queued: the SDK was opted out since the build,
    ///   `beforeSend` dropped it, the event was already sent or wasn't built for a wrapper, or it was built by
    ///   another instance or before `close()`/`setup()`.
    ///
    /// ```swift
    /// let uuid = PostHogSDK.shared.sendBuiltEventForWrapper(event, ai: true)
    /// ```
    @_spi(PostHogInternal) @discardableResult public func sendBuiltEventForWrapper(
        _ event: PostHogEvent,
        ai: Bool // swiftlint:disable:this identifier_name
    ) -> String? {
        let builtLane: Bool? = wrapperSendLock.withLock {
            defer { event.wrapperAiLane = nil }
            return event.wrapperAiLane
        }
        guard let builtLane else {
            hedgeLog("PostHog event \(event.event) wasn't built by buildEventForWrapper, or was already sent, so it was dropped")
            return nil
        }
        let queues = event.wrapperBuildSDK == ObjectIdentifier(self)
            ? event.wrapperBuildSetupGeneration.flatMap { captureQueues(aiLane: ai, setupGeneration: $0) }
            : nil
        guard let queues else {
            hedgeLog("PostHog event \(event.event) was built before the SDK was closed or set up again, so it was dropped")
            return nil
        }
        if ai != builtLane {
            hedgeLog("PostHog event \(event.event) was built for the \(builtLane ? "AI" : "analytics") lane, but is sent on the lane given here")
        }
        if !isEnabled() || isOptOutState() {
            return nil
        }
        // Person processing and flag person properties apply only while the SDK still has the identity
        // the event was built for, so a `reset()` or `identify()` during the round trip doesn't move them,
        // and only while the wrapper left the event on it: its `$set` otherwise belongs to another person.
        let sameIdentity = event.wrapperBuildDistinctId == getDistinctId()
            && event.distinctId == event.wrapperBuildDistinctId
            && event.wrapperBuildResetGeneration == wrapperSendLock.withLock { wrapperResetGeneration }
        if sameIdentity, event.wrapperRequiresPersonProcessing {
            requirePersonProcessing()
        }
        // Eligibility and values come from the build, since the hook can rename the event and the session can change.
        if let deferred = event.wrapperDeferredReplayDebug, claimReplayDebugPropertiesWindow() {
            // SDK values, so the wrapper's properties win. The required keys were on the built event,
            // so the wrapper already saw them and may have removed them on purpose.
            event.properties.merge(deferred) { current, _ in current }
            event.carriesReplayDebugBundle = true
        }
        // Feature flags get the person properties the wrapper left on the event.
        if sameIdentity {
            event.flagUserProperties = event.properties["$set"] as? [String: Any]
            event.flagUserPropertiesSetOnce = event.properties["$set_once"] as? [String: Any]
        } else {
            event.flagUserProperties = nil
            event.flagUserPropertiesSetOnce = nil
        }
        guard let sent = finishCaptureEvent(event, aiLane: ai, queues: queues) else {
            return nil
        }
        // A `reset()` since the build cleared the screen name, so the old one isn't restored.
        if sent.event == "$screen",
           event.wrapperBuiltAsScreen,
           event.wrapperBuildResetGeneration == wrapperSendLock.withLock({ wrapperResetGeneration }),
           let screenName = sent.properties["$screen_name"] as? String,
           let cleaned = PostHogScreenNameSanitizer.sanitize(rawScreenName: screenName)
        {
            didRecordScreen(cleaned, changed: cacheScreenName(cleaned))
        }
        return sent.uuid.postHogUuidString
    }

    /// Records a screen view by capturing a `$screen` event.
    ///
    /// - Parameter screenTitle: The screen name to record.
    @objc public func screen(_ screenTitle: String) {
        screen(screenTitle, properties: nil)
    }

    /// Records a screen view by capturing a `$screen` event with `screenTitle`.
    ///
    /// The title is also cached and automatically attached as `$screen_name` to
    /// every subsequent event (until `reset()` or `close()` clears it).
    ///
    /// To override the auto-attached value on another event, pass `$screen_name`
    /// in that event's `properties` dictionary.
    ///
    /// - Parameters:
    ///   - screenTitle: The screen name to record. It takes precedence over a
    ///     `$screen_name` key in `properties`.
    ///   - properties: Additional properties to attach to this `$screen` event.
    ///   - options: Optional settings that tell PostHog how to process this `$screen` event,
    ///     sent apart from its properties. Known keys are `process_person_profile` (`Bool`),
    ///     `cookieless_mode` (`Bool`), `disable_skew_correction` (`Bool`) and `product_tour_id`
    ///     (`String`), as described on
    ///     `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`.
    ///     An option wins over its legacy `$process_person_profile`, `$cookieless_mode`,
    ///     `$ignore_sent_at` or `$product_tour_id` property. `beforeSend` can change them through
    ///     `PostHogEvent.options`.
    @objc(screenWithTitle:properties:options:)
    public func screen(_ screenTitle: String, properties: [String: Any]? = nil, options: [String: Any]? = nil) {
        let buildSetup = currentSetupGeneration()
        guard let prepared = prepareScreenEvent(screenTitle, properties: properties, options: options) else {
            return
        }
        onCapturePreparedForTesting?()
        guard let queue = captureQueues(aiLane: false, setupGeneration: buildSetup)?.lane else {
            releaseClaimIfCarried(prepared.event)
            hedgeLog("PostHog event $screen was built before the SDK was closed or set up again, so it was dropped")
            return
        }
        guard let event = applyBeforeSend(prepared.event) else {
            return
        }

        queueEvent(event, queue: queue)
        didRecordScreen(prepared.screenName, changed: prepared.screenNameChanged)
    }

    private struct PreparedScreen {
        let event: PostHogEvent
        let screenName: String
        let screenNameChanged: Bool
    }

    /// Caches the screen name and builds the `$screen` event, without running `beforeSend` or queueing it.
    private func prepareScreenEvent(
        _ screenTitle: String,
        properties: [String: Any]?,
        options: [String: Any]?,
        forWrapper: Bool = false
    ) -> PreparedScreen? {
        if !isEnabled() {
            return nil
        }

        if isOptOutState() {
            return nil
        }

        // Strip SwiftUI wrappers (UIHostingController<X> → X). Drops degenerate
        // inputs (empty, stripped-AnyView) — for those we skip the $screen event
        // and leave the cache untouched so the last useful name survives.
        guard let cleaned = PostHogScreenNameSanitizer.sanitize(rawScreenName: screenTitle) else {
            return nil
        }

        // Cache the name before the queue check so a screen() call during init
        // (queue not yet assigned) still seeds the cache for subsequent events.
        // Track whether the value actually changed so we can skip the crash-
        // replay snapshot refresh on duplicate viewDidAppears for the same VC.
        let screenNameChanged = forWrapper ? false : cacheScreenName(cleaned)

        guard queue != nil else {
            return nil
        }

        let props = [
            "$screen_name": cleaned,
        ].merging(sanitizeDictionary(properties) ?? [:]) { current, _ in current }

        let distinctId = getDistinctId()

        let eventName = "$screen"
        let properties = buildProperties(event: eventName, distinctId: distinctId, properties: props, claimReplayDebugBundle: !forWrapper)

        let event = makeEvent(
            event: eventName,
            distinctId: distinctId,
            properties: properties,
            options: optionsForEvent(sanitizeDictionary(options), properties: properties),
            timestamp: Date()
        )
        return PreparedScreen(event: event, screenName: cleaned, screenNameChanged: screenNameChanged)
    }

    /// Returns whether the cached screen name changed.
    private func cacheScreenName(_ cleaned: String) -> Bool {
        lastScreenLock.withLock { () -> Bool in
            let changed = _lastScreenName != cleaned
            _lastScreenName = cleaned
            return changed
        }
    }

    private func didRecordScreen(_ cleaned: String, changed screenNameChanged: Bool) {
        // Fanout to subscribers (sanitized; downstream listeners no longer
        // need to re-apply sanitize). Currently no in-tree subscribers — kept
        // as an extension point for external consumers. Subscribers must not
        // re-enter screen().
        DI.main.screenViewPublisher.onNewScreenName(cleaned)

        // Refresh the crash-replay snapshot only when the screen actually
        // changed — `viewDidAppear` re-fires for the same VC on every tab
        // switch / sheet dismiss, and the snapshot includes a full event-
        // properties build + JSON serialize + customData write that we don't
        // want to repeat on the main thread for no behavior change.
        if screenNameChanged {
            notifyContextDidChange()
        }
    }

    // A separate Swift name keeps this out of Swift overload resolution.

    /// Records a screen view by capturing a `$screen` event from Objective-C.
    ///
    /// - Parameters:
    ///   - screenTitle: The screen name to record. It takes precedence over a
    ///     `$screen_name` key in `properties`.
    ///   - properties: Additional properties to attach to this `$screen` event.
    @available(swift, obsoleted: 1.0, message: "Use screen(_:properties:options:) instead")
    @objc(screenWithTitle:properties:)
    public func screenObjC(_ screenTitle: String, properties: [String: Any]?) {
        screen(screenTitle, properties: properties, options: nil)
    }

    func autocapture(
        eventType: String,
        elementsChain: String,
        properties: [String: Any]
    ) {
        captureAutocaptureEvent(
            "$autocapture",
            eventType: eventType,
            elementsChain: elementsChain,
            properties: properties
        )
    }

    func rageclick(
        eventType: String,
        elementsChain: String,
        properties: [String: Any]
    ) {
        captureAutocaptureEvent(
            "$rageclick",
            eventType: eventType,
            elementsChain: elementsChain,
            properties: properties
        )
    }

    private func captureAutocaptureEvent(
        _ eventName: String,
        eventType: String,
        elementsChain: String,
        properties: [String: Any]
    ) {
        if !isEnabled() {
            return
        }

        if isOptOutState() {
            return
        }

        guard let queue else {
            return
        }

        let props = [
            "$event_type": eventType,
            "$elements_chain": elementsChain,
        ].merging(sanitizeDictionary(properties) ?? [:]) { prop, _ in prop }

        let distinctId = getDistinctId()

        let properties = buildProperties(event: eventName, distinctId: distinctId, properties: props)

        guard let event = buildEvent(event: eventName, distinctId: distinctId, properties: properties, options: optionsForEvent(nil, properties: properties)) else {
            return
        }

        queueEvent(event, queue: queue)
    }

    /// Assigns an additional distinct ID to the current user.
    ///
    /// Use alias when a user should be connected to another identifier that was previously used
    /// to track them. This sends a `$create_alias` event.
    ///
    /// - Parameter alias: The additional distinct ID to associate with the current user.
    @objc public func alias(_ alias: String) {
        self.alias(alias, options: nil)
    }

    /// Assigns an additional distinct ID to the current user.
    ///
    /// Use alias when a user should be connected to another identifier that was previously used
    /// to track them. This sends a `$create_alias` event.
    ///
    /// - Parameters:
    ///   - alias: The additional distinct ID to associate with the current user.
    ///   - options: Optional settings that tell PostHog how to process the `$create_alias` event,
    ///     sent apart from its properties. Known keys are `process_person_profile` (`Bool`),
    ///     `cookieless_mode` (`Bool`), `disable_skew_correction` (`Bool`) and `product_tour_id`
    ///     (`String`), as described on
    ///     `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`.
    ///     An option wins over its legacy `$process_person_profile`, `$cookieless_mode`,
    ///     `$ignore_sent_at` or `$product_tour_id` property. `beforeSend` can change them through
    ///     `PostHogEvent.options`.
    @objc(alias:options:)
    public func alias(_ alias: String, options: [String: Any]? = nil) {
        if !isEnabled() {
            return
        }

        if isOptOutState() {
            return
        }

        if !requirePersonProcessing() {
            return
        }

        guard let queue else {
            return
        }

        let props = ["alias": alias]

        let distinctId = getDistinctId()

        let eventName = "$create_alias"
        let properties = buildProperties(event: eventName, distinctId: distinctId, properties: props)

        guard let event = buildEvent(
            event: eventName,
            distinctId: distinctId,
            properties: properties,
            options: optionsForEvent(sanitizeDictionary(options), properties: properties, event: eventName)
        ) else {
            return
        }

        queueEvent(event, queue: queue)
    }

    private func groups(_ newGroups: [String: String]) -> [String: String] {
        guard let storage else {
            return [:]
        }

        var groups: [String: String]?
        var mergedGroups: [String: String]?
        groupsLock.withLock {
            groups = getGroups()
            mergedGroups = groups?.merging(newGroups) { _, new in new }

            storage.setDictionary(forKey: .groups, contents: mergedGroups ?? [:])
        }

        var shouldReloadFlags = false

        for (key, value) in newGroups where groups?[key] != value {
            shouldReloadFlags = true
            break
        }

        if shouldReloadFlags {
            remoteConfig?.reloadFeatureFlags()
        }

        return mergedGroups ?? [:]
    }

    private func groupIdentify(type: String, key: String, groupProperties: [String: Any]? = nil, options: [String: Any]? = nil) {
        if !isEnabled() {
            return
        }

        if isOptOutState() {
            return
        }

        guard let queue else {
            return
        }

        var props: [String: Any] = ["$group_type": type,
                                    "$group_key": key]

        let groupProps = sanitizeDictionary(groupProperties)

        if groupProps != nil {
            props["$group_set"] = groupProps
        }

        // Automatically set group properties for feature flags
        setGroupPropertiesForFlagsIfNeeded(type: type, groupProperties: groupProperties)

        // Same as .group but without associating the current user with the group
        let distinctId = getDistinctId()

        let eventName = "$groupidentify"
        let properties = buildProperties(event: eventName, distinctId: distinctId, properties: props)

        guard let event = buildEvent(
            event: eventName,
            distinctId: distinctId,
            properties: properties,
            options: optionsForEvent(sanitizeDictionary(options), properties: properties, event: eventName)
        ) else {
            return
        }

        queueEvent(event, queue: queue)
    }

    private func warnEmptyEventNameOnce() {
        let shouldWarn = emptyEventNameLock.withLock {
            defer { warnedEmptyEventName = true }
            return !warnedEmptyEventName
        }
        if shouldWarn {
            hedgeLog("Dropping an event with an empty name. Further empty names are dropped without a log.")
        }
    }

    private func releaseClaimIfCarried(_ event: PostHogEvent) {
        if event.carriesReplayDebugBundle {
            releaseReplayDebugPropertiesClaim()
        }
    }

    func buildEvent(
        event eventName: String,
        distinctId: String,
        properties: [String: Any],
        options: [String: Any]? = nil,
        timestamp: Date = Date()
    ) -> PostHogEvent? {
        applyBeforeSend(makeEvent(
            event: eventName,
            distinctId: distinctId,
            properties: properties,
            options: options,
            timestamp: timestamp
        ))
    }

    private func makeEvent(
        event eventName: String,
        distinctId: String,
        properties: [String: Any],
        options: [String: Any]?,
        timestamp: Date
    ) -> PostHogEvent {
        var properties = properties
        let carriesReplayDebugBundle = properties.removeValue(forKey: Self.replayDebugClaimMarkerKey) != nil

        let event = PostHogEvent(
            event: eventName,
            distinctId: distinctId,
            properties: properties,
            options: options,
            timestamp: timestamp
        )
        event.carriesReplayDebugBundle = carriesReplayDebugBundle
        return event
    }

    private func applyBeforeSend(_ event: PostHogEvent) -> PostHogEvent? {
        let eventName = event.event
        let carriesReplayDebugBundle = event.carriesReplayDebugBundle
        let resultEvent = config.runBeforeSend(event)

        if let resultEvent {
            // beforeSend can return an event kept from an earlier call. Capture V1
            // rejects a batch that repeats a UUID, so each capture keeps its own.
            resultEvent.uuid = event.uuid
            resultEvent.carriesReplayDebugBundle = carriesReplayDebugBundle
        } else {
            if carriesReplayDebugBundle {
                releaseReplayDebugPropertiesClaim()
            }
            let originalMessage = "PostHog event \(eventName) was dropped"
            let message = PostHogKnownUnsafeEditableEvent.contains(eventName)
                ? "\(originalMessage). This can cause unexpected behavior."
                : originalMessage

            hedgeLog(message)
        }

        return resultEvent
    }

    /// Returns whether the event was stored in `queue`.
    @discardableResult
    private func queueEvent(
        _ event: PostHogEvent,
        queue: PostHogQueue<PostHogEvent>,
        aiLane: Bool = false,
        deduplicatePersonProperties: Bool = false
    ) -> Bool {
        // PostHog drops an event with an empty name. Checked here so every path is covered after
        // beforeSend, which can rename the event.
        if event.event.isEmpty {
            warnEmptyEventNameOnce()
            releaseClaimIfCarried(event)
            return false
        }
        let storedInQueue: Bool
        let userProperties = event.properties["$set"] as? [String: Any]
        let userPropertiesSetOnce = event.properties["$set_once"] as? [String: Any]
        // Presence, not content: sanitizing can empty a non-empty input (a `UUID` or `Data` value
        // is dropped), and that empty `$set` is still queued, so it needs a marker too.
        // An update that may be personless never matches a hash, and clears the stored one: PostHog
        // might still apply it, so a later update back to the previous properties must be sent.
        // Only the analytics lane uses the hash: capture drops a person update sent on the AI lane.
        if !aiLane, event.event == PostHogKnownUnsafeEditableEvent.set.rawValue || event.event == PostHogKnownUnsafeEditableEvent.identify.rawValue,
           userProperties != nil || userPropertiesSetOnce != nil,
           let storageManager = config.storageManager
        {
            let hash = Self.surelyProcessesPersonProfile(event) ? getPersonPropertiesHash(
                distinctId: event.distinctId,
                userPropertiesToSet: userProperties,
                userPropertiesToSetOnce: userPropertiesSetOnce
            ) : nil
            // Check and enqueue under the same lock so concurrent calls cannot enqueue duplicates.
            let (isDuplicate, stored) = cachedPersonPropertiesLock.withLock { () -> (Bool, Bool) in
                if deduplicatePersonProperties, let hash, storageManager.getPersonPropertiesHash() == hash {
                    return (true, false)
                }
                // Only a stored event updates the hash, so a failed write is retried.
                let stored = queue.add(event)
                if stored {
                    storageManager.setPersonPropertiesHash(hash)
                }
                return (false, stored)
            }
            if isDuplicate {
                releaseClaimIfCarried(event)
                // Only a suppressed duplicate skips the callback below: subscribers such as replay
                // triggers and event-activated surveys don't depend on this queue reaching disk.
                return false
            }
            storedInQueue = stored
        } else {
            storedInQueue = queue.add(event)
        }
        if event.carriesReplayDebugBundle {
            if storedInQueue {
                commitReplayDebugPropertiesWindow()
            } else {
                releaseReplayDebugPropertiesClaim()
            }
        }
        onEventCaptured.invoke(event)
        return storedInQueue
    }

    /// Associates subsequent events with a group.
    ///
    /// - Parameters:
    ///   - type: Group type, such as `"company"` or `"organization"`.
    ///   - key: Group key from your application.
    @objc(groupWithType:key:)
    public func group(type: String, key: String) {
        group(type: type, key: key, groupProperties: nil)
    }

    /// Associates subsequent events with a group and optionally updates group properties.
    ///
    /// This sends a `$groupidentify` event and reloads feature flags if the group value changed.
    /// The call is ignored if `type` or `key` is empty.
    ///
    /// - Parameters:
    ///   - type: Group type, such as `"company"` or `"organization"`.
    ///   - key: Group key from your application.
    ///   - groupProperties: Optional properties to set on the group profile.
    ///   - options: Optional settings that tell PostHog how to process the `$groupidentify` event,
    ///     sent apart from its properties. Known keys are `process_person_profile` (`Bool`),
    ///     `cookieless_mode` (`Bool`), `disable_skew_correction` (`Bool`) and `product_tour_id`
    ///     (`String`), as described on
    ///     `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`.
    ///     An option wins over its legacy `$process_person_profile`, `$cookieless_mode`,
    ///     `$ignore_sent_at` or `$product_tour_id` property. `beforeSend` can change them through
    ///     `PostHogEvent.options`.
    @objc(groupWithType:key:groupProperties:options:)
    public func group(type: String, key: String, groupProperties: [String: Any]? = nil, options: [String: Any]? = nil) {
        if !isEnabled() {
            return
        }

        if type.isEmpty || key.isEmpty {
            hedgeLog("group call not allowed, type and key must not be empty")
            return
        }

        if isOptOutState() {
            return
        }

        if !requirePersonProcessing() {
            return
        }

        _ = groups([type: key])

        groupIdentify(type: type, key: key, groupProperties: sanitizeDictionary(groupProperties), options: options)

        // Notify integrations of context change (e.g., for crash reporting)
        notifyContextDidChange()
    }

    // A separate Swift name keeps this out of Swift overload resolution.

    /// Associates subsequent events with a group and optionally updates group properties from Objective-C.
    ///
    /// - Parameters:
    ///   - type: Group type, such as `"company"` or `"organization"`.
    ///   - key: Group key from your application.
    ///   - groupProperties: Optional properties to set on the group profile.
    @available(swift, obsoleted: 1.0, message: "Use group(type:key:groupProperties:options:) instead")
    @objc(groupWithType:key:groupProperties:)
    public func groupObjC(type: String, key: String, groupProperties: [String: Any]?) {
        group(type: type, key: key, groupProperties: groupProperties, options: nil)
    }

    // FEATURE FLAGS

    /// Sets person properties that will be included in feature flag evaluation requests.
    ///
    /// This method allows you to override server-side person properties for immediate feature flag evaluation,
    /// solving the race condition where person properties from `identify()` calls may not have been processed
    /// by the server yet.
    ///
    /// Properties are merged additively with existing properties. Feature flags are automatically reloaded
    /// after setting properties.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Set properties and automatically reload flags
    /// PostHogSDK.shared.setPersonPropertiesForFlags([
    ///     "$app_version": "2.93.0",
    ///     "plan": "premium"
    /// ])
    ///
    /// // Now feature flags will be evaluated with these properties
    /// let flagValue = PostHogSDK.shared.isFeatureEnabled("new_feature")
    /// ```
    ///
    /// - Important: The reload is asynchronous and is **not** ordered against the automatic preload
    ///   that `PostHogConfig.preloadFeatureFlags` starts at setup. See
    ///   ``setPersonPropertiesForFlags(_:reloadFeatureFlags:)`` for the startup ordering contract and
    ///   how to wait for flags evaluated with these properties.
    ///
    /// - Parameter properties: Dictionary of person properties to include in flag evaluation
    /// - SeeAlso: `setPersonPropertiesForFlags(_:reloadFeatureFlags:)` to control flag reloading behavior
    @objc public func setPersonPropertiesForFlags(_ properties: [String: Any]) {
        setPersonPropertiesForFlags(properties, reloadFeatureFlags: true)
    }

    /// Sets person properties that will be included in feature flag evaluation requests.
    ///
    /// This method allows you to override server-side person properties for immediate feature flag evaluation,
    /// solving the race condition where person properties from `identify()` calls may not have been processed
    /// by the server yet.
    ///
    /// Properties are merged additively with existing properties.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Set properties without automatically reloading flags
    /// PostHogSDK.shared.setPersonPropertiesForFlags([
    ///     "$app_version": "2.93.0",
    ///     "plan": "premium"
    /// ], reloadFeatureFlags: false)
    ///
    /// // Manually reload flags later
    /// PostHogSDK.shared.reloadFeatureFlags()
    /// ```
    ///
    /// ## Startup ordering
    /// Several code paths can each start a `/flags` request at launch, and none of them is ordered
    /// against this call:
    /// - the automatic preload started during `setup()` when `PostHogConfig.preloadFeatureFlags` is
    ///   `true` (the default) — it can go out before your properties are set, so an early flag read
    ///   may see values evaluated without them,
    /// - `identify(...)`, which reloads flags itself,
    /// - any explicit `reloadFeatureFlags()` your app makes.
    ///
    /// Requests are coalesced rather than run concurrently, so your properties always reach the server
    /// eventually. To read a flag that reflects them, set them without reloading and wait for an
    /// explicit reload rather than reading immediately after setup:
    ///
    /// ```swift
    /// PostHogSDK.shared.setPersonPropertiesForFlags(["plan": "premium"], reloadFeatureFlags: false)
    /// PostHogSDK.shared.reloadFeatureFlags { _ in
    ///     let flagValue = PostHogSDK.shared.isFeatureEnabled("new_feature")
    /// }
    /// ```
    ///
    /// Setting `PostHogConfig.preloadFeatureFlags = false` removes the automatic preload entirely and
    /// leaves your app in control of when flags load.
    ///
    /// - Note: `reset()` clears person properties set here, so they must be set again afterwards.
    /// - Note: The `reloadFeatureFlags(_:)` handler runs whether or not the reload succeeded. If the
    ///   request fails, `errorsLoading` is `true` and the flags you read are the previously cached ones.
    ///   If the project is over its feature flag quota, `errorsLoading` is `false` but the flags are
    ///   still the previously cached ones.
    ///
    /// - Parameters:
    ///   - properties: Dictionary of person properties to include in flag evaluation
    ///   - reloadFeatureFlags: Whether to automatically reload feature flags after setting properties
    @objc(setPersonPropertiesForFlagsWithProperties:reloadFeatureFlags:)
    public func setPersonPropertiesForFlags(_ properties: [String: Any], reloadFeatureFlags: Bool = true) {
        if !isEnabled() {
            return
        }

        let sanitizedProperties = sanitizeDictionary(properties) ?? [:]
        guard !sanitizedProperties.isEmpty else { return }
        remoteConfig?.setPersonPropertiesForFlags(sanitizedProperties)

        if reloadFeatureFlags {
            remoteConfig?.reloadFeatureFlags()
        }
    }

    /// Resets all person properties that were set for feature flag evaluation.
    ///
    /// After calling this method, feature flag evaluation will only use server-side person properties
    /// and will not include any locally overridden properties.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Clear all locally set person properties for flags
    /// PostHogSDK.shared.resetPersonPropertiesForFlags()
    ///
    /// // Feature flags will now use only server-side properties
    /// let flagValue = PostHogSDK.shared.isFeatureEnabled("feature")
    /// ```
    @objc public func resetPersonPropertiesForFlags() {
        resetPersonPropertiesForFlags(reloadFeatureFlags: true)
    }

    /// Resets all person properties that were set for feature flag evaluation.
    ///
    /// After calling this method, feature flag evaluation will only use server-side person properties
    /// and will not include any locally overridden properties.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Clear all locally set person properties for flags
    /// PostHogSDK.shared.resetPersonPropertiesForFlags(reloadFeatureFlags: true)
    ///
    /// // Feature flags will now use only server-side properties
    /// let flagValue = PostHogSDK.shared.isFeatureEnabled("feature")
    /// ```
    ///
    /// - Parameters:
    ///   - reloadFeatureFlags: Whether to automatically reload feature flags after resetting properties
    @objc(resetPersonPropertiesForFlagsWithReloadFeatureFlags:)
    public func resetPersonPropertiesForFlags(reloadFeatureFlags: Bool = true) {
        if !isEnabled() {
            return
        }

        remoteConfig?.resetPersonPropertiesForFlags()

        if reloadFeatureFlags {
            remoteConfig?.reloadFeatureFlags()
        }
    }

    /// Sets properties for a specific group type to include when evaluating feature flags.
    /// These properties supplement the standard group information sent to PostHog for flag evaluation,
    /// providing additional context that can be used in flag targeting conditions.
    ///
    /// ## Example Usage
    /// ```swift
    /// PostHogSDK.shared.setGroupPropertiesForFlags("organization", properties: [
    ///     "plan": "enterprise",
    ///     "seats": 50,
    ///     "industry": "technology"
    /// ])
    /// ```
    ///
    /// - Parameters:
    ///   - groupType: The group type identifier (e.g., "organization", "team")
    ///   - properties: Dictionary of properties to set for this group type
    /// - Note: This method automatically reloads feature flags to apply the new properties.
    /// - SeeAlso: `setGroupPropertiesForFlags(_:properties:reloadFeatureFlags:)` to control flag reloading behavior
    @objc(setGroupPropertiesForFlags:properties:)
    public func setGroupPropertiesForFlags(_ groupType: String, properties: [String: Any]) {
        setGroupPropertiesForFlags(groupType, properties: properties, reloadFeatureFlags: true)
    }

    /// Sets properties for a specific group type to include when evaluating feature flags.
    /// These properties supplement the standard group information sent to PostHog for flag evaluation,
    /// providing additional context that can be used in flag targeting conditions.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Set properties without automatically reloading flags
    /// PostHogSDK.shared.setGroupPropertiesForFlags("organization", properties: [
    ///     "plan": "enterprise",
    ///     "seats": 50
    /// ], reloadFeatureFlags: false)
    ///
    /// // Manually reload flags later
    /// PostHogSDK.shared.reloadFeatureFlags()
    /// ```
    ///
    /// - Parameters:
    ///   - groupType: The group type identifier (e.g., "organization", "team")
    ///   - properties: Dictionary of properties to set for this group type
    ///   - reloadFeatureFlags: Whether to automatically reload feature flags after setting properties
    @objc(setGroupPropertiesForFlags:properties:reloadFeatureFlags:)
    public func setGroupPropertiesForFlags(_ groupType: String, properties: [String: Any], reloadFeatureFlags: Bool = true) {
        if !isEnabled() {
            return
        }

        let sanitizedProperties = sanitizeDictionary(properties) ?? [:]
        guard !sanitizedProperties.isEmpty else { return }
        remoteConfig?.setGroupPropertiesForFlags(groupType, properties: sanitizedProperties)

        if reloadFeatureFlags {
            remoteConfig?.reloadFeatureFlags()
        }
    }

    /// Clears all group properties for feature flag evaluation.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Clear all group properties
    /// PostHogSDK.shared.resetGroupPropertiesForFlags()
    /// ```
    @objc public func resetGroupPropertiesForFlags() {
        internalResetGroupPropertiesForFlags(groupType: nil, reloadFeatureFlags: true)
    }

    /// Clears all group properties for feature flag evaluation.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Clear all group properties
    /// PostHogSDK.shared.resetGroupPropertiesForFlags(reloadFeatureFlags: true)
    /// ```
    ///
    /// - Parameter reloadFeatureFlags: Whether to automatically reload feature flags after clearing all group properties.
    @objc(resetGroupPropertiesForFlagsWithReloadFeatureFlags:)
    public func resetGroupPropertiesForFlags(reloadFeatureFlags: Bool = true) {
        internalResetGroupPropertiesForFlags(groupType: nil, reloadFeatureFlags: reloadFeatureFlags)
    }

    /// Clears group properties for feature flag evaluation for a specific group type.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Clear properties for specific group type
    /// PostHogSDK.shared.resetGroupPropertiesForFlags("organization")
    /// ```
    ///
    /// - Parameter groupType: The group type to clear properties for
    @objc(resetGroupPropertiesForFlagsWithGroupType:)
    public func resetGroupPropertiesForFlags(_ groupType: String) {
        internalResetGroupPropertiesForFlags(groupType: groupType, reloadFeatureFlags: true)
    }

    /// Clears group properties for feature flag evaluation for a specific group type.
    ///
    /// ## Example Usage
    /// ```swift
    /// // Clear properties for specific group type
    /// PostHogSDK.shared.resetGroupPropertiesForFlags("organization", reloadFeatureFlags: true)
    /// ```
    ///
    /// - Parameters:
    ///   - groupType: The group type to clear properties for
    ///   - reloadFeatureFlags: Whether to automatically reload feature flags after clearing properties for this group type.
    @objc(resetGroupPropertiesForFlagsWithGroupType:reloadFeatureFlags:)
    public func resetGroupPropertiesForFlags(_ groupType: String, reloadFeatureFlags: Bool = true) {
        internalResetGroupPropertiesForFlags(groupType: groupType, reloadFeatureFlags: reloadFeatureFlags)
    }

    /// Internal implementation for resetting group properties.
    private func internalResetGroupPropertiesForFlags(groupType: String?, reloadFeatureFlags: Bool) {
        if !isEnabled() {
            return
        }

        remoteConfig?.resetGroupPropertiesForFlags(groupType)

        if reloadFeatureFlags {
            remoteConfig?.reloadFeatureFlags()
        }
    }

    /// Reloads feature flags for the current user and group context.
    @objc public func reloadFeatureFlags() {
        reloadFeatureFlags { _ in
            // No use case
        }
    }

    /// Reloads feature flags and invokes a callback with the result when finished.
    ///
    /// ```swift
    /// PostHogSDK.shared.reloadFeatureFlags { result in
    ///     if result.errorsLoading {
    ///         // The reload failed. result.variants holds the last known flags.
    ///     }
    /// }
    /// ```
    ///
    /// - Parameter callback: Invoked when the reload finishes, possibly on a background thread.
    ///   If the request fails, ``PostHogFeatureFlagsLoaded/errorsLoading`` is `true` and the flags are
    ///   the last known ones. If the reload is skipped because the SDK isn't set up, it's invoked
    ///   right away with no flags and `errorsLoading` set to `true`. To update UI or other main-actor
    ///   state, hop to the main actor, for example with `Task { @MainActor in ... }`.
    @objc(reloadFeatureFlagsWithCallback:)
    public func reloadFeatureFlags(_ callback: @escaping @Sendable (PostHogFeatureFlagsLoaded) -> Void) {
        if !isEnabled() {
            callback(PostHogFeatureFlagsLoaded(featureFlags: [:], errorsLoading: true))
            return
        }

        guard let remoteConfig else {
            callback(PostHogFeatureFlagsLoaded(featureFlags: [:], errorsLoading: true))
            return
        }

        remoteConfig.reloadFeatureFlags { result in
            callback(PostHogFeatureFlagsLoaded(
                featureFlags: result.lastKnownFeatureFlags,
                errorsLoading: result.featureFlags == nil
            ))
        }
    }

    /// Registers a callback that's invoked whenever feature flags are loaded or updated.
    ///
    /// The callback runs on the main thread. It's invoked after the SDK loads flags at startup
    /// (including from bootstrap values), after `reloadFeatureFlags()`, and after calls that reload
    /// flags such as `identify()`, `group()` or `reset()`. If flags have already loaded when you
    /// register, it's also invoked with the current values shortly afterwards.
    ///
    /// You can register before `setup()`. Treat each invocation as "flags may have changed",
    /// not as an exactly-once event.
    ///
    /// - Parameter callback: Receives the enabled flags, their values, and whether loading failed.
    /// - Returns: A subscription. Call `unsubscribe()` on it to stop receiving updates.
    @discardableResult
    @objc(onFeatureFlags:)
    public func onFeatureFlags(_ callback: @escaping (PostHogFeatureFlagsLoaded) -> Void) -> PostHogFeatureFlagsSubscription {
        let id = UUID()
        // Main-thread only: every delivery and the replay below run on main.
        var lastDelivered: PostHogFeatureFlagsLoaded?
        let token = onFeatureFlagsLoaded.subscribe { [weak self] loaded in
            // Deliveries iterate a snapshot of listeners, so an earlier callback may have unsubscribed this one,
            // or invalidated this update by calling reset() or close().
            guard let self, self.featureFlagsListenersLock.withLock({
                self.featureFlagsListenerTokens[id] != nil && self.lastFeatureFlagsLoaded === loaded
            }) else { return }
            lastDelivered = loaded
            callback(loaded)
        }
        featureFlagsListenersLock.withLock { featureFlagsListenerTokens[id] = token }

        DispatchQueue.main.async { [weak self] in
            // Read at delivery time so a delivery already queued on main can't be followed by an older value.
            // Skip if unsubscribed before this ran, or if that queued delivery already passed these values.
            guard let self, let current = self.featureFlagsListenersLock.withLock({
                self.featureFlagsListenerTokens[id] != nil ? self.lastFeatureFlagsLoaded : nil
            }), current !== lastDelivered else { return }
            callback(current)
        }

        return PostHogFeatureFlagsSubscription { [weak self] in
            guard let self else { return }
            // Release the token outside the lock; its deinit takes the callback's own lock.
            _ = self.featureFlagsListenersLock.withLock { self.featureFlagsListenerTokens.removeValue(forKey: id) }
        }
    }

    /// Captures a `$feature_view` event for the specified feature flag.
    ///
    /// - Parameters:
    ///   - flag: The key of the feature flag being viewed.
    ///   - flagVariant: The variant of the feature flag being viewed. If `nil`, the SDK
    ///     looks up the current flag value and skips capture when no value is available.
    @objc public func captureFeatureView(flag: String, flagVariant: String?) {
        captureFeatureEvent(
            "$feature_view",
            flag: flag,
            flagVariant: flagVariant,
            logName: "captureFeatureView"
        )
    }

    /// Captures a `$feature_interaction` event for the specified feature flag.
    ///
    /// - Parameters:
    ///   - flag: The key of the feature flag being interacted with.
    ///   - flagVariant: The variant of the feature flag being interacted with. If `nil`, the SDK
    ///     looks up the current flag value and skips capture when no value is available.
    @objc public func captureFeatureInteraction(
        flag: String,
        flagVariant: String?
    ) {
        captureFeatureEvent(
            "$feature_interaction",
            flag: flag,
            flagVariant: flagVariant,
            logName: "captureFeatureInteraction"
        )
    }

    private func captureFeatureEvent(
        _ event: String,
        flag: String,
        flagVariant: String?,
        logName: String
    ) {
        if !isEnabled() {
            return
        }

        if isOptOutState() {
            return
        }

        // Get the variant value — prefer the explicitly passed variant, then fall back to a flag lookup.
        // If neither is available, there is no meaningful variant to record, so we skip the event.
        guard let variant: Any = flagVariant ?? getFeatureFlag(flag, sendEvent: false) else {
            hedgeLog("\(logName) called for flag '\(flag)' but no variant value is available. Event will not be captured.")
            return
        }

        var props: [String: Any] = [
            "feature_flag": flag,
        ]

        if let variantStr = variant as? String {
            props["feature_flag_variant"] = variantStr
        }

        let userProps: [String: Any] = [
            "\(event)/\(flag)": variant,
        ]

        capture(
            event,
            properties: props,
            userProperties: userProps
        )
    }

    /// Returns the feature flag result containing the flag value, variant, and payload.
    ///
    /// This is the recommended method for retrieving feature flags as it provides
    /// all flag information in a single call and properly tracks flag usage.
    ///
    /// - Parameter key: The feature flag key
    /// - Returns: A `PostHogFeatureFlagResult` containing the flag's enabled state,
    ///   variant (if any), and payload (if any), or `nil` if the flag doesn't exist.
    @objc public func getFeatureFlagResult(_ key: String) -> PostHogFeatureFlagResult? {
        getFeatureFlagResult(key, sendEvent: nil)
    }

    /// Returns the feature flag result and optionally captures a usage event.
    ///
    /// - Parameters:
    ///   - key: The feature flag key.
    ///   - sendFeatureFlagEvent: Whether to capture `$feature_flag_called` for this lookup.
    /// - Returns: A result containing enabled state, variant, and payload, or `nil` if unavailable.
    @objc(getFeatureFlagResultWithKey:sendFeatureFlagEvent:)
    public func getFeatureFlagResult(_ key: String, sendFeatureFlagEvent: Bool) -> PostHogFeatureFlagResult? {
        getFeatureFlagResult(key, sendEvent: sendFeatureFlagEvent)
    }

    private func getFeatureFlagResult(_ key: String, sendEvent sendFeatureFlagEvent: Bool? = nil) -> PostHogFeatureFlagResult? {
        if !isEnabled() {
            return nil
        }

        guard let remoteConfig else {
            return nil
        }

        let result = remoteConfig.getFeatureFlagResult(key)

        let shouldSendEvent = sendFeatureFlagEvent ?? config.sendFeatureFlagEvent
        if shouldSendEvent {
            let flagValue: Any? = result?.variant ?? result?.enabled
            reportFeatureFlagCalled(flagKey: key, flagValue: flagValue)
        }

        return result
    }

    /// Returns a feature flag value.
    ///
    /// Boolean flags return `Bool`. Multivariate flags return their variant `String`.
    ///
    /// - Parameter key: The feature flag key.
    /// - Returns: `Bool`, `String`, or `nil` if the flag is unavailable.
    @objc public func getFeatureFlag(_ key: String) -> Any? {
        getFeatureFlag(key, sendEvent: nil)
    }

    /// Returns a feature flag value and optionally captures a usage event.
    ///
    /// - Parameters:
    ///   - key: The feature flag key.
    ///   - sendFeatureFlagEvent: Whether to capture `$feature_flag_called` for this lookup.
    /// - Returns: `Bool`, `String`, or `nil` if the flag is unavailable.
    @objc(getFeatureFlagWithKey:sendFeatureFlagEvent:)
    public func getFeatureFlag(_ key: String, sendFeatureFlagEvent: Bool) -> Any? {
        getFeatureFlag(key, sendEvent: sendFeatureFlagEvent)
    }

    private func getFeatureFlag(_ key: String, sendEvent sendFeatureFlagEvent: Bool? = nil) -> Any? {
        let result = getFeatureFlagResult(key, sendEvent: sendFeatureFlagEvent)
        return result?.variant ?? result?.enabled
    }

    /// Returns whether a feature flag is enabled.
    ///
    /// Multivariate flags are considered enabled when a non-empty variant string is returned.
    ///
    /// - Parameter key: The feature flag key.
    /// - Returns: `true` when the flag is enabled, otherwise `false`.
    @objc public func isFeatureEnabled(_ key: String) -> Bool {
        isFeatureEnabled(key, sendEvent: nil)
    }

    /// Returns whether a feature flag is enabled and optionally captures a usage event.
    ///
    /// - Parameters:
    ///   - key: The feature flag key.
    ///   - sendFeatureFlagEvent: Whether to capture `$feature_flag_called` for this lookup.
    /// - Returns: `true` when the flag is enabled, otherwise `false`.
    @objc(isFeatureEnabledWithKey:sendFeatureFlagEvent:)
    public func isFeatureEnabled(_ key: String, sendFeatureFlagEvent: Bool) -> Bool {
        isFeatureEnabled(key, sendEvent: sendFeatureFlagEvent)
    }

    /// Returns whether a feature flag is enabled, or a default you supply when the flag has no value.
    ///
    /// `defaultValue` has no implicit value; `isFeatureEnabled(_:)` is the equivalent of passing `false`.
    ///
    /// The default is returned when flags have not loaded yet, the flags request failed with nothing
    /// cached, the loaded flags have no flag with this key, or the SDK is not set up. A flag that has a
    /// value always wins, including `false` and variant strings, and an empty variant counts as `false`.
    /// `$feature_flag_called` follows
    /// `PostHogConfig.sendFeatureFlagEvent` and never reports the default as the flag's value.
    ///
    /// - Parameters:
    ///   - key: The feature flag key.
    ///   - defaultValue: The value to return when the flag has no value.
    /// - Returns: `true` when the flag is enabled, `false` when it is disabled, otherwise `defaultValue`.
    ///
    /// ```swift
    /// if PostHogSDK.shared.isFeatureEnabled("new-checkout", defaultValue: true) {
    ///     showNewCheckout()
    /// }
    /// ```
    @objc(isFeatureEnabledWithKey:defaultValue:)
    public func isFeatureEnabled(_ key: String, defaultValue: Bool) -> Bool {
        isFeatureEnabled(key, defaultValue: defaultValue, sendEvent: nil)
    }

    /// Returns whether a feature flag is enabled, or a default you supply when the flag has no value,
    /// and optionally captures a usage event.
    ///
    /// `defaultValue` has no implicit value, and `sendFeatureFlagEvent` overrides
    /// `PostHogConfig.sendFeatureFlagEvent` for this call.
    ///
    /// The default is returned when flags have not loaded yet, the flags request failed with nothing
    /// cached, the loaded flags have no flag with this key, or the SDK is not set up. A flag that has a
    /// value always wins, including `false` and variant strings, and an empty variant counts as `false`.
    /// `$feature_flag_called` never reports
    /// the default as the flag's value.
    ///
    /// - Parameters:
    ///   - key: The feature flag key.
    ///   - defaultValue: The value to return when the flag has no value.
    ///   - sendFeatureFlagEvent: Whether to capture `$feature_flag_called` for this lookup.
    /// - Returns: `true` when the flag is enabled, `false` when it is disabled, otherwise `defaultValue`.
    ///
    /// ```swift
    /// let enabled = PostHogSDK.shared.isFeatureEnabled(
    ///     "new-checkout",
    ///     defaultValue: true,
    ///     sendFeatureFlagEvent: false
    /// )
    /// ```
    @objc(isFeatureEnabledWithKey:defaultValue:sendFeatureFlagEvent:)
    public func isFeatureEnabled(_ key: String, defaultValue: Bool, sendFeatureFlagEvent: Bool) -> Bool {
        isFeatureEnabled(key, defaultValue: defaultValue, sendEvent: sendFeatureFlagEvent)
    }

    private func isFeatureEnabled(_ key: String, defaultValue: Bool = false, sendEvent: Bool? = nil) -> Bool {
        let result = getFeatureFlag(key, sendEvent: sendEvent)
        if let variant = result as? String {
            return !variant.isEmpty
        }
        return (result as? Bool) ?? defaultValue
    }

    /// Returns all currently loaded feature flags as structured results.
    ///
    /// Each `PostHogFeatureFlagResult` carries the flag's `key`, `enabled` state,
    /// `variant` (for multivariate flags), and decoded `payload`. Flags become available
    /// after they finish loading from the server; before the first load (or when the SDK
    /// is disabled) this returns `nil`. Reading does not capture `$feature_flag_called` events.
    ///
    /// - Returns: An array of `PostHogFeatureFlagResult`, or `nil` if no flags are loaded.
    ///
    /// ```swift
    /// for flag in PostHogSDK.shared.getAllFeatureFlags() ?? [] {
    ///     print(flag.key, flag.enabled, flag.payload as Any)
    /// }
    /// ```
    @objc public func getAllFeatureFlags() -> [PostHogFeatureFlagResult]? {
        if !isEnabled() {
            return nil
        }
        return remoteConfig?.getAllFeatureFlagResults()
    }

    private func flagValuesEqual(_ lhs: Any?, _ rhs: Any?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (boolValue as Bool, flagBoolValue as Bool):
            return boolValue == flagBoolValue
        case let (stringValue as String, flagStringValue as String):
            return stringValue == flagStringValue
        default:
            return false
        }
    }

    /// The strict property allowlist for minimal `$feature_flag_called` events. Everything else —
    /// other registered super properties, `$active_feature_flags`, the `$feature/<key>` enumeration,
    /// bootstrap enrichment — is stripped. Kept in sync with the cross-SDK minimal
    /// `$feature_flag_called` contract, plus the legacy option properties that capture V1 sends as options.
    private static let minimalFeatureFlagCalledProperties: Set<String> = [
        "$feature_flag",
        "$feature_flag_response",
        "$feature_flag_has_experiment",
        "$feature_flag_id",
        "$feature_flag_version",
        "$feature_flag_reason",
        "$feature_flag_request_id",
        "$feature_flag_evaluated_at",
        "$feature_flag_error",
        "locally_evaluated",
        "$groups",
        "$process_person_profile",
        // The allowlist keeps these ingestion inputs whether or not the event is cookieless. Ingestion skips GeoIP
        // enrichment for an event that carries $geoip_disable. It takes $ip from the request only when the event has none.
        // A cookieless event needs the others to get the same distinct id and session as the user's other events.
        "$geoip_disable",
        "$ip",
        "$raw_user_agent",
        "$host",
        "$timezone",
        "$cookieless_extra",
        // Legacy option properties, e.g. registered as super properties, so they still become options.
        "$cookieless_mode",
        "$ignore_sent_at",
        "$product_tour_id",
        "$session_id",
        "$lib",
        "$lib_version",
        // These are mobile's analog to python's $os, $os_version and $python_runtime. They keep OS- and app-version breakdowns working.
        "$os_name",
        "$os_version",
        "$app_version",
        // Sessions v2 stores a session's initial device properties and entry URL from the session's first event.
        // That event can be a minimal flag call. iOS sets only $device_type itself. Apps can register the others.
        "$device_type",
        "$browser",
        "$browser_version",
        "$os",
        "$viewport_width",
        "$viewport_height",
        "$current_url",
        "$pathname",
        // Session attribution: web analytics reads session-initial attribution from the first event
        // in a session, which can be a minimized $feature_flag_called. iOS doesn't register these
        // itself, but apps can via register(). The full $referrer is intentionally excluded.
        // The campaign params match posthog-js's MINIMAL_FLAG_CALLED_EVENT_CAMPAIGN_PROPERTIES.
        "$referring_domain",
        "utm_source",
        "utm_medium",
        "utm_campaign",
        "utm_content",
        "utm_term",
        "gad_source",
        "mc_cid",
        "gclid",
        "gclsrc",
        "dclid",
        "gbraid",
        "wbraid",
        "fbclid",
        "msclkid",
        "twclid",
        "li_fat_id",
        "igshid",
        "ttclid",
        "rdt_cid",
        "epik",
        "qclid",
        "sccid",
        "oppref",
        "bfcid",
        "irclid",
        "_kx",
        // Forward-looking cross-SDK contract entries: not produced by buildProperties for
        // $feature_flag_called on iOS today ($device_id is added later by PostHogApi on the
        // /flags request only; $window_id is snapshot-only). Kept so the allowlist matches the
        // shared contract as those signals land.
        "$window_id",
        "$device_id",
        "$is_server",
        "$release_id",
    ]

    private func reportFeatureFlagCalled(flagKey: String, flagValue: Any?) {
        if remoteConfig == nil {
            return
        }
        // Capture drops the event while opted out, so marking the flag as reported would suppress it after opt in.
        if isOptOutState() {
            return
        }
        var shouldCapture = true

        flagCallReportedLock.withLock {
            var values = flagCallReported[flagKey] ?? []

            for value in values {
                if flagValuesEqual(value, flagValue) {
                    shouldCapture = false
                    break
                }
            }

            if shouldCapture {
                values.append(flagValue)
                flagCallReported[flagKey] = values
            }
        }

        if shouldCapture {
            let requestId = remoteConfig?.lastRequestId ?? ""
            let evaluatedAt = remoteConfig?.lastEvaluatedAt
            let details = remoteConfig?.getFeatureFlagDetails(flagKey)
            // Unknown until the flags response explicitly reports it; any missing signal → full event.
            var hasExperiment: Bool?

            var properties: [String: Any] = [
                "$feature_flag": flagKey,
                "$feature_flag_response": flagValue ?? NSNull(),
                "$feature_flag_request_id": requestId,
            ]

            if let evaluatedAt {
                properties["$feature_flag_evaluated_at"] = evaluatedAt
            }

            if let errors = remoteConfig?.getFeatureFlagErrors(flagKey), !errors.isEmpty {
                properties["$feature_flag_error"] = errors.joined(separator: ",")
            }

            if let details = details as? [String: Any] {
                if let reason = details["reason"] as? [String: Any] {
                    properties["$feature_flag_reason"] = reason["description"] ?? NSNull()
                }

                if let metadata = details["metadata"] as? [String: Any] {
                    properties["$feature_flag_id"] = metadata["id"] ?? NSNull()
                    properties["$feature_flag_version"] = metadata["version"] ?? NSNull()
                    if let flagHasExperiment = metadata["has_experiment"] as? Bool {
                        properties["$feature_flag_has_experiment"] = flagHasExperiment
                        hasExperiment = flagHasExperiment
                    }
                }
            }

            if let bootstrapMetadata = remoteConfig?.getBootstrapCallMetadata(flagKey) {
                properties["$feature_flag_bootstrapped_response"] = bootstrapMetadata.response

                if let bootstrappedPayload = bootstrapMetadata.payload {
                    properties["$feature_flag_bootstrapped_payload"] = bootstrappedPayload
                }

                properties["$used_bootstrap_value"] = bootstrapMetadata.usedBootstrapValue
            }

            // Emit the minimal shape only when the server gate is on and the flag verifiably has no
            // experiment. Experiment-linked flags keep the full envelope for exposure analysis.
            let sendMinimalEvent = remoteConfig?.sendMinimalFlagCalledEvents == true && hasExperiment == false

            captureInternal(
                "$feature_flag_called",
                properties: properties,
                propertyAllowlist: sendMinimalEvent ? PostHogSDK.minimalFeatureFlagCalledProperties : nil
            )
        }
    }

    /// Whether `setup` has completed, without logging when it hasn't.
    var isSetUp: Bool {
        setupLock.withLock { enabled }
    }

    private func isEnabled() -> Bool {
        let enabled = setupLock.withLock { self.enabled }
        if !enabled {
            hedgeLog("PostHog method was called without `setup` being complete. Call wil be ignored.")
        }
        return enabled
    }

    /// Opts the current user back into data capture.
    ///
    /// This persists the opt-in state, unless opt-out persistence is disabled, and installs
    /// integrations that were disabled while opted out. Session replay restarts in a new session if the app
    /// wanted it on at `optOut()`: `config.sessionReplay` is enabled or `startSessionRecording()` was called,
    /// and `stopSessionRecording()` wasn't called after. Sampling, linked flags and event triggers apply
    /// again to the new session.
    ///
    /// A feature flag read while opted out doesn't send `$feature_flag_called`, and opting in doesn't send it later.
    /// Read the flag again after `optIn()` to record the exposure.
    @objc public func optIn() {
        if !isEnabled() {
            return
        }

        // The consent decision, its write and the integration transition run as one setupLock section,
        // so a concurrent optOut() can't land between them and leave integrations out of step with consent.
        // setupLock is taken before optOutLock, the same order setup() uses.
        let didOptIn = withSetupLockAndDeferredReplayNotifications { () -> Bool in
            // close() may have run since the check above
            guard enabled, _config.optOut else {
                return false
            }

            let config = _config
            optOutLock.withLock {
                config.optOut = false
                if config.persistOptOut {
                    storage?.setBool(forKey: .optOut, contents: false)
                }
            }

            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                replayNetworkLifecycle.recordOptIn(
                    remoteConfig: _remoteConfig?.getRemoteConfig(),
                    isReplayActive: false
                ).deliver()
                // Replay restarts in a new session (a no-op under React Native, which owns the session id)
                if startSessionRecordingOnOptIn {
                    sessionManager.startSession()
                }
            #endif
            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                if !startSessionRecordingOnOptIn {
                    // install() starts recording; suppress reconcile while undoing it so an earlier
                    // stopSessionRecording() keeps explicitlyStopped and its generations intact.
                    replayNetworkLifecycle.withReconcileSuppressed {
                        installIntegrations()
                        replayIntegration?.stop()
                    }
                } else {
                    installIntegrations()
                    if !config.sessionReplay {
                        // A recording the app started itself isn't part of the configured integrations
                        installReplayIntegration()
                    }
                }
            #else
                installIntegrations()
            #endif
            // Start the buffer for this run, then notify the freshly installed crash writer of the
            // current context and any buffered steps (the buffer survives opt-out, so steps may exist).
            createExceptionStepsBufferIfNeeded()
            notifyContextDidChange()
            notifyExceptionStepsDidChange()
            return true
        }

        guard didOptIn else {
            return
        }

        pushSubscriptionHandler?.onOptIn()

        #if os(iOS)
            // A prior logout unregister cleared the push token; opt-in re-installs the subscription
            // integration above but that alone doesn't refetch the token. Re-request it so the
            // redelivered token re-registers this device, re-arming push without an app restart (#746).
            // Gate on the same conditions that install the subscription integration: auto-capture and
            // swizzling. Without swizzling the integration is skipped, so refetching would fire the host's
            // APNs lifecycle with no observer to forward the token.
            if config.capturePushNotificationSubscriptions, config.enableSwizzling {
                PostHogPushNotificationSubscriptionIntegration.requestTokenRefresh()
            }
        #endif
    }

    /// Opts the current user out of data capture.
    ///
    /// This persists the opt-out state, unless opt-out persistence is disabled, stops integrations,
    /// and causes future capture calls to be ignored.
    /// It also unregisters this device's push subscription, so Workflows stop sending it notifications.
    /// The device token itself is kept, so `optIn()` resubscribes this device on its own — on the next
    /// `flush()` or launch at the latest — with no further call from the app.
    @objc public func optOut() {
        if !isEnabled() {
            return
        }

        // Same atomic section as optIn()
        let didOptOut = withSetupLockAndDeferredReplayNotifications { () -> Bool in
            guard enabled, !_config.optOut else {
                return false
            }

            let config = _config
            optOutLock.withLock {
                config.optOut = true
                if config.persistOptOut {
                    storage?.setBool(forKey: .optOut, contents: true)
                }
            }

            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                replayNetworkLifecycle.recordOptOut(
                    remoteConfig: _remoteConfig?.getRemoteConfig()
                ).deliver()
            #endif
            uninstallIntegrations()
            #if os(iOS)
                remoteConfig?.forgetSessionRecordingScreen()
            #endif
            return true
        }

        if didOptOut {
            pushSubscriptionHandler?.onOptOut()
        }
    }

    /// Returns whether this SDK instance is currently opted out.
    ///
    /// - Returns: `true` when opted out or when the SDK is not set up.
    @objc public func isOptOut() -> Bool {
        if !isEnabled() {
            return true
        }

        return config.optOut
    }

    /// Shuts down this SDK instance and clears its in-memory state.
    ///
    /// Starts sending queued events, AI events, session replay snapshots, and logs (up to one batch each) and returns without
    /// waiting for delivery. Anything not sent, for example while offline, stays on disk and is sent after the next
    /// setup. Integrations are uninstalled, and this instance must be set up again before reuse.
    @objc public func close() {
        if !isEnabled() {
            return
        }

        withSetupLockAndDeferredReplayNotifications {
            enabled = false
            wrapperSendLock.withLock { setupGeneration += 1 }
            featureFlagsListenersLock.withLock {
                featureFlagsSetupGeneration += 1
                lastFeatureFlagsLoaded = nil
            }
            featureFlagsLoadedToken = nil
            pushRemoteConfigToken = nil
            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                remoteConfigNetworkLifecycleTokens = []
            #endif
            PostHogSDK.projectTokens.remove(config.projectToken)

            queue?.flush()
            aiQueue?.flush()
            replayQueue?.flush()
            logsQueue?.flush()

            queue?.stop()
            replayQueue?.stop()
            logsQueue?.stop()
            aiQueue?.stop()

            queue = nil
            replayQueue = nil
            logsQueue = nil
            aiQueue = nil
            pushSubscriptionHandler = nil
            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                startSessionRecordingOnOptIn = true
                _sessionReplayMinimumDurationOverride = nil
            #endif
            replayDebugPropertiesLock.withLock {
                lastReplayDebugPropertiesAt = nil
                hasOutstandingReplayDebugClaim = false
            }
            // Closing ends the run: clear the buffer, which publishes empty steps so the integration
            // drops them from customData. Nil the reference so later adds no-op. (reset()/identify keep it.)
            let bufferToClear = exceptionStepsBuffer
            exceptionStepsBuffer = nil
            bufferToClear?.clear()
            config.storageManager?.reset(keepAnonymousId: config.reuseAnonymousId)
            config.storageManager = nil
            remoteConfig = nil
            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                replayNetworkLifecycle.recordClose().deliver()
            #endif
            storage = nil
            #if !os(watchOS)
                self.reachability?.stopNotifier()
                reachability = nil
            #endif
            flagCallReportedLock.withLock {
                flagCallReported.removeAll()
            }
            context = nil
            sessionManager.endSession()
            didEnterBackgroundToken = nil
            remoteConfigRetryTokens = []
            logger = nil
            toggleHedgeLog(false)

            uninstallIntegrations()
            config = PostHogConfig(projectToken: "")
        }
        // Outside setupLock to avoid lock-ordering coupling between
        // setupLock and lastScreenLock.
        lastScreenLock.withLock { _lastScreenName = nil }
        appLanguageLock.withLock { appLanguageOverride = nil }
    }

    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
        /**
         Starts session recording.

         This method will have no effect if PostHog is not enabled, or if session replay is disabled in your project settings.

         Ingestion controls are not overridden when calling this method. The recording will not start if:
         - The session is not sampled,
         - Event triggers are configured and have not been activated for the current session.

         ## Note:
         - Calling this method will resume the current session or create a new one if it doesn't exist
         - With `config.sessionReplay = false`, recording started here continues into new sessions until `stopSessionRecording()` is called
         */
        @objc(startSessionRecording)
        public func startSessionRecording() {
            startSessionRecording(resumeCurrent: true)
        }

        /**
         Starts session recording.

         This method will have no effect if PostHog is not enabled, or if session replay is disabled in your project settings.

         Ingestion controls are not overridden when calling this method. The recording will not start if:
         - The session is not sampled,
         - Event triggers are configured and have not been activated for the current session.

         Under React Native, a call also lifts the hold an earlier `stopSessionRecording()` put on automatic
         starts, even when the call itself can't start recording yet.

         - Parameter resumeCurrent:
            Whether to resume recording of current session (true) or start a new session (false).
         */
        @objc(startSessionRecordingWithResumeCurrent:)
        public func startSessionRecording(resumeCurrent: Bool) {
            if !isEnabled() {
                return
            }

            if isOptOutState() {
                return
            }

            // The intent and the start it describes run as one setupLock section, so a concurrent
            // stopSessionRecording() lands wholly before or after it and the two stay in step.
            withSetupLockAndDeferredReplayNotifications {
                // Re-checked under the lock in case optOut() or close() ran since the checks above.
                // Recorded before the gates below, which can hold the start (e.g. an event trigger).
                guard enabled, !_config.optOut else { return }
                startSessionRecordingOnOptIn = true
                replayNetworkLifecycle.recordExplicitStart(
                    remoteConfig: _remoteConfig?.getRemoteConfig(),
                    isReplayActive: isSessionReplayActiveLocked()
                ).deliver()

                // replay integration was not previously installed (probably disabled in config), attempt to install it
                installReplayIntegration()

                guard let replayIntegration else {
                    return
                }

                // An explicit start request means the app wants recording: lift the last explicit stop
                // before the guards below, so a refused request doesn't leave later starts blocked.
                replayIntegration.clearExplicitStop()

                if resumeCurrent, replayIntegration.isActive() {
                    // nothing to resume, already active
                    return
                }

                guard let remoteConfig, remoteConfig.isSessionReplayFlagActive() else {
                    return hedgeLog("Could not start recording. Session replay feature flag is disabled.")
                }

                guard (resumeCurrent
                    ? sessionManager.getSessionId()
                    : sessionManager.getNextSessionId()) != nil
                else {
                    return hedgeLog("Could not start recording. Missing session id.")
                }

                replayIntegration.start()
            }
        }

        /**
         Stops the current session recording if one is in progress.

         With `config.sessionReplay = false`, this also cancels a pending `startSessionRecording()` call, so
         remote config loads, event triggers and session changes will not start recording until the app
         calls `startSessionRecording()` again. Under React Native, where the JS layer drives recording, this
         holds whatever `config.sessionReplay` is. Otherwise remote config loads, trigger group events and
         feature flag reloads don't restart it either; a matched event trigger can. A later `optOut()` and
         `optIn()` don't restart it either. While opted out this method is ignored.

         Stopping also starts a best-effort, asynchronous flush of replay snapshots already recorded instead of
         waiting for the next scheduled flush. Normal buffering and delivery limits still apply: snapshots can be
         held back, for example because the session is shorter than the minimum duration, and a large backlog is
         sent over more than one flush.

         This method will have no effect if PostHog is not enabled
         */
        @objc public func stopSessionRecording() {
            if !isEnabled() {
                return
            }

            // A stop while opted out is ignored, like a start. Same atomic section as startSessionRecording()
            let hadIntegration = withSetupLockAndDeferredReplayNotifications { () -> Bool in
                guard enabled, !_config.optOut else { return false }
                startSessionRecordingOnOptIn = false
                replayNetworkLifecycle.recordExplicitStop(
                    remoteConfig: _remoteConfig?.getRemoteConfig()
                ).deliver()
                guard let replayIntegration = _replayIntegration else { return false }
                replayIntegration.stop()
                return true
            }
            if hadIntegration {
                replayQueue?.flush()
            }
        }

        /// Captures the current native window for a first-party wrapper SDK
        /// (e.g. posthog-flutter) that drives session-replay capture on its own
        /// cadence. Not for app use — it shares snapshot state with the normal
        /// timer-driven capture. Returns true when an image is captured and enqueued
        /// for asynchronous masking; returns false when capture cannot be enqueued.
        ///
        /// Flutter treats true as a started bridge episode. A rare allocation failure
        /// during later masking can still drop that frame after Flutter sees success.
        /// The frame is dropped safely, never sent unmasked. Keep masking off main and
        /// this synchronous contract for now; revisit final-result reporting if the
        /// missed opening frame becomes a practical problem.
        ///
        /// Pass [episodeFirstFrame] until the episode's first frame has been
        /// enqueued (returned true) — not just on the first attempt: it
        /// renders with `afterScreenUpdates` so a freshly-presented screen
        /// isn't captured black, and re-arms the per-window meta and dedup
        /// hash, so a retried opening frame keeps its reset. Drop it for
        /// steady-state frames (it flickers secure fields).
        ///
        /// Prefer the main thread. An off-main call blocks on a synchronous
        /// main-queue hop for the duration of the capture, so it must not come
        /// from a queue the main thread can be waiting on.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) @discardableResult public func captureSessionReplaySnapshot(
            episodeFirstFrame: Bool
        ) -> Bool {
            if !isEnabled() {
                return false
            }

            return replayIntegration?.captureBridgeSnapshot(episodeFirstFrame: episodeFirstFrame) ?? false
        }

        /// The per-event replay debug map (`$recording_status`, `$sdk_debug_replay_*`) that first-party
        /// wrappers merge into events they build themselves; empty when replay is not installed.
        /// While replay is off, only `$recording_status` is returned.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func sessionReplayDebugProperties() -> [String: Any] {
            replayIntegration?.debugProperties() ?? [:]
        }

        /// The session replay mask flags that capture applies now: each local flag, or the project's
        /// mobile masking setting from remote config when that turns the mask on.
        /// Keys: `maskAllTextInputs`, `maskAllImages`. When replay is not installed, resolves the local flags against the cached remote config.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func sessionReplayResolvedMasking() -> [String: Bool] {
            if let resolved = replayIntegration?.resolvedMasking() {
                return ["maskAllTextInputs": resolved.maskAllTextInputs, "maskAllImages": resolved.maskAllImages]
            }
            let resolved = PostHogRemoteMasking.resolve(
                local: (config.sessionReplayConfig.maskAllTextInputs, config.sessionReplayConfig.maskAllImages),
                remote: PostHogRemoteMasking.parse(from: remoteConfig?.getRemoteConfig())
            )
            return ["maskAllTextInputs": resolved.maskAllTextInputs, "maskAllImages": resolved.maskAllImages]
        }

        /// Whether the project's remote config enables network timing capture for session replay
        /// (`capturePerformance.network_timing`). First-party wrappers that record network samples
        /// themselves read this, because they turn `captureNetworkTelemetry` off and so install no
        /// network plugin. Does not read the local `captureNetworkTelemetry` flag.
        /// Returns false when no remote config is cached.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func isSessionReplayNetworkTimingEnabledRemotely() -> Bool {
            PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: remoteConfig?.getRemoteConfig())
        }

        /// Whether the project's remote config enables network header capture for session replay
        /// (`sessionRecording.networkPayloadCapture.recordHeaders`). Does not read the local
        /// `captureNetworkHeaders` flag. Returns `false` when no remote config is cached or the value
        /// is not the JSON boolean `true`.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func isSessionReplayNetworkHeadersEnabledRemotely() -> Bool {
            PostHogRemoteNetworkPayloadCapture.parse(from: remoteConfig?.getRemoteConfig()).recordHeaders
        }

        /// Whether the project's remote config enables network body capture for session replay
        /// (`sessionRecording.networkPayloadCapture.recordBody`). Does not read the local
        /// `captureNetworkBodies` flag. Returns `false` when no remote config is cached or the value
        /// is not the JSON boolean `true`.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func isSessionReplayNetworkBodiesEnabledRemotely() -> Bool {
            PostHogRemoteNetworkPayloadCapture.parse(from: remoteConfig?.getRemoteConfig()).recordBody
        }

        /// Returns the current session replay network capture state and generation counters, reconciling
        /// against live replay and remote config state.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func sessionReplayNetworkCaptureState() -> PostHogSessionReplayNetworkCaptureState {
            replayNetworkLifecycle.reconcile(postHog: self)
        }

        /// Subscribes to live changes in `PostHogSessionReplayNetworkCaptureState`.
        ///
        /// SPI, not public API: no stability guarantees.
        ///
        /// - Parameter listener: Callback invoked with each new state snapshot.
        /// - Returns: An idempotent unsubscribe closure.
        @_spi(PostHogInternal) public func onSessionReplayNetworkCaptureStateChanged(
            _ listener: @escaping @Sendable (PostHogSessionReplayNetworkCaptureState) -> Void
        ) -> (@Sendable () -> Void) {
            replayNetworkLifecycle.subscribeToStateChanges(listener)
        }

        /// Validates a wrapper-captured `rrweb/network@1` request entry against current replay state,
        /// generation counters, and remote payload toggles, then emits it as a `$snapshot` event.
        ///
        /// Pass `startHeadersDisableGeneration` and `startBodyDisableGeneration` from
        /// `PostHogSessionReplayNetworkCaptureState` when the request started to enforce
        /// `true -> false -> true` toggle invalidation across the bridge.
        ///
        /// SPI, not public API: no stability guarantees.
        ///
        /// - Parameters:
        ///   - requestItem: Cleaned request payload dictionary to place in `payload.requests`.
        ///   - timestamp: Request start timestamp used for the replay record and `$snapshot` event.
        ///   - sessionId: Optional session ID associated with the request; defaults to the current session ID.
        ///   - startMirrorState: Replay state mirrored on the wrapper when the request started.
        ///   - startReplayActivationGeneration: Wrapper's activation generation when the request started.
        ///   - startStopGeneration: Wrapper's stop generation when the request started.
        ///   - startLifecycleGeneration: Wrapper's lifecycle generation when the request started.
        ///   - startHeadersDisableGeneration: Optional header disable generation captured when the request started.
        ///     When provided, headers are stripped if it no longer matches the current state.
        ///   - startBodyDisableGeneration: Optional body disable generation captured when the request started.
        ///     When provided, bodies are stripped if it no longer matches the current state.
        /// - Returns: `true` if the record passed the synchronous gate and was handed to replay capture.
        @_spi(PostHogInternal) @discardableResult public func captureWrapperReplayNetworkRecord(
            _ requestItem: [String: Any],
            timestamp: Date,
            sessionId: String? = nil,
            startMirrorState: PostHogWrapperNetworkStartMirrorState,
            startReplayActivationGeneration: Int? = nil,
            startStopGeneration: Int? = nil,
            startLifecycleGeneration: Int? = nil,
            startHeadersDisableGeneration: UInt64? = nil,
            startBodyDisableGeneration: UInt64? = nil
        ) -> Bool {
            replayNetworkLifecycle.validateAndCaptureWrapperRecord(
                requestItem,
                timestamp: timestamp,
                sessionId: sessionId,
                startMirrorState: startMirrorState,
                startReplayActivationGeneration: startReplayActivationGeneration,
                startStopGeneration: startStopGeneration,
                startLifecycleGeneration: startLifecycleGeneration,
                startHeadersDisableGeneration: startHeadersDisableGeneration,
                startBodyDisableGeneration: startBodyDisableGeneration,
                postHog: self
            )
        }

        struct ReplayNetworkInputs {
            let isSetUp: Bool
            let isOptOut: Bool
            let isReplayActive: Bool
            let remoteConfig: [String: Any]?
        }

        func snapshotReplayNetworkInputs() -> ReplayNetworkInputs {
            struct LockedSnapshot {
                let isSetUp: Bool
                let isOptOut: Bool
                let isReplayActive: Bool
                let remoteConfig: PostHogRemoteConfig?
            }
            let snapshot = setupLock.withLock {
                LockedSnapshot(
                    isSetUp: enabled,
                    isOptOut: enabled ? _config.optOut : true,
                    isReplayActive: isSessionReplayActiveLocked(),
                    remoteConfig: enabled ? _remoteConfig : nil
                )
            }
            return ReplayNetworkInputs(
                isSetUp: snapshot.isSetUp,
                isOptOut: snapshot.isOptOut,
                isReplayActive: snapshot.isReplayActive,
                remoteConfig: snapshot.remoteConfig?.getRemoteConfig()
            )
        }

        private func isSessionReplayActiveLocked() -> Bool {
            guard enabled, !_config.optOut else {
                return false
            }
            return isSessionReplayActive(replayIntegration: _replayIntegration, remoteConfig: _remoteConfig)
        }

        private func isSessionReplayActive(
            replayIntegration: PostHogReplayIntegration?,
            remoteConfig: PostHogRemoteConfig?
        ) -> Bool {
            guard let replayIntegration, let remoteConfig else {
                return false
            }
            return replayIntegration.isActive()
                && !sessionManager.getSessionId(readOnly: true).isNilOrEmpty
                && remoteConfig.isSessionReplayFlagActive()
        }

        /// Overrides the minimum duration the replay buffer holds a session for, for first-party wrappers
        /// that evaluate trigger groups themselves. `0` means no minimum, `nil` goes back to the remote
        /// config value, and a negative value is ignored. Takes effect at once and survives session changes.
        ///
        /// SPI, not public API: no stability guarantees.
        @_spi(PostHogInternal) public func setSessionReplayMinimumDuration(_ milliseconds: Int?) {
            if !isEnabled() {
                return
            }

            if let milliseconds, milliseconds < 0 {
                hedgeLog("[Session Replay] Ignoring negative minimum duration \(milliseconds)ms.")
                return
            }
            onMinimumDurationCheckedForTesting?()
            let integration = setupLock.withLock { () -> PostHogReplayIntegration? in
                // close() can land after the check above; its cleared override must stay cleared.
                guard enabled else { return nil }
                _sessionReplayMinimumDurationOverride = milliseconds.map { TimeInterval($0) / 1_000.0 }
                return _replayIntegration
            }
            integration?.minimumDurationOverrideDidChange()
        }
    #endif

    /// Creates and sets up an additional SDK instance.
    ///
    /// - Parameter config: Configuration for the new instance.
    /// - Returns: A configured `PostHogSDK` instance.
    @objc public static func with(_ config: PostHogConfig) -> PostHogSDK {
        let postHog = PostHogSDK(config)
        postHog.setup(config)
        return postHog
    }

    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
        /// Returns whether session replay is currently recording.
        ///
        /// - Returns: `true` only when replay is active, a session ID exists, and remote config allows recording.
        @objc public func isSessionReplayActive() -> Bool {
            if !isEnabled() {
                return false
            }

            return isSessionReplayActive(replayIntegration: replayIntegration, remoteConfig: remoteConfig)
        }
    #endif

    #if os(iOS) || targetEnvironment(macCatalyst)
        /// Returns whether UIKit or SwiftUI element autocapture is enabled in local state.
        ///
        /// - Returns: `true` when the SDK is set up and either interaction autocapture option is enabled.
        ///   This does not verify that the swizzling-backed integration was installed.
        @objc public func isAutocaptureActive() -> Bool {
            isEnabled() && (config.captureElementInteractions || config.captureSwiftUIElementInteractions)
        }

        /// Returns whether rage click autocapture is enabled in local state.
        ///
        /// - Returns: `true` when the SDK is set up and rage click detection is enabled.
        ///   This does not verify that the swizzling-backed integration was installed.
        @objc public func isRageClickActive() -> Bool {
            isEnabled() && config.rageClickConfig.enabled
        }
    #endif

    // MARK: - Error Tracking

    /// Capture a Swift Error or NSError
    ///
    /// Captures an error as a `$exception` event with full stack trace and error chain information.
    /// The error will be marked as handled by default.
    ///
    /// Example:
    /// ```swift
    /// do {
    ///     try FileManager.default.removeItem(at: badFileUrl)
    /// } catch {
    ///     PostHogSDK.shared.captureException(error)
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - error: The error to capture (can be any Error or NSError)
    ///   - properties: Optional additional properties to attach to the event
    ///   - options: Optional settings that tell PostHog how to process the `$exception` event,
    ///     sent apart from its properties. Known keys are `process_person_profile` (`Bool`),
    ///     `cookieless_mode` (`Bool`), `disable_skew_correction` (`Bool`) and `product_tour_id`
    ///     (`String`), as described on
    ///     `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`.
    ///     An option wins over its legacy `$process_person_profile`, `$cookieless_mode`,
    ///     `$ignore_sent_at` or `$product_tour_id` property. `beforeSend` can change them through
    ///     `PostHogEvent.options`.
    ///
    @objc(captureExceptionWithError:properties:options:)
    public func captureException(
        _ error: Error,
        properties: [String: Any]? = nil,
        options: [String: Any]? = nil
    ) {
        guard isEnabled() else { return }

        // Read in the public entry point itself; see `captureError(_:properties:options:callerStack:)`
        let callerStack = Array(Thread.callStackReturnAddresses.dropFirst())
        captureError(error, properties: properties, options: options, callerStack: callerStack)
    }

    // A separate Swift name keeps this out of Swift overload resolution.

    /// Capture a Swift Error or NSError from Objective-C
    ///
    /// - Parameters:
    ///   - error: The error to capture (can be any Error or NSError)
    ///   - properties: Optional additional properties to attach to the event
    ///
    @available(swift, obsoleted: 1.0, message: "Use captureException(_:properties:options:) instead")
    @objc(captureExceptionWithError:properties:)
    public func captureExceptionObjC(_ error: Error, properties: [String: Any]?) {
        guard isEnabled() else { return }

        let callerStack = Array(Thread.callStackReturnAddresses.dropFirst())
        captureError(error, properties: properties, options: nil, callerStack: callerStack)
    }

    /// Capture a Swift Error or NSError without additional properties
    ///
    /// Convenience overload for Objective-C callers so `properties:` doesn't need to be passed as `nil`.
    ///
    /// - Parameter error: The error to capture (can be any Error or NSError)
    ///
    @objc(captureExceptionWithError:)
    public func captureException(
        _ error: Error
    ) {
        guard isEnabled() else { return }

        let callerStack = Array(Thread.callStackReturnAddresses.dropFirst())
        captureError(error, properties: nil, options: nil, callerStack: callerStack)
    }

    /// Capture an NSException
    ///
    /// Captures an NSException as a `$exception` event with full stack trace.
    /// This is useful for Objective-C code that uses NSException.
    ///
    /// Example:
    /// ```objc
    /// @try {
    ///     [self riskyOperation];
    /// } @catch (NSException *exception) {
    ///     [[PostHogSDK shared] captureExceptionWithNSException:exception properties:nil];
    /// }
    /// ```
    ///
    /// - Parameters:
    ///   - exception: The NSException to capture
    ///   - properties: Optional additional properties to attach to the event
    ///   - options: Optional settings that tell PostHog how to process the `$exception` event,
    ///     sent apart from its properties. Known keys are `process_person_profile` (`Bool`),
    ///     `cookieless_mode` (`Bool`), `disable_skew_correction` (`Bool`) and `product_tour_id`
    ///     (`String`), as described on
    ///     `capture(_:distinctId:properties:userProperties:userPropertiesSetOnce:groups:timestamp:options:)`.
    ///     An option wins over its legacy `$process_person_profile`, `$cookieless_mode`,
    ///     `$ignore_sent_at` or `$product_tour_id` property. `beforeSend` can change them through
    ///     `PostHogEvent.options`.
    ///
    @objc(captureExceptionWithNSException:properties:options:)
    public func captureException(
        _ exception: NSException,
        properties: [String: Any]? = nil,
        options: [String: Any]? = nil
    ) {
        guard isEnabled() else { return }

        let callerStack = Array(Thread.callStackReturnAddresses.dropFirst())
        captureNSException(exception, properties: properties, options: options, callerStack: callerStack)
    }

    // A separate Swift name keeps this out of Swift overload resolution.

    /// Capture an NSException from Objective-C
    ///
    /// - Parameters:
    ///   - exception: The NSException to capture
    ///   - properties: Optional additional properties to attach to the event
    ///
    @available(swift, obsoleted: 1.0, message: "Use captureException(_:properties:options:) instead")
    @objc(captureExceptionWithNSException:properties:)
    public func captureExceptionObjC(_ exception: NSException, properties: [String: Any]?) {
        guard isEnabled() else { return }

        let callerStack = Array(Thread.callStackReturnAddresses.dropFirst())
        captureNSException(exception, properties: properties, options: nil, callerStack: callerStack)
    }

    /// Capture an NSException without additional properties
    ///
    /// Convenience overload for Objective-C callers so `properties:` doesn't need to be passed as `nil`.
    ///
    /// - Parameter exception: The NSException to capture
    ///
    @objc(captureExceptionWithNSException:)
    public func captureException(
        _ exception: NSException
    ) {
        guard isEnabled() else { return }

        let callerStack = Array(Thread.callStackReturnAddresses.dropFirst())
        captureNSException(exception, properties: nil, options: nil, callerStack: callerStack)
    }

    /// Captures a handled error with the caller's stack.
    ///
    /// Every public `captureException`/`captureExceptionObjC` overload reads `Thread.callStackReturnAddresses`
    /// in its own body and drops index 0 (its own frame), so the trace starts at the app's call site. The SDK's
    /// frames can't be recognized afterwards: when the SDK is statically linked they share the app's binary,
    /// and stripped release builds have no symbol names. Don't move that read into a helper or route one
    /// overload through another, as either adds an SDK frame above the caller.
    private func captureError(
        _ error: Error,
        properties: [String: Any]?,
        options: [String: Any]?,
        callerStack: [NSNumber]
    ) {
        let errorProperties = PostHogExceptionProcessor.errorToProperties(
            error,
            handled: true,
            config: config.errorTrackingConfig,
            callerStack: callerStack
        )

        captureExceptionEvent(errorProperties, additionalProperties: properties, options: options)
    }

    /// Captures a handled NSException; `callerStack` is only used when the exception was never raised.
    /// See `captureError(_:properties:options:callerStack:)`.
    private func captureNSException(
        _ exception: NSException,
        properties: [String: Any]?,
        options: [String: Any]?,
        callerStack: [NSNumber]
    ) {
        let exceptionProperties = PostHogExceptionProcessor.exceptionToProperties(
            exception,
            handled: true,
            config: config.errorTrackingConfig,
            callerStack: callerStack
        )

        captureExceptionEvent(exceptionProperties, additionalProperties: properties, options: options)
    }

    /// Record an exception step (breadcrumb-style context record).
    ///
    /// Steps accumulate in a session-scoped buffer and are attached to **every** captured `$exception`
    /// as `$exception_steps`, giving the error tracking UI a timeline of recent activity before each
    /// error. The buffer is not cleared by a capture — it rotates only by byte-budget eviction and is
    /// cleared on a clean launch or `close()`. On a fatal crash the buffered steps are persisted with
    /// the crash context and attached to the crash `$exception` reported on the next launch.
    ///
    /// Reserved keys `$message` and `$timestamp` are stripped from `properties` — the SDK sets the
    /// canonical values. The `$timestamp` is captured at call time so the timeline stays accurate.
    /// This method never throws and never blocks; a failed step is silently skipped.
    ///
    /// Example:
    /// ```swift
    /// PostHogSDK.shared.addExceptionStep("User tapped Checkout", properties: ["screen": "cart"])
    /// ```
    ///
    /// - Parameters:
    ///   - message: A short, non-empty description of what happened. Empty messages are ignored.
    ///   - properties: Optional additional context to attach to the step.
    ///
    @objc(addExceptionStep:properties:)
    public func addExceptionStep(_ message: String, properties: [String: Any]? = nil) {
        guard isEnabled(), !isOptOutState() else { return }

        guard config.errorTrackingConfig.exceptionSteps.enabled else {
            hedgeLog("addExceptionStep called but exception steps are disabled, ignoring")
            return
        }

        guard !message.isEmpty else {
            hedgeLog("addExceptionStep called with an empty message, ignoring")
            return
        }

        guard let buffer = exceptionStepsBuffer else { return }

        // Strip reserved keys from caller-supplied properties — the SDK owns $message/$timestamp.
        var step: [String: Any] = [:]
        if let properties {
            for (key, value) in properties {
                if key == PostHogExceptionStepFields.message || key == PostHogExceptionStepFields.timestamp {
                    hedgeLog("addExceptionStep: reserved key \(key) in properties is ignored")
                    continue
                }
                step[key] = value
            }
        }
        step[PostHogExceptionStepFields.message] = message
        step[PostHogExceptionStepFields.timestamp] = toISO8601String(now())

        buffer.add(step)
    }

    /// Record an exception step without additional properties.
    ///
    /// Convenience overload for Objective-C callers so `properties:` doesn't need to be passed as `nil`.
    ///
    /// - Parameter message: A short, non-empty description of what happened.
    ///
    @objc(addExceptionStep:)
    public func addExceptionStep(_ message: String) {
        addExceptionStep(message, properties: nil)
    }

    /// Create the steps buffer once. Steps recorded this run are kept in memory for non-fatal
    /// exceptions; on every change the buffer publishes them via `onExceptionStepsChanged`, which the
    /// error-tracking integration mirrors into the crash reporter's `customData`.
    ///
    /// Must be called under `setupLock`: the create/nil transitions of `exceptionStepsBuffer` (here and
    /// in `close()`) are confined to it, which keeps this check-then-act atomic against them.
    private func createExceptionStepsBufferIfNeeded() {
        guard exceptionStepsBuffer == nil else { return }
        exceptionStepsBuffer = PostHogExceptionStepsBuffer(
            maxBytes: config.errorTrackingConfig.exceptionSteps.maxBytes,
            onStepsChanged: { [weak self] steps in self?.onExceptionStepsChanged.invoke(steps) }
        )
    }

    /// The session-scoped buffered steps to attach to an exception, or `nil` when disabled or empty.
    private var attachableExceptionSteps: [[String: Any]]? {
        guard config.errorTrackingConfig.exceptionSteps.enabled,
              let buffer = exceptionStepsBuffer
        else { return nil }
        let steps = buffer.getAttachable()
        return steps.isEmpty ? nil : steps
    }

    // $exception_level and $exception_source stay overridable: captureException has no other way to set
    // the level, and posthog-android and posthog-js also let caller properties win for these keys
    private static let reservedExceptionPropertyKeys: Set<String> = [
        "$exception_list",
        "$debug_images",
    ]

    private func captureExceptionEvent(
        _ exceptionProperties: [String: Any],
        additionalProperties: [String: Any]?,
        options: [String: Any]?
    ) {
        var mergedProperties = exceptionProperties
        additionalProperties?.forEach { key, value in
            // These describe the captured exception itself, so caller properties can't override them
            guard !PostHogSDK.reservedExceptionPropertyKeys.contains(key) else { return }
            mergedProperties[key] = value
        }

        // ignoredExceptionTypes is enforced in captureInternal, the chokepoint for every $exception path
        capture("$exception", properties: mergedProperties, options: options)
    }

    private func installIntegrations() {
        guard installedIntegrations.isEmpty else {
            hedgeLog("Integrations already installed. Call uninstallIntegrations() first.")
            return
        }

        let integrations = config.getIntegrations()
        var installed: [PostHogIntegration] = []

        for integration in integrations {
            // Skip integrations that require swizzling when swizzling is disabled
            if integration.requiresSwizzling, !config.enableSwizzling {
                hedgeLog("Integration \(type(of: integration)) skipped. Integration requires swizzling but enableSwizzling is disabled in config")
                continue
            }

            if case let .skipped(reason) = integration.install(self) {
                hedgeLog("Integration \(type(of: integration)) skipped: \(reason)")
                continue
            }

            installed.append(integration)

            // TODO: Decouple these two integrations from PostHogSDK intance
            #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                if let replayIntegration = integration as? PostHogReplayIntegration {
                    self.replayIntegration = replayIntegration
                    reconcileReplayNetworkLifecycle()
                }
            #endif

            #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
                if let surveysIntegration = integration as? PostHogSurveyIntegration {
                    self.surveysIntegration = surveysIntegration
                }
            #endif

            hedgeLog("Integration \(type(of: integration)) installed")
        }

        installedIntegrations = installed
    }

    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
        private func installReplayIntegration() {
            guard replayIntegration == nil else { return }

            let integration = PostHogReplayIntegration()
            let installOutcome = integration.install(self)
            if case let .skipped(reason) = installOutcome {
                hedgeLog("Integration \(type(of: integration)) skipped: \(reason)")
                return
            }

            installedIntegrations.append(integration)
            replayIntegration = integration
            reconcileReplayNetworkLifecycle()
            // install() already ran start(), whose crash-context snapshot saw `replayIntegration == nil`
            // and stamped "disabled"; re-snapshot now that the property is set.
            notifyContextDidChange()

            hedgeLog("Integration \(type(of: integration)) installed")
        }
    #endif

    /// Callable from any thread (e.g. the main-queue `onRemoteConfigLoaded` callback), so the
    /// mutation runs under `setupLock` like every other `installedIntegrations` access.
    func removeIntegration(_ integration: PostHogIntegration) {
        let id = ObjectIdentifier(integration)
        let removed = setupLock.withLock { () -> Bool in
            // A stale instance, e.g. replaced by opt-out and opt-in, must not uninstall: it would clear the
            // process-wide install state its replacement holds.
            guard installedIntegrations.contains(where: { ObjectIdentifier($0) == id }) else { return false }
            integration.uninstall(self)
            installedIntegrations.removeAll { ObjectIdentifier($0) == id }
            return true
        }
        if removed {
            hedgeLog("Integration \(type(of: integration)) removed")
        }
    }

    /// Runs `body` under `setupLock` if `integration` is still installed, so setup, opt-in, opt-out and close
    /// can't change the integration or this instance while it runs.
    func runIfInstalled(_ integration: PostHogIntegration, _ body: () -> Void) {
        let id = ObjectIdentifier(integration)
        setupLock.withLock {
            guard installedIntegrations.contains(where: { ObjectIdentifier($0) == id }) else { return }
            body()
        }
    }

    /// Installs a single integration after initial setup, tracking it for teardown. Twin of
    /// `removeIntegration`, for integrations that install lazily once remote config lands (e.g.
    /// error-tracking autocapture re-enabled by a live `/config` after a cached-disabled start).
    /// Callable from any thread; runs under `setupLock` like every other `installedIntegrations` access.
    func addIntegration(_ integration: PostHogIntegration) {
        setupLock.withLock {
            // Lazy installs (e.g. a live /config re-enabling autocapture) must not bypass opt-out.
            guard enabled, !_config.optOut else { return }
            let id = ObjectIdentifier(integration)
            guard !installedIntegrations.contains(where: { ObjectIdentifier($0) == id }) else { return }
            guard case .installed = integration.install(self) else { return }
            installedIntegrations.append(integration)
            // Give it the current crash context and steps, as setup() and optIn() do after installing
            notifyContextDidChange()
            notifyExceptionStepsDidChange()
            hedgeLog("Integration \(type(of: integration)) added")
        }
    }

    private func uninstallIntegrations() {
        for integration in installedIntegrations {
            integration.uninstall(self)
            hedgeLog("Integration \(type(of: integration)) uninstalled")
        }
        installedIntegrations = []

        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            replayIntegration = nil
        #endif
        #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
            surveysIntegration = nil
        #endif
    }

    /// What a crash event needs from the current state when its report has no saved context, in the
    /// shape of the saved context: its person-processing option and `$geoip_disable`.
    func crashContextFallback() -> [String: Any] {
        var context: [String: Any] = [:]
        if config.disableGeoIp {
            context["event_properties"] = ["$geoip_disable": true]
        }
        if let options = optionsForEvent(nil, properties: [:]) {
            context["options"] = options
        }
        return context
    }

    /// Point-in-time counters: the crash path replays the context snapshot verbatim on the next
    /// launch, so these would be stale by definition. Status/config keys stay because the replay
    /// integration re-notifies on every recording transition.
    private static let pointInTimeDebugKeys = [
        "$sdk_debug_pending_queue_size",
        "$sdk_debug_replay_internal_buffer_length",
    ]

    /// Notifies all installed integrations that the event context has changed.
    ///
    /// This is called after operations that modify the context (identify, reset, group, register)
    /// and by the replay integration whenever `$recording_status` changes. Integrations like crash
    /// reporting use this to persist context for crash-time capture.
    func notifyContextDidChange() {
        guard isEnabled() else { return }

        let distinctId = getDistinctId()

        var eventProperties = buildProperties(
            // Read-only: the gate and throttle are bypassed, so there is no event name to honour.
            event: nil,
            distinctId: distinctId,
            properties: nil,
            userProperties: nil,
            userPropertiesSetOnce: nil,
            groups: nil,
            appendSharedProps: true,
            timestamp: nil,
            readOnlySession: true
        )
        for key in Self.pointInTimeDebugKeys {
            eventProperties.removeValue(forKey: key)
        }

        // Build crash context with identity info + event properties
        // This structure allows crash reporting to reconstruct events with crash-time data
        var context: [String: Any] = [
            "distinct_id": distinctId,
            "event_properties": eventProperties,
        ]
        // Person processing is an option, not a property (see `optionsForEvent`).
        if let options = optionsForEvent(nil, properties: eventProperties) {
            context["options"] = options
        }

        onEventContextChanged.invoke(context)
    }

    /// Replays the current buffered steps to subscribers (e.g. a crash writer just installed on opt-in).
    ///
    /// The steps buffer survives opt-out, so a freshly subscribed crash writer would otherwise hold the
    /// context but empty steps until the next `addExceptionStep`; a crash in that window would drop the
    /// buffered steps from the on-disk report. Guarded like `addExceptionStep`: steps follow opt-out.
    private func notifyExceptionStepsDidChange() {
        guard isEnabled(), !isOptOutState() else { return }

        if let steps = exceptionStepsBuffer?.getAttachable(), !steps.isEmpty {
            onExceptionStepsChanged.invoke(steps)
        }
    }

    // MARK: - Push Notifications

    #if os(iOS)
        /// Sends a device push token to PostHog so Workflows can deliver push notifications to this device.
        ///
        /// Call this from `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)` when you don't
        /// rely on automatic swizzling (for example when `enableSwizzling` is `false`).
        ///
        /// The token is linked to the current distinct id, so it follows the user across `identify(_:)`.
        ///
        /// - Note: Push registration is available on iOS only in this version.
        ///
        /// - Parameter deviceToken: The APNs token as a lowercase-hex string. Convert a `Data` token via
        ///   `token.map { String(format: "%02x", $0) }.joined()`.
        @objc public func registerPushNotificationToken(_ deviceToken: String) {
            registerPushNotificationToken(deviceToken, appId: nil)
        }

        /// Sends a device push token to PostHog under an explicit app id.
        ///
        /// Use the `appId` overload when relaying a token obtained through another provider (for example a
        /// Firebase `project_id`). When `appId` is `nil` the app's bundle identifier is used.
        ///
        /// - Note: Push registration is available on iOS only in this version.
        ///
        /// - Parameters:
        ///   - deviceToken: The push token string (APNs lowercase-hex, or an FCM token verbatim).
        ///   - appId: The app identifier the token belongs to, or `nil` to use the bundle identifier.
        @objc public func registerPushNotificationToken(_ deviceToken: String, appId: String?) {
            if !isEnabled() {
                return
            }

            if isOptOutState() {
                return
            }

            pushSubscriptionHandler?.send(deviceToken: deviceToken, appId: appId)
        }

        /// Unregisters this device's push token from PostHog so Workflows stop targeting it — for example
        /// from your logout flow.
        ///
        /// Sends a `DELETE /api/push_subscriptions/` for the identity the token was delivered to — the
        /// current distinct id when nothing was delivered yet — so the backend unsets the subscription
        /// property on the person that actually holds it, and forgets the locally stored token. The
        /// delete intent is durable: an offline or failed attempt is retried on `flush()`/next launch
        /// until it succeeds or hits a terminal 4xx. Call it directly if you manage push subscriptions
        /// yourself. On `reset()` the SDK already moves any registered token to the new anonymous
        /// identity (unregister then re-register), independently of
        /// `capturePushNotificationSubscriptions` — that flag only gates automatic token subscription
        /// at startup.
        @objc public func unregisterPushNotificationToken() {
            if !isEnabled() {
                return
            }

            if isOptOutState() {
                return
            }

            pushSubscriptionHandler?.unregisterCurrentToken()
        }
    #endif

    #if os(iOS) || os(macOS)
        /// Installs the notification-open swizzles before `setup()` is called.
        ///
        /// A cold launch from a notification tap delivers the response to the app within a few hundred
        /// milliseconds — sooner than a cross-platform host (Flutter, React Native) can reach its own
        /// `setup()` call from the Dart/JS runtime, so the swizzles are not yet in place and the open is
        /// lost. Call this from `application(_:didFinishLaunchingWithOptions:)`, or from a plugin
        /// registration that runs inside it, and the response is held until `setup()` installs the
        /// integration, which then captures it.
        ///
        /// Holds at most one response, and only replays it when `setup()` follows within 30 seconds.
        /// Native iOS apps that call `setup()` from `didFinishLaunchingWithOptions` do not need this.
        ///
        /// The swizzles are installed immediately and released again when the last subscriber detaches
        /// (`close()`), or at `setup()` when the config disables push-open capture or the app is
        /// opted out. If `setup()` is never called they stay for the process lifetime. The per-class
        /// delegate wrapper, as elsewhere in this SDK, stays for the process lifetime regardless.
        @objc public static func prewarmPushNotificationOpenCapture() {
            DI.main.pushNotificationPublisher.prewarmNotificationResponseCapture()
        }

        /// Manually captures a `$push_notification_opened` event for a notification the user tapped.
        ///
        /// Use this when you're not relying on the automatic swizzling installed by
        /// `capturePushNotificationOpened`, for example when `enableSwizzling` is `false` or when you
        /// manage your own `UNUserNotificationCenterDelegate`. Call it from your
        /// `userNotificationCenter(_:didReceive:withCompletionHandler:)` implementation.
        ///
        /// The notification's title/subtitle/body are included only when the push is attributed to
        /// PostHog (a `posthog` key in its `userInfo`); unattributed pushes capture the open event
        /// without content. Use the field-based overload to capture content explicitly.
        ///
        /// A notification sent by PostHog is captured once: when the `posthog` entry of `userInfo`
        /// carries an `invocation_id`, a repeat with the same `invocation_id` and `action_id` within
        /// 5 minutes of the first capture is skipped, whether that first capture came from this
        /// method, from the field-based overload, or from the SDK's automatic capture. Notifications
        /// without a `posthog.invocation_id` are always captured. Only the 20 most recently captured
        /// notifications are remembered, so a host that reports more than that inside the window can
        /// capture a repeat of the oldest.
        ///
        /// A rerun of that workflow, or a loop back to its push step, sends the pair again as a new
        /// notification, and its open counts separately: two responses whose
        /// `notification.request.identifier` differ are two taps, not one reported twice.
        ///
        /// - Parameter response: The `UNNotificationResponse` received from the system.
        @objc public func capturePushNotificationOpened(response: UNNotificationResponse) {
            let content = response.notification.request.content
            // Free-text content is captured only for PostHog-attributed pushes: forwarding the
            // title/body of arbitrary third-party notifications (OTPs, chat previews) would ship
            // sensitive text to analytics by default. The field-based overload stays ungated —
            // there the developer passes content explicitly.
            let isPostHogNotification = content.userInfo["posthog"] != nil
            capturePushNotificationOpened(
                title: isPostHogNotification ? content.title : nil,
                subtitle: isPostHogNotification ? content.subtitle : nil,
                body: isPostHogNotification ? content.body : nil,
                payload: content.userInfo,
                action: response.actionIdentifier,
                deliveryId: response.notification.request.identifier
            )
        }

        /// Manually captures a `$push_notification_opened` event from raw notification fields.
        ///
        /// Use this when no `UNNotificationResponse` is available — for example when you handle a push
        /// yourself in `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` or relay it
        /// from a cross-platform layer.
        ///
        /// A notification sent by PostHog is captured once: when `payload["posthog"]` carries an
        /// `invocation_id`, a repeat with the same `invocation_id` and `action_id` within 5 minutes
        /// of the first capture is skipped, whether that first capture came from this method or from
        /// the SDK's automatic capture. Payloads without a `posthog.invocation_id` are always
        /// captured. Only the 20 most recently captured notifications are remembered, so a host that
        /// reports more than that inside the window can capture a repeat of the oldest.
        /// This overload carries no notification identifier, so a rerun of that workflow
        /// reported through it inside the window reads as the same tap and is skipped; report a rerun
        /// through `capturePushNotificationOpened(response:)`, which can tell the deliveries apart.
        ///
        /// - Parameters:
        ///   - title: The notification title; omitted from the event when `nil` or empty.
        ///   - subtitle: The notification subtitle; omitted when `nil` or empty.
        ///   - body: The notification body; omitted when `nil` or empty.
        ///   - payload: The notification payload (`userInfo`). The keys of its `posthog` entry — a
        ///     dictionary, or a JSON string when relayed through FCM — become `$notification_<key>`
        ///     properties.
        ///   - action: The action identifier for an action-button tap; leave `nil` for a plain tap
        ///     (the default action is omitted from the event).
        @objc public func capturePushNotificationOpened(
            title: String? = nil,
            subtitle: String? = nil,
            body: String? = nil,
            payload: [AnyHashable: Any]? = nil,
            action: String? = nil
        ) {
            capturePushNotificationOpened(
                title: title,
                subtitle: subtitle,
                body: body,
                payload: payload,
                action: action,
                deliveryId: nil
            )
        }

        /// - Parameter deliveryId: The system's id for the delivered notification
        ///   (`UNNotificationResponse.notification.request.identifier`), which separates a second
        ///   notification from a second report of one tap. Only the `response:` overload has one; a caller
        ///   passing raw fields does not, which is why this stays off the public API. Not `private`
        ///   because `UNNotificationResponse` has no initializer, so tests reach the delivery-id paths
        ///   only through here.
        func capturePushNotificationOpened(
            title: String?,
            subtitle: String?,
            body: String?,
            payload: [AnyHashable: Any]?,
            action: String?,
            deliveryId: String?
        ) {
            if !isEnabled() {
                return
            }

            if isOptOutState() {
                return
            }

            let posthogData = posthogPayload(from: payload?["posthog"])
            if !recordPushOpen(posthogData, deliveryId: deliveryId) {
                return
            }

            var properties: [String: Any] = [:]

            if let title, !title.isEmpty {
                properties["$notification_title"] = title
            }

            if let subtitle, !subtitle.isEmpty {
                properties["$notification_subtitle"] = subtitle
            }

            if let body, !body.isEmpty {
                properties["$notification_body"] = body
            }

            if let posthogData {
                for (key, value) in posthogData {
                    properties["$notification_\(key)"] = value
                }
            }

            if let action, !action.isEmpty, action != UNNotificationDefaultActionIdentifier {
                properties["$notification_action"] = action
            }

            capture("$push_notification_opened", properties: properties)
        }

        /// The `posthog` attribution payload arrives as a dictionary when delivered through APNs
        /// directly, but as a JSON string when relayed through FCM (`message.data` is string→string).
        private func posthogPayload(from value: Any?) -> [String: Any]? {
            if let dict = value as? [String: Any] {
                return dict
            }
            if let string = value as? String {
                if let data = string.data(using: .utf8), let dict = fromJSONData(data) {
                    return dict
                }
                hedgeLog("Push notification 'posthog' payload is not a JSON object; ignoring.")
            }
            return nil
        }

        /// A duplicate report of one tap arrives within the same launch: milliseconds after a warm tap,
        /// seconds after a cold start while the host's JS/Dart handlers register. Finite so that a re-send
        /// carrying no delivery id to tell it apart still counts once the window has passed.
        private static let pushOpenDedupeWindow: TimeInterval = 5 * 60

        /// Only the opens of the last few minutes matter; the cap bounds memory for a host that calls the
        /// API in bulk.
        private static let maxRecentPushOpens = 20

        /// Recently captured PostHog push opens, keyed by `invocation_id/action_id`, oldest first —
        /// appended at the back, evicted from the front. Notification callbacks and manual calls arrive on
        /// different threads, so the buffer is only touched under its lock. In memory only: both reports
        /// of one tap happen in the same launch.
        private var recentPushOpens: [RecentPushOpen] = []
        private let recentPushOpensLock = NSLock()

        private struct RecentPushOpen {
            let key: String
            let capturedAt: Date
            let deliveryId: String?
        }

        /// Records a PostHog push open, returning `false` when the same notification was already captured
        /// inside the dedupe window and this report should be skipped.
        private func recordPushOpen(_ posthogData: [String: Any]?, deliveryId: String?) -> Bool {
            guard let invocationId = posthogData?["invocation_id"] as? String, !invocationId.isEmpty else {
                return true
            }
            // Every step of one workflow run shares the run's invocation_id, so action_id tells the steps apart.
            let key = "\(invocationId)/\(posthogData?["action_id"] as? String ?? "")"

            return recentPushOpensLock.withLock {
                // Sampled under the lock so two concurrent reports can't be admitted out of order and read
                // the inversion as a backwards clock.
                let capturedAt = now()
                if let index = recentPushOpens.firstIndex(where: { $0.key == key }) {
                    let previous = recentPushOpens[index]
                    // A negative gap means the wall clock moved back; capture rather than risk dropping an open.
                    let elapsed = capturedAt.timeIntervalSince(previous.capturedAt)
                    let insideWindow = elapsed >= 0 && elapsed < Self.pushOpenDedupeWindow
                    // A re-send of the same workflow step reuses the key, so only delivery ids that are
                    // present on both reports and disagree prove a second notification rather than a second
                    // report of one tap.
                    let resent = previous.deliveryId != nil && deliveryId != nil && previous.deliveryId != deliveryId
                    if insideWindow, !resent {
                        hedgeLog("Skipped $push_notification_opened: notification \(key) was already captured.")
                        return false
                    }
                    recentPushOpens.remove(at: index)
                }
                recentPushOpens.append(RecentPushOpen(key: key, capturedAt: capturedAt, deliveryId: deliveryId))
                if recentPushOpens.count > Self.maxRecentPushOpens {
                    recentPushOpens.removeFirst()
                }
                return true
            }
        }
    #endif
}

#if TESTING
    extension PostHogSDK {
        var isQueueFlushingForTesting: Bool {
            queue?.isFlushingForTesting == true
        }

        #if os(iOS) || targetEnvironment(macCatalyst)
            func getAutocaptureIntegration() -> PostHogAutocaptureIntegration? {
                getIntegration()
            }

            func getRageClickIntegration() -> PostHogRageClickIntegration? {
                getIntegration()
            }
        #endif

        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            func getReplayIntegration() -> PostHogReplayIntegration? {
                getIntegration()
            }
        #endif

        #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
            func getSurveysIntegration() -> PostHogSurveyIntegration? {
                getIntegration()
            }
        #endif

        #if os(iOS) || os(macOS) || os(tvOS)
            func getErrorTrackingIntegration() -> PostHogErrorTrackingAutoCaptureIntegration? {
                getIntegration()
            }
        #endif

        #if os(iOS) || os(macOS)
            func getPushNotificationIntegration() -> PostHogPushNotificationOpenIntegration? {
                getIntegration()
            }

        #endif

        #if os(iOS)
            func getPushNotificationSubscriptionIntegration() -> PostHogPushNotificationSubscriptionIntegration? {
                getIntegration()
            }
        #endif

        func getSessionManager() -> PostHogSessionManager? {
            sessionManager
        }

        func getAppLifeCycleIntegration() -> PostHogAppLifeCycleIntegration? {
            getIntegration()
        }

        func getScreenViewIntegration() -> PostHogScreenViewIntegration? {
            getIntegration()
        }

        private func getIntegration<T: PostHogIntegration>() -> T? {
            setupLock.withLock {
                installedIntegrations.compactMap { $0 as? T }.first
            }
        }
    }
#endif

// swiftlint:enable file_length cyclomatic_complexity
