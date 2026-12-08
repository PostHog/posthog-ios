// swiftlint:disable file_length
//
//  PostHogRemoteConfig.swift
//  PostHog
//
//  Created by Manoel Aranda Neto on 10.10.23.
//

import Foundation

typealias LinkedFlagExposure = (flagKey: String, flagValue: Any)

class PostHogRemoteConfig {
    private let hasFeatureFlagsKey = "hasFeatureFlags"

    private let config: PostHogConfig
    private let storage: PostHogStorage
    private let api: PostHogApi
    private let getDefaultPersonProperties: () -> [String: Any]
    private let featureFlagCalledCallback: ((_ flagKey: String, _ flagValue: Any?) -> Void)?

    private let loadingFeatureFlagsLock = NSLock()
    private let featureFlagsLock = NSLock()
    private var loadingFeatureFlags = false
    private var featureFlagsEvaluationContextVersion = 0
    private var activeFeatureFlagsRequestContext: [String: Any]?
    private var pendingFeatureFlagsRequest: PendingFeatureFlagsRequest?
    private var surveyFeatureFlagsWaiters: [([String: Any]?) -> Void] = []
    private let sessionReplayLock = NSLock()
    private var sessionReplayFlagActive = false
    /// Whether the current `sessionRecording` config gates recording on a linked flag. Written under
    /// `sessionReplayLock` alongside `sessionReplayFlagActive` — see `sessionReplayLinkedFlagSnapshot()`.
    private var sessionReplayLinkedFlagConfigured = false
    private var recordingSampleRate: Double?
    private var recordingMinimumDuration: TimeInterval?
    #if os(iOS)
        private var sessionRecordingTriggerGroups: PostHogTriggerGroupsConfig?
        private let triggerGroupsEvaluator: PostHogTriggerGroupsEvaluator
    #endif

    private let errorTrackingLock = NSLock()
    private let pushLock = NSLock()
    /// The app_ids this project accepts push registrations for, or nil when no server has told us.
    /// Nil is not the empty list: it means attempt the registration, because a server older than
    /// the key cannot be told apart from a project with push disabled.
    private var pushAppIds: [String]?
    /// app_ids that became registerable on the most recent /config read, drained by the handler.
    private var newlyRegisterablePushAppIds: Set<String> = []
    private var autoCaptureExceptions = false

    private var flags: [String: Any]?
    private var featureFlags: [String: Any]?

    private var remoteConfigLock = NSLock()
    private let loadingRemoteConfigLock = NSLock()
    private var loadingRemoteConfig = false
    private var remoteConfig: [String: Any]?
    private var remoteConfigDidFetch: Bool = false
    // Retry state for a `/config` that failed, e.g. a first launch without network. Unlike
    // `remoteConfigDidFetch`, which any finished attempt sets, these track success. Guarded by remoteConfigLock.
    private var remoteConfigLoadedSinceSetup = false
    private var remoteConfigRetryPending = false
    private var remoteConfigWasCached: Bool = false
    private var featureFlagPayloads: [String: Any]?
    private var requestId: String?
    private var evaluatedAt: Int?
    private var minimalFlagCalledEvents: Bool?
    /// Latest response-wide evaluation diagnostic, guarded by `featureFlagsLock`.
    private var errorsWhileComputingFlags: Bool?

    /// Copies of `config.bootstrap`, retained for `$feature_flag_called` enrichment and cleared by
    /// `clear()` (on `reset()`) so bootstrap never re-applies to a different user. Under `featureFlagsLock`.
    private var bootstrappedFlags: [String: Any]
    private var bootstrappedPayloads: [String: Any]
    /// Set in `init` when bootstrap flags were seeded, consumed by `notifyBootstrappedFlagsIfSeeded()`.
    /// Under `featureFlagsLock`. Internal for testing.
    var bootstrapNotifyPending = false
    /// Main thread only: set in delivery order, just before each flags-loaded notification is invoked.
    private var latestFeatureFlagsLoadFailed = false
    // In-memory and reset each launch (matching posthog-js), so a returning user still reports
    // $used_bootstrap_value true while served bootstrap values until this session's own /flags.
    private var flagsLoadedFromRemote = false
    /// Bumped by `clear()` (on `reset()`) under `featureFlagsLock`. A `/flags` load, or a flags-loaded
    /// notification, from an earlier generation carries the discarded identity's flags, so it is
    /// dropped: it doesn't write the cache or reach `onFeatureFlagsLoaded`.
    private var featureFlagsResetGeneration = 0

    private let personPropertiesForFlagsLock = NSLock()
    private var personPropertiesForFlags: [String: Any] = [:]

    private let groupPropertiesForFlagsLock = NSLock()
    private var groupPropertiesForFlags: [String: [String: Any]] = [:]

    /// Internal, only used for testing
    var canReloadFlagsForTesting = true
    /// Test-only: replaces the flags each trigger group decision reads.
    var triggerGroupFlagsForTesting: (([String: Any]?) -> [String: Any]?)?

    let onRemoteConfigLoaded = PostHogMulticastCallback<[String: Any]?>()
    let onFeatureFlagsLoaded = PostHogMulticastCallback<[String: Any]?>()
    /// Invoked (synchronously, on the calling thread) right after the person properties used
    /// for feature flag evaluation change — via `identify`, `setPersonProperties`, or
    /// `setPersonPropertiesForFlags`. Used internally to re-resolve the language of a survey
    /// that is currently on screen so it follows updates to the user's `language` property.
    let onPersonPropertiesForFlagsChanged = PostHogMulticastCallback<Void>()

    private let dispatchQueue = DispatchQueue(label: "com.posthog.RemoteConfig",
                                              target: .global(qos: .utility))

    var isLoadingFeatureFlags: Bool {
        loadingFeatureFlagsLock.withLock { loadingFeatureFlags }
    }

    var lastRequestId: String? {
        featureFlagsLock.withLock {
            getCachedValue(\.requestId, key: .requestId) { storage.getString(forKey: $0) }
        }
    }

    var lastEvaluatedAt: Int? {
        featureFlagsLock.withLock {
            getCachedValue(\.evaluatedAt, key: .evaluatedAt) { storage.getInt(forKey: $0) }
        }
    }

    /// Whether the server gated this project into minimal `$feature_flag_called` events
    /// (top-level `minimalFlagCalledEvents` of the v2 `/flags` response). Absent from the
    /// response or cache means `false`, so the SDK fails safe to full events.
    var sendMinimalFlagCalledEvents: Bool {
        featureFlagsLock.withLock {
            getCachedValue(\.minimalFlagCalledEvents, key: .minimalFlagCalledEvents) { storage.getBool(forKey: $0) } ?? false
        }
    }

    init(_ config: PostHogConfig,
         _ storage: PostHogStorage,
         _ api: PostHogApi,
         _ getDefaultPersonProperties: @escaping () -> [String: Any],
         _ featureFlagCalledCallback: ((_ flagKey: String, _ flagValue: Any?) -> Void)? = nil,
         currentSessionId: @escaping () -> String? = { nil })
    {
        #if os(iOS)
            triggerGroupsEvaluator = PostHogTriggerGroupsEvaluator(currentSessionId: currentSessionId)
        #endif
        self.config = config
        self.storage = storage
        self.api = api
        self.getDefaultPersonProperties = getDefaultPersonProperties
        self.featureFlagCalledCallback = featureFlagCalledCallback
        // Sanitize like every other public [String: Any] input so a non-JSON-serializable value
        // (NaN/Infinity, a custom object) is dropped with a log instead of crashing setup.
        // Then keep only enabled flags (truthy values) and their payloads, matching posthog-js:
        // a `false`/disabled bootstrap flag and its payload are not served.
        let sanitizedFlags = sanitizeDictionary(config.bootstrap?.featureFlags) ?? [:]
        // A serializable value that is neither Bool nor String can't be a flag value; it's dropped
        // below (isBootstrapFlagEnabled returns false), so warn rather than fail silently.
        let mistypedFlagKeys = sanitizedFlags
            .filter { $0.value as? Bool == nil && $0.value as? String == nil }
            .keys.sorted()
        if !mistypedFlagKeys.isEmpty {
            hedgeLog("Bootstrap featureFlags values for [\(mistypedFlagKeys.joined(separator: ", "))] are not a Bool " +
                "or String and were ignored. Use a Bool for boolean flags or a String for multivariate flags.")
        }
        let enabledFlags = sanitizedFlags.filter { PostHogRemoteConfig.isBootstrapFlagEnabled($0.value) }
        let sanitizedPayloads = sanitizeDictionary(config.bootstrap?.featureFlagPayloads) ?? [:]
        bootstrappedFlags = enabledFlags
        bootstrappedPayloads = sanitizedPayloads.filter { enabledFlags[$0.key] != nil }

        // Older SDKs persisted failed placeholders in the derived maps. Clean those maps before
        // bootstrap supplies independent successful values or any accessor serves the disk cache.
        sanitizePersistedFeatureFlags()

        // Load cached person and group properties for flags
        loadCachedPropertiesForFlags()

        // Seed bootstrap now; the SDK fires the flags-loaded notification for it via
        // notifyBootstrappedFlagsIfSeeded() once its listeners are subscribed (matches posthog-js firing
        // onFeatureFlags on bootstrap) so listeners aren't blocked on the first /flags response
        bootstrapNotifyPending = seedBootstrapFlagsIfNeeded()

        preloadSessionReplay()
        preloadErrorTrackingConfig()
        preloadPushConfig()

        // Remote config is always loaded
        preloadRemoteConfig()
    }

    private func preloadRemoteConfig() {
        remoteConfigLock.withLock {
            // load disk cached config to memory
            if getCachedRemoteConfig() != nil {
                remoteConfigWasCached = true
            }
        }

        guard !config.disableRemoteConfigForTesting else {
            return
        }

        // may have already beed fetched from `loadFeatureFlags` call
        if remoteConfigLock.withLock({
            self.remoteConfig == nil || !self.remoteConfigDidFetch
        }) {
            loadRemoteConfigThenFeatureFlags()
        }
    }

    private func loadRemoteConfigThenFeatureFlags() {
        dispatchQueue.async {
            self.reloadRemoteConfig { [weak self] remoteConfig in
                guard let self else { return }

                // if there's no remote config response, skip
                guard let remoteConfig else {
                    hedgeLog("Remote config response is missing, skipping loading flags")
                    notifyFeatureFlags(nil)
                    return
                }

                // Check if the server explicitly responded with hasFeatureFlags key
                if let hasFeatureFlagsBoolValue = remoteConfig[self.hasFeatureFlagsKey] as? Bool, !hasFeatureFlagsBoolValue {
                    hedgeLog("hasFeatureFlags is false, clearing flags and skipping loading flags")
                    // Server responded with explicit hasFeatureFlags: false, meaning no active flags on the account
                    clearFeatureFlags()
                    // bootstrapped flags are a caller-provided base layer, not server state;
                    // re-seed them so they stay available until a real /flags response overlays them
                    seedBootstrapFlagsIfNeeded()
                    // notify with the served flags (the re-seeded bootstrap base layer), not an
                    // empty map, so onFeatureFlagsLoaded callbacks match what getFeatureFlag() returns
                    notifyFeatureFlags(getFeatureFlags())
                } else if self.config.preloadFeatureFlags {
                    // If we reach here, hasFeatureFlags is either true, nil or not a boolean value
                    // Note: notifyFeatureFlags() will be eventually called inside preloadFeatureFlags()
                    self.preloadFeatureFlags()
                }
            }
        }
    }

    private func preloadFeatureFlags() {
        featureFlagsLock.withLock {
            // load disk cached config to memory
            _ = getCachedFeatureFlags()
        }

        if config.preloadFeatureFlags {
            dispatchQueue.async {
                self.reloadFeatureFlags()
            }
        }
    }

    func reloadRemoteConfig(
        callback: (([String: Any]?) -> Void)? = nil
    ) {
        // Remote config is always loaded
        // Note: this guard has the same withLock closure-return bug as loadFeatureFlags
        // had, but for remote config duplicate concurrent requests are harmless (no
        // identity-sensitive params). Fixing it properly requires a pending callback
        // queue to avoid dropping callers. See loadFeatureFlags() for the correct pattern.
        loadingRemoteConfigLock.withLock {
            if self.loadingRemoteConfig {
                return
            }
            self.loadingRemoteConfig = true
        }

        api.remoteConfig { config, _ in
            if let config {
                // cache config
                self.remoteConfigLock.withLock {
                    self.remoteConfig = config
                    self.storage.setDictionary(forKey: .remoteConfig, contents: config)
                }

                // process session replay config
                #if os(iOS)
                    // One read: a reset() between two reads would pair the old flags with the new generation.
                    let (featureFlags, generation) = self.featureFlagsLock.withLock { (self.featureFlags, self.featureFlagsResetGeneration) }
                    // No generation: the project's replay config applies even after a reset().
                    let exposures = self.processSessionRecordingConfig(config, featureFlags: featureFlags ?? [:])
                    self.reportLinkedFlagExposures(exposures, generation: generation)
                #endif

                // process error tracking config
                self.processErrorTrackingConfig(config)

                // process push config. Unlike the others this is not re-armed from cache on the
                // /flags paths below: the in-memory list already holds the cached value, and a
                // re-arm would compare the list against itself and find no transition.
                self.processPushConfig(config)

                // notify
                DispatchQueue.main.async {
                    self.onRemoteConfigLoaded.invoke(config)
                }
            }

            // Write `remoteConfigDidFetch` under the same lock that reads it so any reader acquiring
            // the lock after this point sees the updated value. Once true it stays true for the
            // process: the cached `/config` survives reset() (see clear()), so a session never has to
            // re-await a first `/config` it has already fetched.
            self.remoteConfigLock.withLock {
                self.remoteConfigDidFetch = true
                if config != nil {
                    self.remoteConfigLoadedSinceSetup = true
                    self.remoteConfigRetryPending = false
                } else if !self.remoteConfigLoadedSinceSetup {
                    self.remoteConfigRetryPending = true
                }
            }
            self.loadingRemoteConfigLock.withLock {
                self.loadingRemoteConfig = false
            }

            callback?(config)
        }
    }

    func reloadFeatureFlags(
        callback: ((FeatureFlagsLoadResult) -> Void)? = nil
    ) {
        reloadFeatureFlags(callback: callback, surveyCompletion: nil)
    }

    func reloadFeatureFlagsForSurvey(callback: @escaping ([String: Any]?) -> Void) {
        reloadFeatureFlags(callback: nil, surveyCompletion: callback)
    }

    private func reloadFeatureFlags(
        callback: ((FeatureFlagsLoadResult) -> Void)?,
        surveyCompletion: (([String: Any]?) -> Void)?
    ) {
        guard canReloadFlagsForTesting else {
            surveyCompletion?(nil)
            return
        }

        guard let storageManager = config.storageManager else {
            hedgeLog("No PostHogStorageManager found in config, skipping loading feature flags")
            callback?(failedLoadResult())
            surveyCompletion?(nil)
            return
        }

        // Read the generation before the identity: reset() swaps the identity before bumping the
        // generation, so a load that sees the bumped generation also sees the new identity.
        let (generation, groups) = featureFlagsLock.withLock { (featureFlagsResetGeneration, getGroups()) }
        let distinctId = storageManager.getDistinctId()
        let anonymousId = config.reuseAnonymousId == false ? storageManager.getAnonymousId() : nil
        let deviceId = storageManager.getDeviceId()

        loadFeatureFlags(
            distinctId: distinctId,
            anonymousId: anonymousId,
            deviceId: deviceId.isEmpty ? nil : deviceId,
            groups: groups,
            generation: generation,
            callback: callback,
            surveyCompletion: surveyCompletion,
            coalesceWithCurrentRequest: surveyCompletion != nil && callback == nil
        )
    }

    private func preloadSessionReplay() {
        let cachedRemoteConfig = remoteConfigLock.withLock { getCachedRemoteConfig() }
        let sessionReplay = cachedRemoteConfig?["sessionRecording"] as? [String: Any]
        let featureFlags = featureFlagsLock.withLock {
            self.getCachedFeatureFlags()
        }

        if let sessionReplay = sessionReplay {
            if let endpoint = sessionReplay["endpoint"] as? String {
                config.snapshotEndpoint = endpoint
            }
            // Snapshots queued before the limit still flush to the cached endpoint.
            guard !Self.isMobileRecordingsQuotaLimited(cachedRemoteConfig) else { return }

            let gateConfig = Self.linkedFlagFreeConfig(sessionReplay)
            let exposures = sessionReplayLock.withLock { () -> [LinkedFlagExposure] in
                let decision = isRecordingActive(featureFlags ?? [:], gateConfig)
                sessionReplayFlagActive = decision.active
                sessionReplayLinkedFlagConfigured = Self.hasLinkedFlag(gateConfig)
                var exposures = Self.linkedFlagExposures(flagKey: decision.flagKey, flagValue: decision.flagValue)
                #if os(iOS)
                    recordingSampleRate = parseSampleRate(sessionReplay["sampleRate"])
                    recordingMinimumDuration = parseMinimumDuration(sessionReplay["minimumDurationMilliseconds"])
                    exposures += applyTriggerGroupsConfigLocked(sessionReplay, featureFlags: featureFlags ?? [:])
                #endif
                return exposures
            }
            // `$feature_flag_called` reads replay state under this same lock. Report after releasing it.
            reportLinkedFlagExposures(exposures)
        }
    }

    /// The server sends `"linkedFlag": null` for "none", which JSONSerialization surfaces as `NSNull`
    /// (so a plain `!= nil` check is wrong). Mirrors the shapes `isRecordingActive` evaluates.
    private static func hasLinkedFlag(_ sessionRecording: [String: Any]) -> Bool {
        sessionRecording["linkedFlag"] is String || sessionRecording["linkedFlag"] is [String: Any]
    }

    /// The server keeps sending the v1 `linkedFlag` next to v2 trigger groups for older SDKs.
    /// posthog-js ignores it under v2, so it must not gate recording here either.
    private static func linkedFlagFreeConfig(_ sessionRecording: [String: Any]) -> [String: Any] {
        #if os(iOS)
            if parseTriggerGroupsConfig(sessionRecording) != nil {
                var config = sessionRecording
                config.removeValue(forKey: "linkedFlag")
                return config
            }
        #endif
        return sessionRecording
    }

    /// `sessionRecording` is shared with web, so the server reports the mobile replay quota only here.
    private static func isMobileRecordingsQuotaLimited(_ remoteConfig: [String: Any]?) -> Bool {
        (remoteConfig?["quotaLimited"] as? [String])?.contains("mobile_recordings") ?? false
    }

    private func isRecordingActive(_ featureFlags: [String: Any], _ sessionRecording: [String: Any]) -> (active: Bool, flagKey: String?, flagValue: Any?) {
        var recordingActive = true
        var flagKey: String?
        var flagValue: Any?

        // check for boolean flags
        if let linkedFlag = sessionRecording["linkedFlag"] as? String {
            let value = featureFlags[linkedFlag]
            flagKey = linkedFlag
            flagValue = value

            if let boolValue = value as? Bool {
                // boolean flag with value
                recordingActive = boolValue
            } else if value is String {
                // its a multi-variant flag linked to "any"
                recordingActive = true
            } else {
                // disable recording if the flag does not exist/quota limited
                recordingActive = false
            }
            // check for specific flag variant
        } else if let linkedFlag = sessionRecording["linkedFlag"] as? [String: Any] {
            let flag = linkedFlag["flag"] as? String
            let variant = linkedFlag["variant"] as? String

            if let flag, let variant {
                let value = featureFlags[flag] as? String
                recordingActive = value == variant
                flagKey = flag
                flagValue = value
            } else {
                // disable recording if the flag does not exist/quota limited
                recordingActive = false
            }
        }
        // check for multi flag variant (any)
        // if let linkedFlag = sessionRecording["linkedFlag"] as? String,
        //    featureFlags[linkedFlag] != nil
        // is also a valid check but since we cannot check the value of the flag,
        // we consider session recording is active

        // The caller reports this after releasing `sessionReplayLock`. Capturing
        // `$feature_flag_called` reads replay state under that lock, and the lock is not recursive.
        if let flagKey, let flagValue, reportsReplayFlagExposures {
            return (recordingActive, flagKey, flagValue)
        }
        return (recordingActive, nil, nil)
    }

    /// Off when `sendFeatureFlagEvent` is off, and under React Native, whose JS SDK reports the replay flags.
    private var reportsReplayFlagExposures: Bool {
        config.sendFeatureFlagEvent && postHogSdkName != "posthog-react-native"
    }

    private static func linkedFlagExposures(flagKey: String?, flagValue: Any?) -> [LinkedFlagExposure] {
        guard let flagKey, let flagValue else { return [] }
        return [(flagKey, flagValue)]
    }

    /// The report runs beforeSend, which can call reset(): stop once the load that supplied the flags is stale.
    private func reportLinkedFlagExposures(_ exposures: [LinkedFlagExposure], generation: Int? = nil) {
        for exposure in exposures {
            if let generation, isStaleFeatureFlagsLoad(generation) { return }
            featureFlagCalledCallback?(exposure.flagKey, exposure.flagValue)
        }
    }

    func loadFeatureFlags(
        distinctId: String,
        anonymousId: String?,
        deviceId: String? = nil,
        groups: [String: String],
        generation: Int? = nil,
        callback: ((FeatureFlagsLoadResult) -> Void)? = nil,
        surveyCompletion: (([String: Any]?) -> Void)? = nil,
        coalesceWithCurrentRequest: Bool = false
    ) {
        let generation = generation ?? featureFlagsLock.withLock { featureFlagsResetGeneration }
        let shouldStart: Bool = loadingFeatureFlagsLock.withLock {
            let requestContext: [String: Any] = [
                "distinctId": distinctId,
                "anonymousId": anonymousId ?? NSNull(),
                "deviceId": deviceId ?? NSNull(),
                "groups": groups,
                "evaluationContextVersion": self.featureFlagsEvaluationContextVersion,
                "resetGeneration": generation,
            ]
            if let surveyCompletion {
                self.surveyFeatureFlagsWaiters.append(surveyCompletion)
            }
            if self.loadingFeatureFlags {
                if coalesceWithCurrentRequest,
                   self.pendingFeatureFlagsRequest == nil,
                   self.activeFeatureFlagsRequestContext.map({
                       NSDictionary(dictionary: $0).isEqual(to: requestContext)
                   }) == true
                {
                    // Satisfied by the request already in flight; resolved via surveyFeatureFlagsWaiters.
                    return false
                }
                // A request that read its identity before a reset() never replaces the post-reset one.
                if let pending = self.pendingFeatureFlagsRequest, pending.generation > generation {
                    self.pendingFeatureFlagsRequest = callback.map { pending.appending($0) } ?? pending
                    return false
                }
                let callbacks = (self.pendingFeatureFlagsRequest?.callbacks ?? []) + [callback].compactMap { $0 }
                self.pendingFeatureFlagsRequest = PendingFeatureFlagsRequest(
                    distinctId: distinctId,
                    anonymousId: anonymousId,
                    deviceId: deviceId,
                    groups: groups,
                    generation: generation,
                    callbacks: callbacks
                )
                return false
            }
            self.loadingFeatureFlags = true
            self.activeFeatureFlagsRequestContext = requestContext
            return true
        }
        guard shouldStart else { return }

        let personProperties = getPersonPropertiesForFlags()
        let groupProperties = getGroupPropertiesForFlags()

        api.flags(distinctId: distinctId,
                  anonymousId: anonymousId,
                  deviceId: deviceId,
                  groups: groups,
                  personProperties: personProperties,
                  groupProperties: groupProperties.isEmpty ? nil : groupProperties)
        { data, _ in
            self.dispatchQueue.async {
                // reset() ran while this request was in flight: drop the previous identity's response.
                if self.isStaleFeatureFlagsLoad(generation) {
                    self.releaseStaleFeatureFlagsLoad(callback: callback)
                    return
                }

                // Check for quota limitation first
                if let quotaLimited = data?["quotaLimited"] as? [String],
                   quotaLimited.contains("feature_flags")
                {
                    // swiftlint:disable:next line_length
                    hedgeLog("Warning: Feature flags quota limit reached - flags could not be updated. See https://posthog.com/docs/billing/limits-alerts for more information.")

                    let cachedFeatureFlags = self.featureFlagsLock.withLock {
                        self.getCachedFeatureFlags() ?? [:]
                    }

                    // quota-limited /flags carries no config; re-arm from the cached remote config
                    self.processErrorTrackingConfig(nil)
                    #if os(iOS)
                        if self.rearmSessionReplayAndReportIsStale(featureFlags: cachedFeatureFlags, generation: generation, callback: callback) {
                            return
                        }
                    #endif

                    self.notifyFeatureFlagsAndRelease(cachedFeatureFlags, generation: generation)
                    callback?(FeatureFlagsLoadResult(featureFlags: cachedFeatureFlags, lastKnownFeatureFlags: cachedFeatureFlags))
                    return
                }

                // Safely handle optional data
                guard var data = data else {
                    hedgeLog("Error: Flags response data is nil")
                    let result = self.failedLoadResult()
                    self.notifyFeatureFlagsAndRelease(nil, generation: generation)
                    callback?(result)
                    return
                }

                self.normalizeResponse(&data)

                let flagsV4 = data["flags"] as? [String: Any]

                guard let featureFlags = data["featureFlags"] as? [String: Any],
                      let featureFlagPayloads = data["featureFlagPayloads"] as? [String: Any]
                else {
                    hedgeLog("Error: Flags response missing correct featureFlags format")
                    let result = self.failedLoadResult()
                    self.notifyFeatureFlagsAndRelease(nil, generation: generation)
                    callback?(result)
                    return
                }

                self.processErrorTrackingConfig(nil)

                // Grab the request ID and evaluated timestamp from the response
                let requestId = data["requestId"] as? String
                let evaluatedAt = data["evaluatedAt"] as? Int
                let errorsWhileComputingFlags = data["errorsWhileComputingFlags"] as? Bool ?? false
                var loadedFeatureFlags: [String: Any]?

                let isStale = self.featureFlagsLock.withLock { () -> Bool in
                    // Re-checked under the cache lock, so a reset() since the check above can't be undone.
                    guard self.featureFlagsResetGeneration == generation else { return true }

                    if let requestId {
                        self.setCachedRequestId(requestId)
                    }

                    if let evaluatedAt {
                        self.setCachedEvaluatedAt(evaluatedAt)
                    }

                    // Persist the minimal $feature_flag_called gate alongside the cached flags so it
                    // survives restarts. Set unconditionally: an absent field means the gate is off.
                    self.setCachedMinimalFlagCalledEvents(data["minimalFlagCalledEvents"] as? Bool)
                    self.setCachedErrorsWhileComputingFlags(errorsWhileComputingFlags)

                    if errorsWhileComputingFlags {
                        let cachedFlags = self.getCachedFlags() ?? [:]
                        let cachedFeatureFlags = self.getCachedFeatureFlags() ?? [:]
                        let cachedFeatureFlagsPayloads = self.getCachedFeatureFlagPayload() ?? [:]

                        let newFeatureFlags = cachedFeatureFlags.merging(featureFlags) { _, new in new }
                        let newFeatureFlagsPayloads = cachedFeatureFlagsPayloads.merging(featureFlagPayloads) { _, new in new }

                        loadedFeatureFlags = newFeatureFlags
                        if let flagsV4 {
                            // A failed record supplies diagnostics, not a replacement for a served value.
                            let incomingFlags = flagsV4.filter { key, value in
                                let failed = (value as? [String: Any])?["failed"] as? Bool == true
                                return !failed || cachedFeatureFlags[key] == nil
                            }
                            let newFlags = cachedFlags.merging(incomingFlags) { _, new in new }
                            self.setCachedFlags(newFlags)
                        } else {
                            // Legacy values replace the source for these keys, not retained siblings.
                            self.setCachedFlags(cachedFlags.filter { featureFlags[$0.key] == nil })
                        }
                        self.setCachedFeatureFlags(newFeatureFlags)
                        self.setCachedFeatureFlagPayload(newFeatureFlagsPayloads)
                    } else {
                        // A complete /flags response replaces the served flags and payloads entirely
                        // (matches posthog-js): bootstrapped-only keys and stale bootstrapped payloads
                        // do not survive a complete load. Partial/errored responses merge above.
                        loadedFeatureFlags = featureFlags
                        self.setCachedFlags(flagsV4 ?? [:])
                        self.setCachedFeatureFlags(featureFlags)
                        self.setCachedFeatureFlagPayload(featureFlagPayloads)
                    }

                    // Any successful /flags response (complete or partial/errored) marks flags loaded
                    // from remote. $used_bootstrap_value is a global "a remote response has been
                    // received" marker, set after any 200 (matches posthog-js), not per-key.
                    self.setFlagsLoadedFromRemoteLocked()
                    return false
                }

                if isStale {
                    self.releaseStaleFeatureFlagsLoad(callback: callback)
                    return
                }

                // /flags carries no config; re-arm from the cached remote config. After the commit above,
                // so the linked flag report reads this response's flags, metadata, and loaded state.
                #if os(iOS)
                    if self.rearmSessionReplayAndReportIsStale(featureFlags: loadedFeatureFlags ?? featureFlags, generation: generation, callback: callback) {
                        return
                    }
                #endif

                self.notifyFeatureFlagsAndRelease(loadedFeatureFlags, generation: generation)
                callback?(FeatureFlagsLoadResult(featureFlags: loadedFeatureFlags, lastKnownFeatureFlags: loadedFeatureFlags ?? [:]))
            }
        }
    }

    #if os(iOS)
        /// Re-arms replay for a `/flags` load and reports its linked flags. Returns true when the report's
        /// beforeSend ran reset(): the load is then stale and already released, so the caller must return.
        private func rearmSessionReplayAndReportIsStale(featureFlags: [String: Any], generation: Int, callback: ((FeatureFlagsLoadResult) -> Void)?) -> Bool {
            let exposures = processSessionRecordingConfig(nil, featureFlags: featureFlags, generation: generation)
            reportLinkedFlagExposures(exposures, generation: generation)
            guard isStaleFeatureFlagsLoad(generation) else { return false }
            releaseStaleFeatureFlagsLoad(callback: callback)
            return true
        }

        /// `generation` is the reset generation of the `/flags` load that supplied `featureFlags`. It is
        /// re-checked under `sessionReplayLock`: reset() bumps it before clearing replay state, so a load
        /// that reset() discarded can't apply the previous identity's linked flag to the new one.
        /// Returns the linked flag exposures for the caller to report after the lock is released.
        private func processSessionRecordingConfig(_ data: [String: Any]?, featureFlags: [String: Any], generation: Int? = nil) -> [LinkedFlagExposure] {
            let cachedRemoteConfig = remoteConfigLock.withLock { getCachedRemoteConfig() }
            // fall back to the cached remote config (survives reset()) so replay re-arms; only Bool false disables
            var sessionRecording: Any? = data?["sessionRecording"] ?? cachedRemoteConfig?["sessionRecording"]
            if Self.isMobileRecordingsQuotaLimited(data ?? cachedRemoteConfig) {
                // swiftlint:disable:next line_length
                hedgeLog("Warning: Session replay quota limit reached - recording is disabled. See https://posthog.com/docs/billing/limits-alerts for more information.")
                sessionRecording = false
            }

            var exposures: [LinkedFlagExposure] = []
            if let sessionRecording = sessionRecording as? Bool {
                sessionReplayLock.withLock {
                    if let generation, isStaleFeatureFlagsLoad(generation) { return }
                    sessionReplayFlagActive = sessionRecording
                    sessionReplayLinkedFlagConfigured = false
                    sessionRecordingTriggerGroups = nil
                    triggerGroupsEvaluator.onConfig([])
                }
            } else if let sessionRecording = sessionRecording as? [String: Any] {
                // enabled in project settings, but only active locally when the replay integration is
                if let endpoint = sessionRecording["endpoint"] as? String {
                    config.snapshotEndpoint = endpoint
                }
                exposures = sessionReplayLock.withLock { () -> [LinkedFlagExposure] in
                    if let generation, isStaleFeatureFlagsLoad(generation) { return [] }
                    return applySessionRecordingConfigLocked(sessionRecording, featureFlags: featureFlags)
                }
            }
            // `$feature_flag_called` reads replay state under sessionReplayLock. The caller reports after the release.
            return exposures
        }

        /// Applies a `sessionRecording` config dict to the in-memory replay state (active flag,
        /// sample rate, minimum duration). The caller must already hold `sessionReplayLock`.
        /// The linked-flag exposures are returned so the caller can report them after releasing the lock.
        private func applySessionRecordingConfigLocked(_ recordingConfig: [String: Any], featureFlags: [String: Any]) -> [LinkedFlagExposure] {
            let gateConfig = Self.linkedFlagFreeConfig(recordingConfig)
            let decision = isRecordingActive(featureFlags, gateConfig)
            sessionReplayFlagActive = decision.active
            sessionReplayLinkedFlagConfigured = Self.hasLinkedFlag(gateConfig)
            recordingSampleRate = parseSampleRate(recordingConfig["sampleRate"])
            recordingMinimumDuration = parseMinimumDuration(recordingConfig["minimumDurationMilliseconds"])
            return Self.linkedFlagExposures(flagKey: decision.flagKey, flagValue: decision.flagValue)
                + applyTriggerGroupsConfigLocked(recordingConfig, featureFlags: featureFlags)
        }

        private func applyTriggerGroupsConfigLocked(_ recordingConfig: [String: Any], featureFlags: [String: Any]) -> [LinkedFlagExposure] {
            let parsed = parseTriggerGroupsConfig(recordingConfig)
            // Push the groups before publishing them, so a reader that sees v2 in effect never
            // evaluates an evaluator still holding no or stale groups.
            let groups = parsed?.groups ?? []
            triggerGroupsEvaluator.onConfig(groups)
            sessionRecordingTriggerGroups = parsed
            return triggerGroupFlagExposures(groups, featureFlags: featureFlags)
        }

        private func triggerGroupFlagExposures(_ groups: [PostHogTriggerGroup], featureFlags: [String: Any]) -> [LinkedFlagExposure] {
            guard reportsReplayFlagExposures else { return [] }
            var seen = Set<String>()
            return groups.compactMap { group -> LinkedFlagExposure? in
                guard group.conditions.hasFlagLeg,
                      let key = group.conditions.flag?.flag,
                      seen.insert(key).inserted,
                      let value = featureFlags[key]
                else { return nil }
                return (key, value)
            }
        }

        /// Parses and validates a sample rate value which may come as a String (from the API JSON)
        /// or as a Number (from cached storage). Returns `nil` if the value is absent, unparseable,
        /// or outside the 0.0–1.0 range.
        private func parseSampleRate(_ raw: Any?) -> Double? {
            let value: Double?
            if let number = raw as? Double {
                value = number
            } else if let number = raw as? NSNumber {
                value = number.doubleValue
            } else if let string = raw as? String {
                value = Double(string)
            } else {
                return nil
            }

            guard let value, value >= 0.0, value <= 1.0 else {
                if let value {
                    hedgeLog("Remote config sampleRate must be between 0.0 and 1.0, got \(value). Ignoring.")
                }
                return nil
            }
            return value
        }

        /// Nil while v2 trigger groups are in effect: per-group sampling replaces the v1 rate.
        func getRecordingSampleRate() -> Double? {
            sessionReplayLock.withLock { sessionRecordingTriggerGroups == nil ? recordingSampleRate : nil }
        }

        /// Parses and validates a minimum duration value which may come as a Number (from the API JSON)
        /// or from cached storage. Returns `nil` if the value is absent, unparseable, or negative.
        /// The value is expected to be in milliseconds.
        private func parseMinimumDuration(_ raw: Any?) -> TimeInterval? {
            let milliseconds: Double?
            if let number = raw as? Double {
                milliseconds = number
            } else if let number = raw as? NSNumber {
                milliseconds = number.doubleValue
            } else if let number = raw as? Int {
                milliseconds = Double(number)
            } else {
                return nil
            }

            guard let milliseconds, milliseconds >= 0 else {
                if let milliseconds {
                    hedgeLog("Remote config minimumDurationMilliseconds must be non-negative, got \(milliseconds). Ignoring.")
                }
                return nil
            }
            return milliseconds / 1_000.0
        }

        func getRecordingMinimumDuration() -> TimeInterval? {
            sessionReplayLock.withLock { recordingMinimumDuration }
        }

        /// While true, the v2 trigger groups replace the v1 recording gates.
        /// Always false under React Native: the JS layer evaluates the groups and starts replay itself.
        func hasSessionRecordingTriggerGroups() -> Bool {
            guard postHogSdkName != "posthog-react-native" else { return false }
            return sessionReplayLock.withLock { sessionRecordingTriggerGroups != nil }
        }

        func onSessionRecordingTriggerEvent(sessionId: String, eventName: String, properties: [String: Any]?) -> Bool {
            triggerGroupsEvaluator.onEvent(
                sessionId: sessionId,
                eventName: eventName,
                eventProperties: properties,
                personProperties: getPersonPropertiesForFlags()
            )
        }

        func rememberSessionRecordingScreen(_ screenName: String) {
            triggerGroupsEvaluator.rememberScreen(screenName)
        }

        func onSessionRecordingSessionChanged(sessionId: String) -> Bool {
            triggerGroupsEvaluator.onSessionChanged(
                sessionId: sessionId,
                personProperties: getPersonPropertiesForFlags()
            )
        }

        func recheckSessionRecordingScreen(sessionId: String) -> Bool {
            triggerGroupsEvaluator.recheckScreen(sessionId: sessionId, personProperties: getPersonPropertiesForFlags())
        }

        func forgetSessionRecordingScreen() {
            triggerGroupsEvaluator.forgetScreen()
        }

        func markSessionRecordingScreenUnchecked() {
            triggerGroupsEvaluator.markScreenUnchecked()
        }

        func isSessionRecordingPermittedByTriggerGroups(sessionId: String) -> Bool {
            decideTriggerGroups(sessionId: sessionId)?.shouldRecord ?? false
        }

        func hasPendingSessionRecordingTriggerGroups(sessionId: String) -> Bool {
            guard let decision = decideTriggerGroups(sessionId: sessionId) else { return false }
            return !decision.shouldRecord && decision.hasPendingGroups
        }

        func getSessionRecordingTriggerGroupsMinimumDuration(sessionId: String) -> TimeInterval? {
            guard let minDurationMs = decideTriggerGroups(sessionId: sessionId)?.minDurationMs else { return nil }
            return TimeInterval(minDurationMs) / 1_000.0
        }

        /// Both from one decision, so a flag change between two reads can't make them disagree. The pending
        /// conditions are empty unless the groups hold the session back, as `hasPendingSessionRecordingTriggerGroups`.
        func sessionRecordingTriggerGroupsDebug(sessionId: String) -> (properties: [String: Any], pendingConditions: [String]) {
            let decision = decideTriggerGroups(sessionId: sessionId) ??
                PostHogTriggerGroupsDecision(
                    shouldRecord: false,
                    hasPendingGroups: false,
                    minDurationMs: nil,
                    groupsCount: 0,
                    matchedGroups: [],
                    pendingConditions: []
                )
            let properties: [String: Any] = [
                "$sdk_debug_replay_remote_trigger_matching_config": "v2_trigger_groups",
                "$sdk_debug_replay_trigger_groups_count": decision.groupsCount,
                "$sdk_debug_replay_matched_recording_trigger_groups": decision.matchedGroups.map { group in
                    [
                        "id": group.id,
                        "name": group.name,
                        "matched": true,
                        "sampled": group.sampled,
                    ]
                },
            ]
            let holdsSession = !decision.shouldRecord && decision.hasPendingGroups
            return (properties, holdsSession ? decision.pendingConditions : [])
        }

        private func decideTriggerGroups(sessionId: String) -> PostHogTriggerGroupsDecision? {
            guard hasSessionRecordingTriggerGroups() else { return nil }
            // Read flags before the evaluator lock: config is pushed under sessionReplayLock, so the reverse order deadlocks.
            var flags = getFeatureFlags()
            if let triggerGroupFlagsForTesting {
                flags = triggerGroupFlagsForTesting(flags)
            }
            return triggerGroupsEvaluator.evaluate(sessionId: sessionId, flags: flags)
        }
    #endif

    private func processErrorTrackingConfig(_ data: [String: Any]?) {
        // fall back to the cached remote config (survives reset()) so autocapture re-arms; only Bool false disables
        let errorTracking: Any? = data?["errorTracking"]
            ?? remoteConfigLock.withLock { getCachedRemoteConfig()?["errorTracking"] }

        if let errorTracking = errorTracking as? Bool {
            errorTrackingLock.withLock {
                autoCaptureExceptions = errorTracking
            }
        } else if let errorTracking = errorTracking as? [String: Any] {
            let enabled = errorTracking["autocaptureExceptions"] as? Bool ?? false
            errorTrackingLock.withLock {
                autoCaptureExceptions = enabled
            }
        }
    }

    private func preloadErrorTrackingConfig() {
        let errorTracking = remoteConfigLock.withLock {
            getCachedRemoteConfig()?["errorTracking"] as? [String: Any]
        }
        if let errorTracking {
            let enabled = errorTracking["autocaptureExceptions"] as? Bool ?? false
            errorTrackingLock.withLock {
                autoCaptureExceptions = enabled
            }
        }
    }

    /// Returns whether autocapture of exceptions is enabled based on the remote config.
    /// The remote config must have `autocaptureExceptions` set to `true` or a dictionary.
    func isAutocaptureExceptionsEnabled() -> Bool {
        errorTrackingLock.withLock { autoCaptureExceptions }
    }

    /// `nil` reports a failed load. Bootstrap notifications leave the latest load outcome unchanged.
    private func notifyFeatureFlags(_ featureFlags: [String: Any]?, isBootstrap: Bool = false, generation: Int? = nil) {
        let generation = generation ?? featureFlagsLock.withLock { featureFlagsResetGeneration }
        DispatchQueue.main.async {
            // A reset() since this was sent discarded these flags; the post-reset load notifies instead.
            guard !self.isStaleFeatureFlagsLoad(generation) else { return }
            if !isBootstrap {
                self.latestFeatureFlagsLoadFailed = featureFlags == nil
            }
            self.onFeatureFlagsLoaded.invoke(featureFlags)
        }
    }

    /// Snapshots the cached flags for a failed load. Taken before listeners and callbacks run.
    private func failedLoadResult() -> FeatureFlagsLoadResult {
        let cached = featureFlagsLock.withLock { getCachedFeatureFlags() ?? [:] }
        return FeatureFlagsLoadResult(featureFlags: nil, lastKnownFeatureFlags: cached)
    }

    private func isStaleFeatureFlagsLoad(_ generation: Int) -> Bool {
        featureFlagsLock.withLock { featureFlagsResetGeneration != generation }
    }

    /// Ends a load that reset() discarded without writing the cache or notifying listeners. Its callback
    /// is moved onto the queued post-reset load, so the caller gets that load's result instead.
    private func releaseStaleFeatureFlagsLoad(callback: ((FeatureFlagsLoadResult) -> Void)?) {
        hedgeLog("Dropping a feature flags response requested before reset()")
        let (pending, surveyWaiters) = takeNextFeatureFlagsLoad(staleCallback: callback)
        if let pending {
            startPendingFeatureFlagsLoad(pending)
        } else {
            for waiter in surveyWaiters {
                waiter(nil)
            }
            callback?(failedLoadResult())
        }
    }

    /// Marks the current load finished and takes the queued one, if any. Without a queued load it
    /// takes the survey waiters instead. A `staleCallback` is appended to the queued load's callbacks.
    private func takeNextFeatureFlagsLoad(
        staleCallback: ((FeatureFlagsLoadResult) -> Void)? = nil
    ) -> (PendingFeatureFlagsRequest?, [([String: Any]?) -> Void]) {
        loadingFeatureFlagsLock.withLock {
            self.loadingFeatureFlags = false
            self.activeFeatureFlagsRequestContext = nil
            var req = self.pendingFeatureFlagsRequest
            if let pending = req, let staleCallback {
                req = pending.appending(staleCallback)
            }
            self.pendingFeatureFlagsRequest = nil
            guard req == nil else { return (req, []) }
            let waiters = self.surveyFeatureFlagsWaiters
            self.surveyFeatureFlagsWaiters = []
            return (nil, waiters)
        }
    }

    private func startPendingFeatureFlagsLoad(_ pending: PendingFeatureFlagsRequest) {
        loadFeatureFlags(
            distinctId: pending.distinctId,
            anonymousId: pending.anonymousId,
            deviceId: pending.deviceId,
            groups: pending.groups,
            generation: pending.generation,
            callback: { result in pending.callbacks.forEach { $0(result) } }
        )
    }

    private func notifyFeatureFlagsAndRelease(_ featureFlags: [String: Any]?, generation: Int) {
        let (pending, surveyWaiters) = takeNextFeatureFlagsLoad()

        if let pending {
            startPendingFeatureFlagsLoad(pending)
        } else {
            for waiter in surveyWaiters {
                waiter(featureFlags)
            }
        }
        notifyFeatureFlags(featureFlags, generation: generation)
    }

    func getFeatureFlags() -> [String: Any]? {
        featureFlagsLock.withLock { getCachedFeatureFlags() }
    }

    func getFeatureFlag(_ key: String) -> Any? {
        getFeatureFlagValue(key) { self.getCachedFeatureFlags() }
    }

    func getFeatureFlagDetails(_ key: String) -> Any? {
        getFeatureFlagValue(key) { self.getCachedFlags() }
    }

    func getFeatureFlagErrors(_ key: String) -> [String] {
        featureFlagsLock.withLock {
            var errors = [String]()
            let details = getCachedFlags()?[key] as? [String: Any]
            if getCachedFeatureFlags()?[key] == nil, details?["failed"] as? Bool == true {
                errors.append("evaluation_failed")
            }
            if getCachedValue(\.errorsWhileComputingFlags, key: .errorsWhileComputingFlags, load: { storage.getBool(forKey: $0) }) == true {
                errors.append("errors_while_computing_flags")
            }
            return errors
        }
    }

    private func getFeatureFlagValue(_ key: String, from getCachedValues: () -> [String: Any]?) -> Any? {
        var flags: [String: Any]?
        featureFlagsLock.withLock {
            flags = getCachedValues()
        }

        return flags?[key]
    }

    /// Whether a bootstrapped flag value counts as enabled (posthog-js `!!value`): a `true` boolean
    /// or a non-empty variant string. A `false` boolean or empty string is disabled and not served.
    private static func isBootstrapFlagEnabled(_ value: Any) -> Bool {
        if let boolValue = value as? Bool { return boolValue }
        if let stringValue = value as? String { return !stringValue.isEmpty }
        return false
    }

    /// Whether the latest delivered attempt to load feature flags failed. Main thread only.
    func didLatestFeatureFlagsLoadFail() -> Bool {
        latestFeatureFlagsLoadFailed
    }

    /// Fires the flags-loaded notification for bootstrapped flags. Called by the SDK at the end of
    /// `setup()`, once its own and its integrations' listeners are subscribed, so it isn't lost
    /// when setup runs off the main thread. One-shot.
    func notifyBootstrappedFlagsIfSeeded() {
        let pending = featureFlagsLock.withLock { () -> Bool in
            defer { bootstrapNotifyPending = false }
            return bootstrapNotifyPending
        }
        if pending {
            notifyFeatureFlags(getFeatureFlags(), isBootstrap: true)
        }
    }

    /// Seeds `config.bootstrap` feature flags and payloads as the served snapshot before the first
    /// `/flags` response. The snapshot wins over any persisted flags (matches posthog-js): it is
    /// applied as a complete replacement, so a returning user's fresh bootstrap takes precedence
    /// until the first `/flags` response replaces it.
    @discardableResult
    private func seedBootstrapFlagsIfNeeded() -> Bool {
        featureFlagsLock.withLock {
            guard !bootstrappedFlags.isEmpty else { return false }
            // Bootstrap replaces the served snapshot and carries no remote evaluation details.
            setCachedFlags([:])
            setCachedErrorsWhileComputingFlags(nil)
            setCachedFeatureFlags(bootstrappedFlags)
            // Bootstrap payloads are already decoded; serialize them like /flags payloads so reads
            // decode every cached payload exactly once (a bootstrapped "123" stays a String).
            setCachedFeatureFlagPayload(bootstrappedPayloads.compactMapValues { payload in
                (try? JSONSerialization.data(withJSONObject: payload, options: .fragmentsAllowed))
                    .flatMap { String(data: $0, encoding: .utf8) }
            })
            return true
        }
    }

    /// Bootstrap enrichment for a single `$feature_flag_called` event.
    struct BootstrapCallMetadata {
        let response: Any
        let payload: Any?
        let usedBootstrapValue: Bool
    }

    /// The bootstrap enrichment for a `$feature_flag_called` event (response, payload, and whether the
    /// bootstrapped value is still in use), read in a single `featureFlagsLock` acquisition so a
    /// concurrent `reset()` can't tear the three reads apart. `nil` when `key` was not bootstrapped.
    func getBootstrapCallMetadata(_ key: String) -> BootstrapCallMetadata? {
        featureFlagsLock.withLock {
            guard let response = bootstrappedFlags[key] else { return nil }
            return BootstrapCallMetadata(
                response: response,
                payload: bootstrappedPayloads[key],
                usedBootstrapValue: !flagsLoadedFromRemote
            )
        }
    }

    /// Whether a `/flags` response has been received this session (in-memory, reset each launch).
    /// Drives `$used_bootstrap_value`: bootstrapped values are "used" until this becomes `true`.
    func hasLoadedFeatureFlagsFromRemote() -> Bool {
        featureFlagsLock.withLock { flagsLoadedFromRemote }
    }

    // To be called after acquiring `featureFlagsLock`
    private func setFlagsLoadedFromRemoteLocked() {
        flagsLoadedFromRemote = true
    }

    private func sanitizePersistedFeatureFlags() {
        featureFlagsLock.withLock {
            let failedKeys = Set((getCachedFlags() ?? [:]).compactMap { key, value in
                (value as? [String: Any])?["failed"] as? Bool == true ? key : nil
            })
            guard !failedKeys.isEmpty else { return }

            if let cached = getCachedFeatureFlags() {
                let sanitized = cached.filter { !failedKeys.contains($0.key) }
                if sanitized.count != cached.count {
                    setCachedFeatureFlags(sanitized)
                }
            }
            if let cached = getCachedFeatureFlagPayload() {
                let sanitized = cached.filter { !failedKeys.contains($0.key) }
                if sanitized.count != cached.count {
                    setCachedFeatureFlagPayload(sanitized)
                }
            }
        }
    }

    // To be called after acquiring `featureFlagsLock`
    private func getCachedFeatureFlagPayload() -> [String: Any]? {
        getCachedDictionary(\.featureFlagPayloads, forKey: .enabledFeatureFlagPayloads)
    }

    // To be called after acquiring `featureFlagsLock`
    private func setCachedFeatureFlagPayload(_ featureFlagPayloads: [String: Any]) {
        setCachedDictionary(featureFlagPayloads, cache: \.featureFlagPayloads, forKey: .enabledFeatureFlagPayloads)
    }

    // To be called after acquiring `featureFlagsLock`
    private func getCachedFeatureFlags() -> [String: Any]? {
        getCachedDictionary(\.featureFlags, forKey: .enabledFeatureFlags)
    }

    // To be called after acquiring `featureFlagsLock`
    private func setCachedFeatureFlags(_ featureFlags: [String: Any]) {
        setCachedDictionary(featureFlags, cache: \.featureFlags, forKey: .enabledFeatureFlags)
    }

    // To be called after acquiring `featureFlagsLock`
    private func setCachedFlags(_ flags: [String: Any]) {
        setCachedDictionary(flags, cache: \.flags, forKey: .flags)
    }

    // To be called after acquiring `featureFlagsLock`
    private func getCachedFlags() -> [String: Any]? {
        getCachedDictionary(\.flags, forKey: .flags)
    }

    private func getCachedDictionary(
        _ cache: ReferenceWritableKeyPath<PostHogRemoteConfig, [String: Any]?>,
        forKey key: PostHogStorage.StorageKey
    ) -> [String: Any]? {
        if self[keyPath: cache] == nil {
            self[keyPath: cache] = storage.getDictionary(forKey: key) as? [String: Any]
        }
        return self[keyPath: cache]
    }

    private func setCachedDictionary(
        _ value: [String: Any],
        cache: ReferenceWritableKeyPath<PostHogRemoteConfig, [String: Any]?>,
        forKey key: PostHogStorage.StorageKey
    ) {
        self[keyPath: cache] = value
        storage.setDictionary(forKey: key, contents: value)
    }

    func setPersonPropertiesForFlags(_ properties: [String: Any]) {
        let didChange = personPropertiesForFlagsLock.withLock {
            let previous = personPropertiesForFlags
            // Merge properties additively, similar to JS SDK behavior
            personPropertiesForFlags.merge(properties, uniquingKeysWith: { _, new in new })
            // Persist to disk
            storage.setDictionary(forKey: .personPropertiesForFlags, contents: personPropertiesForFlags)
            return !NSDictionary(dictionary: personPropertiesForFlags).isEqual(to: previous)
        }
        // Notify subscribers (e.g. surveys) so a survey already on screen can re-resolve its
        // language if the user's `language` property changed. Skipped when the merge changed no
        // value so a `capture()` carrying unchanged person properties doesn't re-run survey
        // translation resolution. Invoked outside the lock so subscribers don't run while we hold it.
        if didChange {
            loadingFeatureFlagsLock.withLock { featureFlagsEvaluationContextVersion += 1 }
            onPersonPropertiesForFlagsChanged.invoke(())
        }
    }

    func resetPersonPropertiesForFlags() {
        let didChange = personPropertiesForFlagsLock.withLock {
            let hadProperties = !personPropertiesForFlags.isEmpty
            personPropertiesForFlags.removeAll()
            // Clear from disk
            storage.setDictionary(forKey: .personPropertiesForFlags, contents: personPropertiesForFlags)
            return hadProperties
        }
        if didChange {
            loadingFeatureFlagsLock.withLock { featureFlagsEvaluationContextVersion += 1 }
            onPersonPropertiesForFlagsChanged.invoke(())
        }
    }

    func setGroupPropertiesForFlags(_ groupType: String, properties: [String: Any]) {
        groupPropertiesForFlagsLock.withLock {
            // Merge properties additively for this group type
            groupPropertiesForFlags[groupType, default: [:]].merge(properties) { _, new in new }
            // Persist to disk
            storage.setDictionary(forKey: .groupPropertiesForFlags, contents: groupPropertiesForFlags)
        }
        loadingFeatureFlagsLock.withLock { featureFlagsEvaluationContextVersion += 1 }
    }

    func resetGroupPropertiesForFlags(_ groupType: String? = nil) {
        groupPropertiesForFlagsLock.withLock {
            if let groupType = groupType {
                groupPropertiesForFlags.removeValue(forKey: groupType)
            } else {
                groupPropertiesForFlags.removeAll()
            }
            // Persist changes to disk
            storage.setDictionary(forKey: .groupPropertiesForFlags, contents: groupPropertiesForFlags)
        }
        loadingFeatureFlagsLock.withLock { featureFlagsEvaluationContextVersion += 1 }
    }

    private func getGroupPropertiesForFlags() -> [String: [String: Any]] {
        groupPropertiesForFlagsLock.withLock {
            groupPropertiesForFlags
        }
    }

    func getPersonPropertiesForFlags() -> [String: Any] {
        let properties = personPropertiesForFlagsLock.withLock { personPropertiesForFlags }
        // `getDefaultPersonProperties()` reaches `setupLock` via `isEnabled()`, so it must not run
        // while `personPropertiesForFlagsLock` is held.
        guard config.setDefaultPersonProperties else { return properties }
        // User-set properties override default properties
        return getDefaultPersonProperties().merging(properties) { _, userValue in userValue }
    }

    private func loadCachedPropertiesForFlags() {
        personPropertiesForFlagsLock.withLock {
            if let cachedPersonProperties = storage.getDictionary(forKey: .personPropertiesForFlags) as? [String: Any] {
                personPropertiesForFlags = cachedPersonProperties
            }
        }

        groupPropertiesForFlagsLock.withLock {
            if let cachedGroupProperties = storage.getDictionary(forKey: .groupPropertiesForFlags) as? [String: [String: Any]] {
                groupPropertiesForFlags = cachedGroupProperties
            }
        }
    }

    func getFeatureFlagPayload(_ key: String) -> Any? {
        var flags: [String: Any]?
        featureFlagsLock.withLock {
            flags = getCachedFeatureFlagPayload()
        }

        return Self.decodePayload(flags?[key], key: key)
    }

    /// Decodes a cached payload, which is stored as serialized JSON (mimicking posthog-js's `JSON.parse`).
    /// Malformed, empty, or whitespace-only input returns `nil`, never the raw string.
    private static func decodePayload(_ value: Any?, key: String) -> Any? {
        guard let serialized = value as? String else { return value }
        do {
            return try JSONSerialization.jsonObject(with: Data(serialized.utf8), options: .fragmentsAllowed)
        } catch {
            hedgeLog("Ignoring malformed payload for feature flag \(key): \(error)")
            return nil
        }
    }

    func getFeatureFlagResult(_ key: String) -> PostHogFeatureFlagResult? {
        var flagValue: Any?
        var payloadValue: Any?

        featureFlagsLock.withLock {
            flagValue = getCachedFeatureFlags()?[key]
            payloadValue = getCachedFeatureFlagPayload()?[key]
        }

        guard flagValue != nil else { return nil }

        return makeFeatureFlagResult(key: key, flagValue: flagValue, payloadValue: payloadValue)
    }

    func getAllFeatureFlagResults() -> [PostHogFeatureFlagResult]? {
        var flags: [String: Any]?
        var payloads: [String: Any]?

        featureFlagsLock.withLock {
            flags = getCachedFeatureFlags()
            payloads = getCachedFeatureFlagPayload()
        }

        guard let flags else { return nil }

        return flags.map { key, value in
            makeFeatureFlagResult(key: key, flagValue: value, payloadValue: payloads?[key])
        }
    }

    private func makeFeatureFlagResult(key: String, flagValue: Any?, payloadValue: Any?) -> PostHogFeatureFlagResult {
        let payload = Self.decodePayload(payloadValue, key: key)

        let isEnabled: Bool
        let variant: String?

        if let stringValue = flagValue as? String {
            isEnabled = !stringValue.isEmpty
            variant = stringValue
        } else if let boolValue = flagValue as? Bool {
            isEnabled = boolValue
            variant = nil
        } else {
            isEnabled = false
            variant = nil
        }

        return PostHogFeatureFlagResult(
            key: key,
            enabled: isEnabled,
            variant: variant,
            payload: payload
        )
    }

    // To be called after acquiring `featureFlagsLock`
    private func setCachedRequestId(_ value: String?) {
        setCachedValue(value, cache: \.requestId, key: .requestId) { key, value in
            storage.setString(forKey: key, contents: value)
        }
    }

    // To be called after acquiring `featureFlagsLock`
    private func setCachedEvaluatedAt(_ value: Int?) {
        setCachedValue(value, cache: \.evaluatedAt, key: .evaluatedAt) { key, value in
            storage.setInt(forKey: key, contents: value)
        }
    }

    // To be called after acquiring `featureFlagsLock`
    private func setCachedMinimalFlagCalledEvents(_ value: Bool?) {
        setCachedValue(value, cache: \.minimalFlagCalledEvents, key: .minimalFlagCalledEvents) { key, value in
            storage.setBool(forKey: key, contents: value)
        }
    }

    // To be called after acquiring `featureFlagsLock`
    private func setCachedErrorsWhileComputingFlags(_ value: Bool?) {
        setCachedValue(value, cache: \.errorsWhileComputingFlags, key: .errorsWhileComputingFlags) { key, value in
            storage.setBool(forKey: key, contents: value)
        }
    }

    private func getCachedValue<T>(
        _ cache: ReferenceWritableKeyPath<PostHogRemoteConfig, T?>,
        key: PostHogStorage.StorageKey,
        load: (PostHogStorage.StorageKey) -> T?
    ) -> T? {
        if self[keyPath: cache] == nil {
            self[keyPath: cache] = load(key)
        }
        return self[keyPath: cache]
    }

    private func setCachedValue<T>(
        _ value: T?,
        cache: ReferenceWritableKeyPath<PostHogRemoteConfig, T?>,
        key: PostHogStorage.StorageKey,
        persist: (PostHogStorage.StorageKey, T) -> Void
    ) {
        self[keyPath: cache] = value
        if let value {
            persist(key, value)
        } else {
            storage.remove(key: key)
        }
    }

    private func normalizeResponse(_ data: inout [String: Any]) {
        if let flagsV4 = data["flags"] as? [String: Any] {
            var featureFlags = [String: Any]()
            var featureFlagsPayloads = [String: Any]()
            for (key, value) in flagsV4 {
                if let flag = value as? [String: Any] {
                    guard flag["failed"] as? Bool != true else { continue }
                    if let variant = flag["variant"] as? String {
                        featureFlags[key] = variant
                        // If there's a variant, the flag is enabled, so we can store the payload
                        if let metadata = flag["metadata"] as? [String: Any],
                           let payload = metadata["payload"]
                        {
                            featureFlagsPayloads[key] = payload
                        }
                    } else {
                        let enabled = flag["enabled"] as? Bool
                        featureFlags[key] = enabled

                        // Only store payload if the flag is enabled
                        if enabled == true,
                           let metadata = flag["metadata"] as? [String: Any],
                           let payload = metadata["payload"]
                        {
                            featureFlagsPayloads[key] = payload
                        }
                    }
                }
            }
            data["featureFlags"] = featureFlags
            data["featureFlagPayloads"] = featureFlagsPayloads
        }
    }

    private func clearFeatureFlags() {
        featureFlagsLock.withLock {
            clearFeatureFlagsLocked()
        }
    }

    // To be called after acquiring `featureFlagsLock`
    private func clearFeatureFlagsLocked() {
        setCachedFlags([:])
        setCachedFeatureFlags([:])
        setCachedFeatureFlagPayload([:])
        setCachedRequestId(nil) // requestId no longer valid
        setCachedEvaluatedAt(nil) // evaluatedAt no longer valid
        setCachedMinimalFlagCalledEvents(nil) // gate travels with the cached flags; re-arms on the next /flags
        setCachedErrorsWhileComputingFlags(nil)
    }

    /// Clears all cached feature flags, remote config state, and user-specific properties.
    /// This should be called during reset() to ensure stale data from a previous user
    /// doesn't persist in memory after the user switches.
    func clear() {
        // Clear the feature-flag caches and the bootstrap base layer under one lock acquisition:
        // a separate section would let a concurrently-completing /flags load re-seed the previous
        // user's bootstrap (and re-latch flagsLoadedFromRemote) in the gap between the two.
        // Bootstrap is first-session only, so a post-reset user is never served the prior bootstrap.
        featureFlagsLock.withLock {
            clearFeatureFlagsLocked()
            bootstrappedFlags = [:]
            bootstrappedPayloads = [:]
            flagsLoadedFromRemote = false
            // Drop any /flags load still in flight for the previous identity (see loadFeatureFlags).
            featureFlagsResetGeneration += 1
        }

        sessionReplayLock.withLock {
            sessionReplayFlagActive = false
            sessionReplayLinkedFlagConfigured = false
            recordingSampleRate = nil
            #if os(iOS)
                // Trigger groups are project config, not per-user state: keep them across reset()
                // (Android does too) so a trigger event captured before the next /flags response is
                // not lost. Only the evaluator's per-session activation state resets.
                triggerGroupsEvaluator.reset()
            #endif
        }

        errorTrackingLock.withLock {
            autoCaptureExceptions = false
        }

        // Clear person and group properties for flags
        resetPersonPropertiesForFlags()
        resetGroupPropertiesForFlags()

        // Keep the cached remote config (and its fetched state) across reset() — it is project-level,
        // not user data (see #630). Replay re-evaluates the recording flag from it on the next /flags
        // reload, so reset() must not mark it un-fetched: doing so would make replay re-buffer (and then
        // drop) the opening window of post-reset sessions that never re-fetch /config.
    }

    /// Whether a `/config` request has completed at least once (set on both success and failure).
    var hasFetchedRemoteConfig: Bool {
        remoteConfigLock.withLock { remoteConfigDidFetch }
    }

    /// Whether a disk-cached remote config was present at SDK startup (before any live fetch).
    var hasCachedRemoteConfig: Bool {
        remoteConfigLock.withLock { remoteConfigWasCached }
    }

    #if os(iOS)
        func isSessionReplayFlagActive() -> Bool {
            sessionReplayLock.withLock { sessionReplayFlagActive }
        }

        /// Whether recording is gated on a feature flag (vs a plain boolean): the v1 linked flag, or under v2 a
        /// trigger group with a flag condition. The flag's value is only fresh after `/flags`, which lands just
        /// after `/config`, so callers may want to defer flag-dependent decisions to the flags reload rather
        /// than evaluate against the cached flag.
        func isRecordingGatedOnLinkedFlag() -> Bool {
            let sessionRecording = remoteConfigLock.withLock {
                getCachedRemoteConfig()?["sessionRecording"] as? [String: Any]
            }
            guard let sessionRecording else { return false }
            // v2 ignores the v1 `linkedFlag`; the groups' flag conditions take its place. Under React Native
            // the JS layer evaluates the groups, so native has nothing to wait for.
            if let triggerGroups = parseTriggerGroupsConfig(sessionRecording) {
                return postHogSdkName != "posthog-react-native"
                    && triggerGroups.groups.contains { $0.conditions.hasFlagLeg }
            }
            return Self.hasLinkedFlag(sessionRecording)
        }

        /// Whether the cached remote config turns replay off: `sessionRecording` is `false` or the mobile
        /// recordings quota is reached. Reads the cached config, not the derived flag state that `reset()` clears.
        /// Missing config or a failed first fetch is not off.
        func isSessionRecordingRemotelyDisabled() -> Bool {
            remoteConfigLock.withLock {
                guard remoteConfigDidFetch, let cached = getCachedRemoteConfig() else { return false }
                return cached["sessionRecording"] as? Bool == false || Self.isMobileRecordingsQuotaLimited(cached)
            }
        }

        /// Reads `configured` and `activated` under one lock acquisition so both describe the same config generation.
        func sessionReplayLinkedFlagSnapshot() -> (configured: Bool, activated: Bool) {
            sessionReplayLock.withLock {
                (sessionReplayLinkedFlagConfigured, sessionReplayFlagActive)
            }
        }
    #endif

    private func getGroups() -> [String: String] {
        guard let groups = storage.getDictionary(forKey: .groups) as? [String: String] else {
            return [:]
        }
        return groups
    }

    // MARK: Remote Config

    func getRemoteConfig() -> [String: Any]? {
        remoteConfigLock.withLock { getCachedRemoteConfig() }
    }

    private func getCachedRemoteConfig() -> [String: Any]? {
        getCachedDictionary(\.remoteConfig, forKey: .remoteConfig)
    }
}

private struct PendingFeatureFlagsRequest {
    let distinctId: String
    let anonymousId: String?
    let deviceId: String?
    let groups: [String: String]
    /// The reset generation read with this identity, so a reset() before the load starts drops it.
    let generation: Int
    let callbacks: [(FeatureFlagsLoadResult) -> Void]

    func appending(_ callback: @escaping (FeatureFlagsLoadResult) -> Void) -> PendingFeatureFlagsRequest {
        PendingFeatureFlagsRequest(
            distinctId: distinctId,
            anonymousId: anonymousId,
            deviceId: deviceId,
            groups: groups,
            generation: generation,
            callbacks: callbacks + [callback]
        )
    }
}

/// The outcome of one feature flags load, captured once when it completes so every coalesced
/// callback sees the same values even if the cache changes while they run (for example a `reset()`).
struct FeatureFlagsLoadResult {
    /// The loaded flags, or `nil` if the load failed.
    let featureFlags: [String: Any]?
    /// The loaded flags, or the cached flags when the load failed.
    let lastKnownFeatureFlags: [String: Any]
}

#if TESTING
    extension PostHogRemoteConfig {
        /// Force-set the in-memory `sessionReplayFlagActive` value without going through
        /// `processSessionRecordingConfig`, so tests can sequence multiple `applyRemoteConfig`
        /// deliveries with different fresh flag values without spinning up /config + /flags.
        func setSessionReplayFlagActiveForTesting(_ active: Bool) {
            sessionReplayLock.withLock {
                sessionReplayFlagActive = active
            }
        }

        /// Force-set the in-memory recording sample rate, so tests can sequence `applyRemoteConfig`
        /// deliveries that sample the current session out and back in without a live /config.
        func setRecordingSampleRateForTesting(_ sampleRate: Double?) {
            sessionReplayLock.withLock {
                recordingSampleRate = sampleRate
            }
        }

        /// Force-set the in-memory v1 minimum duration, so tests can sequence `applyRemoteConfig`
        /// deliveries that lower it while a window is held without a live /config.
        func setRecordingMinimumDurationForTesting(_ minimumDuration: TimeInterval?) {
            sessionReplayLock.withLock {
                recordingMinimumDuration = minimumDuration
            }
        }

        /// Force the "a /config request completed" flag without storing any config data, so tests can
        /// simulate a failed fetch (fetched == true, no cached/live config) without a live request.
        func setRemoteConfigDidFetchForTesting(_ didFetch: Bool) {
            remoteConfigLock.withLock {
                remoteConfigDidFetch = didFetch
            }
        }
    }
#endif

extension PostHogRemoteConfig {
    /// Whether a failed `/config` is waiting for `reloadRemoteConfigIfNotLoaded()` to request it again.
    var hasRemoteConfigRetryPending: Bool {
        remoteConfigLock.withLock { remoteConfigRetryPending }
    }

    /// Requests `/config` again if the last request failed and none has succeeded since setup, for
    /// example a first launch that started without network, so session replay and the rest of the
    /// remote config still load. Called when the network comes back and when the app becomes active.
    func reloadRemoteConfigIfNotLoaded() {
        let shouldRetry = remoteConfigLock.withLock { () -> Bool in
            guard remoteConfigRetryPending else { return false }
            remoteConfigRetryPending = false
            return true
        }
        guard shouldRetry else { return }

        hedgeLog("Remote config hasn't loaded since setup, requesting it again.")
        loadRemoteConfigThenFeatureFlags()
    }
}

// MARK: Push config

extension PostHogRemoteConfig {
    /// Parses the `push` slice and records the app_ids that became registerable since the last read,
    /// so the push handler can re-register a device that was stuck.
    ///
    /// A missing key clears the list rather than keeping it: a server that stops sending the key is
    /// treated as one that never sent it, which means attempt the registration and never silently
    /// withholds a device from a project that has push.
    private func processPushConfig(_ data: [String: Any]?) {
        let appIds = (data?["push"] as? [String: Any])?["appIds"] as? [String]

        pushLock.withLock {
            // Absent for the comparison means the empty set, not unknown. The first launch that ever
            // sees the key therefore treats every configured app_id as new, which re-registers a
            // device that recorded a success while its project had no integration. That costs one
            // request per device, once, and it is the only way to reach a device whose project was
            // configured before it updated to a version that reads this key.
            let previous = Set(pushAppIds ?? [])
            pushAppIds = appIds
            let live = Set(appIds ?? [])
            var newly = live.subtracting(previous)
            // Upgrade recovery: an older SDK cached the whole remote-config blob including push.appIds,
            // so preloadPushConfig seeds pushAppIds and the live response shows no transition. A device
            // stranded by that older SDK would keep its delivered marker forever. The first load after
            // this gate ships treats every currently-registerable app_id as newly registerable so the
            // recovery runs once. The migrated flag is persisted only after the marker clear is durable
            // (see markPushAppIdsMigrated), so a crash in that window re-runs recovery rather than
            // stranding the device.
            if storage.getBool(forKey: .pushAppIdsMigrated) != true {
                newly.formUnion(live)
            }
            newlyRegisterablePushAppIds = newly
        }
    }

    /// Records that the one-time upgrade recovery has run. Called by the push handler once it has
    /// durably cleared any delivered marker, so the flag never advances ahead of the recovery.
    func markPushAppIdsMigrated() {
        storage.setBool(forKey: .pushAppIdsMigrated, contents: true)
    }

    private func preloadPushConfig() {
        let push = remoteConfigLock.withLock {
            getCachedRemoteConfig()?["push"] as? [String: Any]
        }
        if let appIds = push?["appIds"] as? [String] {
            pushLock.withLock {
                pushAppIds = appIds
            }
        }
    }

    /// The app_ids this project accepts push registrations for, or nil when no server has told us.
    func getPushAppIds() -> [String]? {
        pushLock.withLock { pushAppIds }
    }

    /// app_ids that became registerable on the most recent /config read, cleared by reading them.
    /// Draining rather than peeking keeps a device from re-registering on every subsequent load.
    func consumeNewlyRegisterablePushAppIds() -> Set<String> {
        pushLock.withLock { () -> Set<String> in
            let newlyRegisterable = newlyRegisterablePushAppIds
            newlyRegisterablePushAppIds = []
            return newlyRegisterable
        }
    }
}
