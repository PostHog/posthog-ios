//
//  PostHogErrorTrackingAutoCaptureIntegration.swift
//  PostHog
//
//  Created by Ioannis Josephides on 14/12/2025.
//

import Foundation

#if (os(iOS) || os(macOS) || os(tvOS)) && (!SWIFT_PACKAGE || CrashReporting)
    internal import PHPLCrashReporter

    class PostHogErrorTrackingAutoCaptureIntegration: PostHogIntegration {
        private static let integrationInstallState = PostHogIntegrationInstallState()

        static func clearInstalls() {
            integrationInstallState.clear()
            pendingEnableToken = nil
        }

        var requiresSwizzling: Bool { false }

        private weak var postHog: PostHogSDK?
        private var crashReporter: PHPLCrashReporter?
        /// Composes the crash context + exception steps into `customData`.
        private var crashCustomData: PostHogCrashCustomDataWriter?
        private var contextChangedToken: RegistrationToken?
        private var exceptionStepsChangedToken: RegistrationToken?
        private var pendingReplayTouchesChangedToken: RegistrationToken?
        private var remoteConfigLoadedToken: RegistrationToken?
        private var processContextStore: PostHogProcessContextStore?
        private var runStateTracker: PostHogRunStateTracker?
        private var memoryPressureMonitor: PostHogMemoryPressureMonitor?
        #if os(iOS) && !targetEnvironment(macCatalyst) && compiler(>=6.4)
            private var memoryExceptionReporter: PostHogMemoryExceptionReporter?
        #endif
        /// Held while a cached-disabled start waits for a live `/config` that may re-enable autocapture.
        /// Static (like `integrationInstallState`) and retains `self` so the skipped instance survives
        /// until the live config lands; cleared once it does.
        private static var pendingEnableToken: RegistrationToken?

        func install(_ postHog: PostHogSDK) -> PostHogIntegrationInstallResult {
            // Only block install when real config data (a successful live fetch or disk cache)
            // disables autocapture. With no data — first launch, no cache, or a *failed* /config —
            // default to installing so a first-launch crash isn't missed. A failed fetch sets
            // `hasFetchedRemoteConfig` but stores none, so pair it with a data-present check;
            // `hasFetchedRemoteConfig` also flips last (after the config is stored and applied), so
            // the pairing never reads a half-applied live config.
            let hasRemoteConfig = postHog.remoteConfig?.hasCachedRemoteConfig == true
                || (postHog.remoteConfig?.hasFetchedRemoteConfig == true
                    && postHog.remoteConfig?.getRemoteConfig() != nil)
            let disabledByRemoteConfig = hasRemoteConfig && postHog.remoteConfig?.isAutocaptureExceptionsEnabled() == false
            if disabledByRemoteConfig, !Self.capturesLowMemoryKills(postHog) {
                // The native handler can't be torn down once enabled, so a crash during a prior
                // default-on first-launch window may have left a report on disk. Config now says
                // autocapture is disabled, so purge it rather than let a later re-enable transmit
                // a crash that happened while the project was opted out.
                purgePendingCrashReportIfNeeded()
                // An app extension may share its host's storage, where the host keeps kill data for its local setting.
                if Self.ownsKillData, let appFolderUrl = postHog.storage?.appFolderUrl {
                    purgeProcessContexts(postHog)
                    PostHogRunStateTracker.removeSavedState(in: appFolderUrl)
                }

                // The disable verdict may have come purely from a disk-cached config. If the live
                // /config has not landed yet, watch for it: a fresh response that re-enables
                // autocapture should install now rather than wait for the next launch.
                if postHog.remoteConfig?.hasFetchedRemoteConfig == false {
                    watchForRemoteEnable(postHog)
                }
                return .skipped(.disabledByRemoteConfig)
            }

            // Live config enabled autocapture: cancel any pending cached-disabled watch.
            Self.pendingEnableToken = nil

            return installIfNeeded(using: Self.integrationInstallState) {
                if let crashReporter = setupCrashReporter() {
                    self.crashReporter = crashReporter
                    self.postHog = postHog
                    // Read before the crash report below is purged: a crash explains the previous run's end.
                    let hasPendingCrashReport = crashReporter.hasPendingCrashReport()
                    // Note: Order here matters, we need to process any pending crash report before enabling the crash reporter
                    if disabledByRemoteConfig {
                        dropCrashReports(reporter: crashReporter)
                    } else {
                        processPendingCrashReportIfNeeded(reporter: crashReporter)
                    }
                    enableCrashReporter(reporter: crashReporter)

                    // Own the crash `customData`: compose context + steps and write them to the reporter.
                    // `crashReporter` is effectively immortal once enabled, so a strong capture is safe.
                    // Kill detection goes first: the store deletes a context left under this process's ID,
                    // which may be the killed run's.
                    let detectsLowMemoryKills = startLowMemoryKillDetection(postHog, hasPendingCrashReport: hasPendingCrashReport)
                    let processContextStore = startMemoryExceptionReporting(postHog, detectsLowMemoryKills: detectsLowMemoryKills)
                    let crashCustomData = PostHogCrashCustomDataWriter(
                        write: { crashReporter.customData = $0 },
                        persist: processContextStore.map { store in { store.write($0) } }
                    )
                    self.crashCustomData = crashCustomData
                    // Only here for `captureLowMemoryKills`: a crash from this run must not be sent on a later launch.
                    if disabledByRemoteConfig {
                        crashCustomData.setCrashReportsDisabled(true)
                    }
                    contextChangedToken = postHog.onEventContextChanged.subscribe { [weak crashCustomData] context in
                        crashCustomData?.setContext(context)
                    }
                    exceptionStepsChangedToken = postHog.onExceptionStepsChanged.subscribe { [weak crashCustomData] steps in
                        crashCustomData?.setSteps(steps)
                    }
                    if processContextStore != nil {
                        let monitor = PostHogMemoryPressureMonitor { [weak crashCustomData] memory in
                            crashCustomData?.setMemory(memory)
                        }
                        monitor.start()
                        memoryPressureMonitor = monitor
                    }
                    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                        pendingReplayTouchesChangedToken = postHog.onPendingReplayTouchesChanged.subscribe { [weak crashCustomData] touches in
                            crashCustomData?.setReplayTouches(touches)
                        }
                    #endif

                    // If remote config was not yet loaded at install time, subscribe so we can
                    // remove the integration if the freshly-loaded config disables autocapture.
                    if postHog.remoteConfig?.hasFetchedRemoteConfig == false {
                        remoteConfigLoadedToken = postHog.remoteConfig?.onRemoteConfigLoaded.subscribe { [weak self, weak postHog] _ in
                            guard let self, let postHog else { return }
                            self.remoteConfigLoadedToken = nil
                            self.applyLiveRemoteConfig(postHog)
                        }
                    }
                }
            }
        }

        func uninstall(_ postHog: PostHogSDK) {
            uninstallIfNeeded(from: postHog, installedPostHog: self.postHog, state: Self.integrationInstallState) {
                stop()
                #if os(iOS) && !targetEnvironment(macCatalyst) && compiler(>=6.4)
                    memoryExceptionReporter?.stop()
                    memoryExceptionReporter = nil
                #endif
                memoryPressureMonitor?.stop()
                memoryPressureMonitor = nil
                // The saved state goes, so a later kill of this process isn't reported.
                runStateTracker?.stop()
                runStateTracker = nil
                remoteConfigLoadedToken = nil
                contextChangedToken = nil
                exceptionStepsChangedToken = nil
                pendingReplayTouchesChangedToken = nil
                // The native handler can't be torn down once enabled, so a crash after opt-out is still
                // written to disk. Mark the context instead; the next install drops a marked report.
                if postHog.config.optOut {
                    crashCustomData?.markOptedOut()
                    // Keep the saved context: its marker is what drops this process's memory diagnostic on a later launch.
                    processContextStore?.close()
                } else {
                    // The native handler stays enabled, and the replay can't reach the writer once it's released, so
                    // a later crash would carry touches this shutdown discarded.
                    crashCustomData?.setReplayTouches(nil)
                    processContextStore?.removeAll()
                }
                crashCustomData = nil
                processContextStore = nil
                crashReporter = nil
                self.postHog = nil
            }
        }

        func start() {
            // No-op for crash reporting. Always active once installed
        }

        func stop() {
            // No-op for crash reporting. Always active once installed
        }

        // MARK: - Private Methods

        private func setupCrashReporter() -> PHPLCrashReporter? {
            // Configure PHPLCrashReporter
            // Note: Mach exception handling is not available on tvOS, so we fall back to BSD signal handlers
            #if os(tvOS)
                let signalHandlerType: PHPLCrashReporterSignalHandlerType = .BSD
            #else
                let signalHandlerType: PHPLCrashReporterSignalHandlerType = .mach
            #endif

            let config = PHPLCrashReporterConfig(
                signalHandlerType: signalHandlerType,
                symbolicationStrategy: [], // No local symbolication, we'll be doing server-side
                shouldRegisterUncaughtExceptionHandler: true
            )

            guard let reporter = PHPLCrashReporter(configuration: config) else {
                hedgeLog("Failed to create PHPLCrashReporter instance")
                return nil
            }

            return reporter
        }

        /// Starts out-of-memory reporting: MetricKit on iOS 27+, or saving the crash context for low memory
        /// kill detection. Returns the store the crash context must also be written to, or nil where there is
        /// no such reporting.
        private func startMemoryExceptionReporting(_ postHog: PostHogSDK, detectsLowMemoryKills: Bool) -> PostHogProcessContextStore? {
            guard let appFolderUrl = postHog.storage?.appFolderUrl else { return nil }
            let makeStore = {
                PostHogProcessContextStore(directory: appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName))
            }
            #if os(iOS) && !targetEnvironment(macCatalyst) && compiler(>=6.4)
                if #available(iOS 27.0, *) {
                    let store = makeStore()
                    let reporter = PostHogMemoryExceptionReporter(postHog: postHog, contextStore: store)
                    reporter.start()
                    memoryExceptionReporter = reporter
                    processContextStore = store
                    return store
                }
            #endif
            guard detectsLowMemoryKills else { return nil }
            let store = makeStore()
            processContextStore = store
            return store
        }

        /// Whether low memory kills are inferred in this process. `captureLowMemoryKills` is a local
        /// setting, so it keeps the integration running when remote config turns exception autocapture off.
        private static func capturesLowMemoryKills(_ postHog: PostHogSDK) -> Bool {
            #if os(iOS) && !targetEnvironment(macCatalyst) && compiler(>=6.4)
                // MetricKit reports these kills instead, and it follows the remote setting.
                if #available(iOS 27.0, *) { return false }
            #endif
            return supportsLowMemoryKillDetection && captureLowMemoryKillsSetting(postHog)
        }

        private static func captureLowMemoryKillsSetting(_ postHog: PostHogSDK) -> Bool {
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
                postHog.config.errorTrackingConfig.captureLowMemoryKills
            #else
                false
            #endif
        }

        /// Whether this process saves kill data (process contexts and run state), so it may delete it.
        private static var ownsKillData: Bool {
            #if os(iOS) && !targetEnvironment(macCatalyst) && compiler(>=6.4)
                if #available(iOS 27.0, *) { return true }
            #endif
            return supportsLowMemoryKillDetection
        }

        private static var supportsLowMemoryKillDetection: Bool {
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
                // An extension's process is killed whenever the system no longer needs it.
                !isExtension()
            #else
                false
            #endif
        }

        /// Reports the previous run's end if it looks like a low memory kill, then starts recording this run.
        /// Returns whether this run is recorded.
        private func startLowMemoryKillDetection(_ postHog: PostHogSDK, hasPendingCrashReport: Bool) -> Bool {
            guard let appFolderUrl = postHog.storage?.appFolderUrl else { return false }
            #if os(iOS) && !targetEnvironment(macCatalyst) && compiler(>=6.4)
                if #available(iOS 27.0, *) {
                    // MetricKit reports these kills with a stack trace, so nothing is inferred.
                    PostHogRunStateTracker.removeSavedState(in: appFolderUrl)
                    return false
                }
            #endif
            // An app extension may share its host's storage, so it leaves the host's saved state alone.
            guard Self.supportsLowMemoryKillDetection else {
                if Self.captureLowMemoryKillsSetting(postHog) {
                    hedgeLog("captureLowMemoryKills is ignored: low memory kills are not detected in app extensions")
                }
                return false
            }
            guard Self.captureLowMemoryKillsSetting(postHog) else {
                // Without this setting nothing saves or prunes contexts here, and they hold identity and properties.
                PostHogRunStateTracker.removeSavedState(in: appFolderUrl)
                purgeProcessContexts(postHog)
                return false
            }

            let current = PostHogRunStateTracker.currentState()
            let tracker = PostHogRunStateTracker(directory: appFolderUrl, current: current)
            runStateTracker = tracker
            let lifecycle = DI.main.appLifecyclePublisher
            // UIKit's state can only be read on main. Off main, it's sampled there once it can be.
            let previous = tracker.start(isActive: { Thread.isMainThread && lifecycle.isActive })
            if !Thread.isMainThread {
                DispatchQueue.main.async { [weak tracker] in
                    tracker?.setInitialForeground(lifecycle.isActive)
                }
            }
            guard let previous,
                  PostHogLowMemoryKillDetector.wasLowMemoryKill(previous: previous, current: current, hasPendingCrashReport: hasPendingCrashReport)
            else { return true }

            let contexts = appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName)
            let saved = PostHogProcessContextStore.takeContext(in: contexts, pid: previous.pid, launchId: previous.launchId)
            // Whichever was written last is closest to when the process was killed.
            // Compares time intervals: see `takeContext(pid:notAfter:)` on `Date` comparisons in Xcode 27.2.
            let lastWritten = saved?.lastWritten.timeIntervalSinceReferenceDate ?? 0
            let timestamp = Date(timeIntervalSinceReferenceDate: max(previous.updatedAt.timeIntervalSinceReferenceDate, lastWritten))
            if PostHogTerminationReport.capture(PostHogLowMemoryKillDetector.exceptionProperties(), saved: saved?.context,
                                                timestamp: timestamp, postHog: postHog)
            {
                hedgeLog("Low memory kill of the previous run reported")
            }
            return true
        }

        /// Deletes saved kill data when `autoCapture` is off, since the integration that would clean it up
        /// doesn't install. Leaves it alone where another process sharing the storage may own it.
        static func removeKillDataIfAutoCaptureIsOff(_ postHog: PostHogSDK) {
            // An app extension with autoCapture off may share storage with a host that has it on.
            guard !postHog.config.errorTrackingConfig.autoCapture, ownsKillData, !isExtension(),
                  let appFolderUrl = postHog.storage?.appFolderUrl
            else { return }
            PostHogRunStateTracker.removeSavedState(in: appFolderUrl)
            try? FileManager.default.removeItem(at: appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName))
        }

        /// Saved contexts hold identity and event properties, so they go when autocapture is disabled.
        private func purgeProcessContexts(_ postHog: PostHogSDK) {
            guard let appFolderUrl = postHog.storage?.appFolderUrl else { return }
            try? FileManager.default.removeItem(at: appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName))
        }

        /// Removes the integration if the live config disables exception autocapture, unless it's kept for
        /// `captureLowMemoryKills`. This run's crash reports are then dropped.
        private func applyLiveRemoteConfig(_ postHog: PostHogSDK) {
            let enabled = postHog.remoteConfig?.isAutocaptureExceptionsEnabled() != false
            if enabled || Self.capturesLowMemoryKills(postHog) {
                crashCustomData?.setCrashReportsDisabled(!enabled)
            } else {
                postHog.removeIntegration(self)
            }
        }

        /// For a run kept only for `captureLowMemoryKills` while remote config has exception autocapture off:
        /// discards the pending crash report, and marks this run's crash reports to be dropped. Called before the
        /// handler is enabled, so a crash during the rest of startup is dropped too.
        private func dropCrashReports(reporter: PHPLCrashReporter) {
            if reporter.hasPendingCrashReport() {
                hedgeLog("Autocapture disabled by remote config, purging pending crash report")
                reporter.purgePendingCrashReport()
            }
            reporter.customData = try? JSONSerialization.data(withJSONObject: [PostHogCrashCustomDataWriter.crashReportsDisabledKey: true])
        }

        private func processPendingCrashReportIfNeeded(reporter: PHPLCrashReporter) {
            // Check for pending crash report FIRST (before enabling for new crashes)
            if reporter.hasPendingCrashReport() {
                hedgeLog("Found pending crash report, processing...")
                processPendingCrashReport()
            }
        }

        /// Discards any on-disk crash report without processing it. Creating the reporter here
        /// only reads/purges the report file; it does not enable the native handler.
        private func purgePendingCrashReportIfNeeded() {
            guard let reporter = setupCrashReporter(), reporter.hasPendingCrashReport() else {
                return
            }
            hedgeLog("Autocapture disabled by remote config, purging pending crash report")
            reporter.purgePendingCrashReport()
        }

        /// Subscribes to the live `/config` for the case where a disk-cached config disabled
        /// autocapture. If the fresh response re-enables it, install the integration. The closure
        /// retains `self` (via the static token) so the skipped instance stays alive until then.
        private func watchForRemoteEnable(_ postHog: PostHogSDK) {
            Self.pendingEnableToken = postHog.remoteConfig?.onRemoteConfigLoaded.subscribe { [self] _ in
                Self.pendingEnableToken = nil
                if postHog.remoteConfig?.isAutocaptureExceptionsEnabled() == true {
                    postHog.addIntegration(self)
                }
            }
        }

        private func enableCrashReporter(reporter: PHPLCrashReporter) {
            // Check for debugger first. Crash handler won't work when debugging
            if PostHogDebugUtils.isDebuggerAttached() {
                hedgeLog("Crash handler is disabled because a debugger is attached. Crashes will be caught by the debugger instead.")
                return
            }

            // Enable crash reporter for this session
            do {
                try reporter.enableAndReturnError()
                hedgeLog("PHPLCrashReporter enabled successfully")
            } catch {
                hedgeLog("Failed to enable PHPLCrashReporter: \(error)")
            }
        }

        private func processPendingCrashReport() {
            guard let crashReporter, let postHog else {
                return
            }

            // Load and purge BEFORE processing to prevent crash loops.
            // If processing itself crashes (e.g., corrupt report), the report is already
            // gone so the app won't crash again on next launch.
            let crashData: Data
            do {
                crashData = try crashReporter.loadPendingCrashReportDataAndReturnError()
            } catch {
                hedgeLog("Failed to load crash report: \(error)")
                crashReporter.purgePendingCrashReport()
                return
            }

            crashReporter.purgePendingCrashReport()

            do {
                let crashReport = try PHPLCrashReport(data: crashData)

                // customData is the saved context with the exception steps recorded before the crash
                // nested under `$exception_steps`.
                var savedContext: [String: Any] = [:]
                var crashSteps: [[String: Any]] = []
                if let customData = crashReport.customData, let decoded = fromJSONData(customData) {
                    savedContext = decoded
                    crashSteps = decoded[PostHogExceptionStepFields.stepsKey] as? [[String: Any]] ?? []
                }

                if savedContext[PostHogCrashCustomDataWriter.optedOutKey] as? Bool == true {
                    hedgeLog("Crash report dropped: it was recorded while opted out")
                    return
                }
                if savedContext[PostHogCrashCustomDataWriter.crashReportsDisabledKey] as? Bool == true {
                    hedgeLog("Crash report dropped: it was recorded while exception autocapture was off in remote config")
                    return
                }

                // Steps alone don't count as a saved context: customData always carries the steps key.
                if savedContext["event_properties"] == nil {
                    savedContext.merge(postHog.crashContextFallback()) { _, fallback in fallback }
                }

                // Extract identity and event properties from saved context
                let crashDistinctId = savedContext["distinct_id"] as? String
                let crashEventProperties = savedContext["event_properties"] as? [String: Any] ?? [:]

                #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
                    // Sent even if the crash itself is ignored below: the touches belong to the replay, not the exception.
                    sendPendingReplayTouches(savedContext[PostHogCrashCustomDataWriter.replayTouchesKey], fallbackDistinctId: crashDistinctId,
                                             postHog: postHog)
                #endif

                // Collect crash-specific event properties (stack traces, exceptions etc)
                let exceptionProperties = PostHogCrashReportProcessor.processReport(crashReport, config: postHog.config.errorTrackingConfig)

                // Merge: crash-time event properties as base, exception properties on top
                var finalProperties = crashEventProperties.merging(exceptionProperties) { _, new in new }

                // Attach steps recorded before the crash, unless the crash context already had them.
                if finalProperties[PostHogExceptionStepFields.stepsKey] == nil, !crashSteps.isEmpty {
                    finalProperties[PostHogExceptionStepFields.stepsKey] = crashSteps
                }

                let ignored = postHog.config.errorTrackingConfig.ignoredExceptionTypes
                if !ignored.isEmpty, PostHogErrorTrackingAutoCaptureIntegration.exceptionListMatchesIgnoredTypes(finalProperties, ignoredTypes: ignored) {
                    hedgeLog("Crash report skipped: exception type is in errorTrackingConfig.ignoredExceptionTypes")
                    return
                }

                // Collect crash timestamp
                let crashTimestamp = PostHogCrashReportProcessor.getCrashTimestamp(crashReport)

                // Capture using internal method and bypass buildProperties
                postHog.captureInternal(
                    "$exception",
                    distinctId: crashDistinctId,
                    properties: finalProperties,
                    timestamp: crashTimestamp,
                    options: savedContext["options"] as? [String: Any],
                    skipBuildProperties: true
                )

                hedgeLog("Crash report processed and captured")
            } catch {
                hedgeLog("Failed to process crash report: \(error)")
            }
        }
    }

    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
        extension PostHogErrorTrackingAutoCaptureIntegration {
            /// Sends the session replay touches that were still waiting to be sent when the app crashed, as a `$snapshot`
            /// for the session they were recorded in, so the crash's replay shows the tap that led to it. Each record
            /// keeps its original timestamp. They skip this launch's replay buffer: they already passed the replay gates
            /// when recorded, and a new session that never reaches its minimum duration would discard them with its own.
            /// The touches carry the distinct ID they were recorded under: the crash context can be newer.
            func sendPendingReplayTouches(_ value: Any?, fallbackDistinctId: String?, postHog: PostHogSDK) {
                // This launch's settings win: the app may have turned replay or touch capture off since the crash.
                guard postHog.config.sessionReplay, postHog.config.sessionReplayConfig.captureTouches,
                      let touches = value as? [String: Any],
                      let sessionId = touches["$session_id"] as? String, !sessionId.isEmpty,
                      let timestamp = touches["timestamp"] as? NSNumber,
                      let records = touches["records"] as? [Any], !records.isEmpty
                else { return }
                postHog.captureInternal(
                    "$snapshot",
                    distinctId: touches["distinct_id"] as? String ?? fallbackDistinctId,
                    properties: [
                        "$snapshot_source": "mobile",
                        "$snapshot_data": records,
                        "$session_id": sessionId,
                        "$window_id": sessionId,
                    ],
                    timestamp: Date(timeIntervalSince1970: timestamp.doubleValue / 1000),
                    bypassReplayBuffer: true
                )
            }
        }
    #endif

    #if TESTING
        extension PostHogErrorTrackingAutoCaptureIntegration {
            var crashReporterForTesting: PHPLCrashReporter? { crashReporter }
        }
    #endif
#else
    // Stub for watchOS/visionOS, where crash reporting is not available, and for SPM builds
    // with the `CrashReporting` trait disabled, where PHPLCrashReporter is not linked.
    class PostHogErrorTrackingAutoCaptureIntegration: PostHogIntegration {
        static func clearInstalls() { /* no-op */ }

        var requiresSwizzling: Bool { false }

        func install(_: PostHogSDK) -> PostHogIntegrationInstallResult {
            // Keep this platform list in sync with the platforms in the gate at the top of the
            // file: a platform added to only one of them reports the wrong skip reason.
            #if os(iOS) || os(macOS) || os(tvOS)
                .skipped(.disabledByPackageTrait)
            #else
                .skipped(.notAvailableOnPlatform)
            #endif
        }

        func uninstall(_: PostHogSDK) { /* no-op */ }
        func start() { /* no-op */ }
        func stop() { /* no-op */ }
    }
#endif

// Platform-neutral: `captureInternal` applies `ignoredExceptionTypes` to every `$exception` on all platforms
extension PostHogErrorTrackingAutoCaptureIntegration {
    /// Returns `true` if any entry in `properties["$exception_list"]` has a
    /// `type` matching one of `ignoredTypes`. Walks the exception list rather
    /// than only the outermost entry so a wrapped exception whose underlying
    /// cause has an ignored type is still suppressed. Match is
    /// case-sensitive and exact. For an `NSException` the type is its `name`,
    /// which can embed free text.
    static func exceptionListMatchesIgnoredTypes(_ properties: [String: Any], ignoredTypes: [String]) -> Bool {
        guard let exceptionList = properties["$exception_list"] as? [[String: Any]] else {
            return false
        }
        let ignored = Set(ignoredTypes)
        return exceptionList.contains { entry in
            guard let exType = entry["type"] as? String else { return false }
            return ignored.contains(exType)
        }
    }
}
