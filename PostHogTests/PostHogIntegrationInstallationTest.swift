//
//  PostHogIntegrationInstallationTest.swift
//  PostHog
//
//  Created by Yiannis Josephides on 19/02/2025.
//

@_spi(PostHogInternal) @testable import PostHog
import Testing
import XCTest

#if (os(iOS) || os(macOS) || os(tvOS)) && (!SWIFT_PACKAGE || CrashReporting)
    import PHPLCrashReporter
#endif

@Suite("Test integration installation", .serialized)
class PostHogIntegrationInstallationTest {
    var server: MockPostHogServer!

    init() {
        server = MockPostHogServer()
        server.start()
        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            PostHogReplayIntegration.clearInstalls()
        #endif
        #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
            PostHogSurveyIntegration.clearInstalls()
        #endif
        #if os(iOS) || targetEnvironment(macCatalyst)
            PostHogAutocaptureIntegration.clearInstalls()
        #endif
        #if os(iOS) || os(macOS)
            PostHogPushNotificationOpenIntegration.clearInstalls()
        #endif
        #if os(iOS)
            PostHogPushNotificationSubscriptionIntegration.clearInstalls()
        #endif
        PostHogAppLifeCycleIntegration.clearInstalls()
        PostHogScreenViewIntegration.clearInstalls()
        #if os(iOS) || os(macOS) || os(tvOS)
            PostHogErrorTrackingAutoCaptureIntegration.clearInstalls()
        #endif
    }

    deinit {
        server.stop()
        server = nil
    }

    private func getSut(
        projectToken: String,
        sessionReplay: Bool = false,
        surveys: Bool = false,
        captureApplicationLifecycleEvents: Bool = false,
        captureScreenViews: Bool = false,
        captureElementInteractions: Bool = false,
        disableRemoteConfig: Bool = true,
        errorTrackingAutoCapture: Bool = false,
        enableSwizzling: Bool = true,
        capturePushNotificationOpened: Bool = false,
        capturePushNotificationSubscriptions: Bool = false,
        flushAt: Int? = nil,
        beforeSend: ((PostHogEvent) -> PostHogEvent?)? = nil
    ) -> PostHogSDK {
        let config = PostHogConfig(projectToken: projectToken, host: "http://localhost:9001")
        if let beforeSend {
            config.setBeforeSend(beforeSend)
        }
        if let flushAt {
            config.flushAt = flushAt
            config.disableQueueTimerForTesting = true
        }
        config.captureApplicationLifecycleEvents = captureApplicationLifecycleEvents
        config.disableRemoteConfigForTesting = disableRemoteConfig
        config.disableFlushOnBackgroundForTesting = true
        config.disableReachabilityForTesting = true
        config.enableSwizzling = enableSwizzling

        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            config.sessionReplay = sessionReplay
        #endif
        #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
            config._surveys = surveys
        #endif

        #if os(iOS) || targetEnvironment(macCatalyst)
            config.captureElementInteractions = captureElementInteractions
        #endif

        #if os(iOS) || os(macOS)
            // Keep push integrations opt-in per test; they default to true otherwise.
            config.capturePushNotificationSubscriptions = capturePushNotificationSubscriptions
            config.capturePushNotificationOpened = capturePushNotificationOpened
        #endif

        config.captureScreenViews = captureScreenViews
        #if !SWIFT_PACKAGE || CrashReporting
            config.errorTrackingConfig.autoCapture = errorTrackingAutoCapture
        #endif

        let storage = PostHogStorage(config)
        storage.reset()

        return PostHogSDK.with(config)
    }

    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
        @Test("replay integration installed only once, on first instance")
        func replayIntegrationInstalledOnce() {
            let first = getSut(projectToken: "test_project_token", sessionReplay: true)
            let second = getSut(projectToken: "test_project_token", sessionReplay: true)

            #expect(first.getReplayIntegration() != nil)
            #expect(second.getReplayIntegration() == nil)

            first.close()
            second.close()
        }
    #endif

    #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
        @Test("surveys integration installs even when swizzling is disabled")
        func surveysIntegrationInstalledWithoutSwizzling() {
            let sut = getSut(projectToken: "test_project_token", surveys: true, enableSwizzling: false)
            defer { sut.close() }

            #expect(sut.getSurveysIntegration() != nil)
        }
    #endif

    #if os(iOS) || targetEnvironment(macCatalyst)
        @Test("autocapture integration installed only once, on first instance")
        func autocaptureIntegrationInstalledOnce() async {
            let first = getSut(projectToken: "test_project_token", captureElementInteractions: true)
            let second = getSut(projectToken: "test_project_token", captureElementInteractions: true)

            #expect(first.getAutocaptureIntegration() != nil)
            #expect(second.getAutocaptureIntegration() == nil)

            first.close()
            second.close()
        }
    #endif

    @Test("app life cycle event capture belongs to the first enabled instance", arguments: [false, true])
    func appLifeCycleIntegrationInstalledOnce(captureLifecycle: Bool) async {
        let first = getSut(projectToken: "test_project_token", captureApplicationLifecycleEvents: captureLifecycle)
        let second = getSut(projectToken: "test_project_token", captureApplicationLifecycleEvents: true)

        #expect(first.getAppLifeCycleIntegration() != nil)
        if captureLifecycle {
            #expect(second.getAppLifeCycleIntegration() == nil)
        } else {
            #expect(second.getAppLifeCycleIntegration() != nil)
        }

        first.close()
        second.close()
    }

    @Test("lifecycle ownership is released when the SDK is released", arguments: [false, true])
    func lifecycleOwnershipReleasedWithSDK(explicitClose: Bool) throws {
        var first: PostHogSDK? = getSut(
            projectToken: "test_project_token",
            captureApplicationLifecycleEvents: true,
            enableSwizzling: false
        )
        weak var released = first
        #expect(first?.getAppLifeCycleIntegration() != nil)
        if explicitClose {
            first?.close()
        }
        first = nil
        try #require(released == nil)

        let replacement = getSut(
            projectToken: "test_project_token",
            captureApplicationLifecycleEvents: true,
            enableSwizzling: false
        )
        defer { replacement.close() }
        #expect(replacement.getAppLifeCycleIntegration() != nil)
    }

    @Test("screen view integration installed only once, on first instance")
    func screenViewIntegrationInstalledOnce() async {
        let first = getSut(projectToken: "test_project_token", captureScreenViews: true)
        let second = getSut(projectToken: "test_project_token", captureScreenViews: true)

        #expect(first.getScreenViewIntegration() != nil)
        #expect(second.getScreenViewIntegration() == nil)

        first.close()
        second.close()
    }

    @Test("a stored opt-in does not install the screen-view integration when the host owns consent")
    func noIntegrationsWhenHostOwnsConsent() async {
        let token = "test_host_consent_\(UUID().uuidString)"
        let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
        config.disableRemoteConfigForTesting = true
        config.disableFlushOnBackgroundForTesting = true
        config.disableReachabilityForTesting = true
        config.captureScreenViews = true
        config.persistOptOut = false
        config.optOut = true

        let storage = PostHogStorage(config)
        defer { storage.reset() }
        storage.setBool(forKey: .optOut, contents: false)

        let sut = PostHogSDK.with(config)
        defer { sut.close() }

        #expect(sut.getScreenViewIntegration() == nil)
        #expect(sut.getAppLifeCycleIntegration() == nil)
    }

    // MARK: - Error tracking integration

    #if (os(iOS) || os(macOS) || os(tvOS)) && (!SWIFT_PACKAGE || CrashReporting)
        @Test("error tracking integration installed on first launch before remote config arrives")
        func errorTrackingInstalledBeforeRemoteConfig() {
            // disableRemoteConfig=true means hasFetchedRemoteConfig stays false.
            // The integration must install by default so a crash on the very first launch
            // (before /config responds) is not silently missed.
            let sut = getSut(
                projectToken: "test_error_tracking_\(UUID().uuidString)",
                disableRemoteConfig: true,
                errorTrackingAutoCapture: true
            )
            defer { sut.close() }

            #expect(sut.getErrorTrackingIntegration() != nil)
        }

        @Test("error tracking integration not installed when disk-cached remote config disables it")
        func errorTrackingNotInstalledWhenRemoteConfigDisables() async {
            // Remote fetch is disabled, so hasFetchedRemoteConfig stays false. The disk-cached config
            // (seeded below) is what flips hasCachedRemoteConfig → true, and with autocaptureExceptions=false
            // that makes the gate skip installation.
            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }
            // Seed disk-cached config with autocapture disabled so hasCachedRemoteConfig → true
            storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": false]])

            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            #expect(sut.getErrorTrackingIntegration() == nil)
        }

        private func lowMemoryKillsSut(captureLowMemoryKills: Bool, seedRunState: Bool = true) -> (PostHogSDK, URL) {
            let config = PostHogConfig(projectToken: "test_error_tracking_\(UUID().uuidString)", host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
                config.errorTrackingConfig.captureLowMemoryKills = captureLowMemoryKills
            #endif
            let storage = PostHogStorage(config)
            storage.reset()
            let runState = storage.appFolderUrl.appendingPathComponent(PostHogRunStateTracker.fileName)
            if seedRunState {
                try? Data("{}".utf8).write(to: runState)
            }
            return (PostHogSDK.with(config), runState)
        }

        private struct LowMemoryKillsSut {
            let sut: PostHogSDK
            let runState: URL
            let contexts: URL
        }

        private func lowMemoryKillsSutWithContext(captureLowMemoryKills: Bool, autoCapture: Bool = true,
                                                  optOut: Bool = false) -> LowMemoryKillsSut
        {
            let config = PostHogConfig(projectToken: "test_error_tracking_\(UUID().uuidString)", host: "http://localhost:9001")
            config.optOut = optOut
            config.disableRemoteConfigForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = autoCapture
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
                config.errorTrackingConfig.captureLowMemoryKills = captureLowMemoryKills
            #endif
            let storage = PostHogStorage(config)
            storage.reset()
            let runState = storage.appFolderUrl.appendingPathComponent(PostHogRunStateTracker.fileName)
            try? Data("{}".utf8).write(to: runState)
            let contexts = storage.appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName)
            try? FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
            try? Data("{}".utf8).write(to: contexts.appendingPathComponent("7.json"))
            return LowMemoryKillsSut(sut: PostHogSDK.with(config), runState: runState, contexts: contexts)
        }

        #if os(macOS)
            @Test("an environment that can't detect low memory kills leaves another process's kill data when remote config disables autocapture")
            func unsupportedEnvironmentKeepsKillDataWhenRemotelyDisabled() throws {
                let config = PostHogConfig(projectToken: "test_error_tracking_\(UUID().uuidString)", host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.disableFlushOnBackgroundForTesting = true
                config.disableReachabilityForTesting = true
                config.errorTrackingConfig.autoCapture = true
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": false]])
                // Left by a host app sharing this storage.
                let runState = storage.appFolderUrl.appendingPathComponent(PostHogRunStateTracker.fileName)
                try Data("{}".utf8).write(to: runState)
                let contexts = storage.appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName)
                try FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
                try Data("{}".utf8).write(to: contexts.appendingPathComponent("7.json"))

                let sut = PostHogSDK.with(config)
                defer { sut.close() }

                #expect(sut.getErrorTrackingIntegration() == nil)
                #expect(FileManager.default.fileExists(atPath: runState.path))
                #expect(FileManager.default.fileExists(atPath: contexts.appendingPathComponent("7.json").path))
            }

            @Test("an environment that can't detect low memory kills leaves the saved run state of another process sharing the storage")
            func unsupportedEnvironmentKeepsRunState() {
                // An app extension sharing its host's app group takes the same path as macOS here.
                let (sut, runState) = lowMemoryKillsSut(captureLowMemoryKills: true)
                defer { sut.close() }

                #expect(sut.getErrorTrackingIntegration() != nil)
                #expect(FileManager.default.fileExists(atPath: runState.path))
            }
        #endif

        #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
            @Test("turning crash autocapture off deletes the saved run state and process contexts")
            func disablingAutoCaptureDeletesKillData() {
                let setup = lowMemoryKillsSutWithContext(captureLowMemoryKills: true, autoCapture: false)
                defer { setup.sut.close() }

                #expect(setup.sut.getErrorTrackingIntegration() == nil)
                #expect(!FileManager.default.fileExists(atPath: setup.runState.path))
                #expect(!FileManager.default.fileExists(atPath: setup.contexts.path))
            }

            @Test("turning low memory kills off deletes the saved kill data on an opted-out launch too")
            func disablingLowMemoryKillsDeletesKillDataWhenOptedOut() {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                let setup = lowMemoryKillsSutWithContext(captureLowMemoryKills: false, optOut: true)
                defer { setup.sut.close() }

                #expect(setup.sut.getErrorTrackingIntegration() == nil)
                #expect(!FileManager.default.fileExists(atPath: setup.runState.path))
                #expect(!FileManager.default.fileExists(atPath: setup.contexts.path))
            }

            @Test("an opted-out launch keeps the saved kill data while low memory kills are on")
            func optedOutLaunchKeepsKillData() {
                let setup = lowMemoryKillsSutWithContext(captureLowMemoryKills: true, optOut: true)
                defer { setup.sut.close() }

                #expect(FileManager.default.fileExists(atPath: setup.runState.path))
                #expect(FileManager.default.fileExists(atPath: setup.contexts.path))
            }

            @Test("turning low memory kills off deletes the saved run state and process contexts")
            func disablingLowMemoryKillsDeletesKillData() throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                let setup = lowMemoryKillsSutWithContext(captureLowMemoryKills: false)
                defer { setup.sut.close() }

                #expect(setup.sut.getErrorTrackingIntegration() != nil)
                #expect(!FileManager.default.fileExists(atPath: setup.runState.path))
                #expect(!FileManager.default.fileExists(atPath: setup.contexts.path))
            }
        #endif

        #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
            @Test("reports a low memory kill of a previous run that had the same process ID as this one")
            func reportsKillWhenProcessIdIsReused() throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration())?.purgePendingCrashReport()

                let config = PostHogConfig(projectToken: "test_error_tracking_\(UUID().uuidString)", host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.disableFlushOnBackgroundForTesting = true
                config.disableReachabilityForTesting = true
                config.disableQueueTimerForTesting = true
                config.flushAt = 1
                config.errorTrackingConfig.autoCapture = true
                config.errorTrackingConfig.captureLowMemoryKills = true
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                // A cached config, as on every launch after the first, so the project setting is known at startup.
                storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": true]])

                // The killed run: same process ID, app, OS and boot as this one, in the foreground.
                var previous = PostHogRunStateTracker.currentState()
                previous.launchId = "killed-run"
                previous.updatedAt = Date().addingTimeInterval(-30)
                previous.isInForeground = true
                previous.debuggerAttached = false
                try JSONSerialization.data(withJSONObject: previous.toJSON())
                    .write(to: storage.appFolderUrl.appendingPathComponent(PostHogRunStateTracker.fileName))
                let contexts = storage.appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName)
                try FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: [
                    "distinct_id": "killed-user",
                    "event_properties": ["$session_id": "killed-session"],
                    PostHogProcessContextStore.launchIdKey: "killed-run",
                ]).write(to: contexts.appendingPathComponent("\(previous.pid).json"))

                let sut = PostHogSDK.with(config)
                defer { sut.close() }

                let event = try #require(getBatchedEvents(server).first { $0.event == "$exception" })
                #expect(event.distinctId == "killed-user")
                #expect(event.properties["$session_id"] as? String == "killed-session")
                #expect(event.properties["$exception_source"] as? String == "ios.low_memory_kill")
            }
        #endif

        #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
            @Test("doesn't report a low memory kill when a live config disabling autocapture lands while it's prepared")
            func skipsKillWhenRemotelyDisabledBeforeReporting() throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration())?.purgePendingCrashReport()

                let config = PostHogConfig(projectToken: "test_error_tracking_\(UUID().uuidString)", host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.disableFlushOnBackgroundForTesting = true
                config.disableReachabilityForTesting = true
                config.disableQueueTimerForTesting = true
                config.flushAt = 1
                config.errorTrackingConfig.autoCapture = true
                config.errorTrackingConfig.captureLowMemoryKills = true
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                // A cached config, as on every launch after the first, so the project setting is known at startup.
                storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": true]])

                var previous = PostHogRunStateTracker.currentState()
                previous.launchId = "killed-run"
                previous.updatedAt = Date().addingTimeInterval(-30)
                previous.isInForeground = true
                previous.debuggerAttached = false
                try JSONSerialization.data(withJSONObject: previous.toJSON())
                    .write(to: storage.appFolderUrl.appendingPathComponent(PostHogRunStateTracker.fileName))
                let contexts = storage.appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName)
                try FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: [
                    "distinct_id": "killed-user",
                    "event_properties": ["$session_id": "killed-session"],
                    PostHogProcessContextStore.launchIdKey: "killed-run",
                ]).write(to: contexts.appendingPathComponent("\(previous.pid).json"))

                PostHogErrorTrackingAutoCaptureIntegration.beforeReportingKillForTesting = { postHog in
                    postHog.remoteConfig?.applyLiveRemoteConfigWithoutNotifyingForTesting(["errorTracking": ["autocaptureExceptions": false]])
                }
                defer { PostHogErrorTrackingAutoCaptureIntegration.beforeReportingKillForTesting = nil }

                let sut = PostHogSDK.with(config)
                defer { sut.close() }

                // Any `$exception` would be queued, and flushed, before this event.
                sut.capture("after setup")
                let events = getBatchedEvents(server)
                #expect(events.contains { $0.event == "after setup" })
                #expect(!events.contains { $0.event == "$exception" })
            }

        #endif

        #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
            /// Saves a killed previous run (same app, OS and boot as this one, in the foreground) and its context.
            private func seedKilledRun(_ storage: PostHogStorage) throws {
                var previous = PostHogRunStateTracker.currentState()
                previous.launchId = "killed-run"
                previous.updatedAt = Date().addingTimeInterval(-30)
                previous.isInForeground = true
                previous.debuggerAttached = false
                try JSONSerialization.data(withJSONObject: previous.toJSON())
                    .write(to: storage.appFolderUrl.appendingPathComponent(PostHogRunStateTracker.fileName))
                let contexts = storage.appFolderUrl.appendingPathComponent(PostHogProcessContextStore.directoryName)
                try FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
                try JSONSerialization.data(withJSONObject: [
                    "distinct_id": "killed-user",
                    "event_properties": ["$session_id": "killed-session"],
                    PostHogProcessContextStore.launchIdKey: "killed-run",
                ]).write(to: contexts.appendingPathComponent("\(previous.pid).json"))
            }

            private func killReportingConfig(liveConfig: Bool, projectToken: String? = nil) -> PostHogConfig {
                let token = projectToken ?? "test_error_tracking_\(UUID().uuidString)"
                let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = !liveConfig
                config.preloadFeatureFlags = false
                config.disableFlushOnBackgroundForTesting = true
                config.disableReachabilityForTesting = true
                config.disableQueueTimerForTesting = true
                config.flushAt = 1
                config.errorTrackingConfig.autoCapture = true
                config.errorTrackingConfig.captureLowMemoryKills = true
                return config
            }

            @Test("waits for the project setting before reporting a low memory kill, and drops it when that setting is off")
            func dropsKillWhenFirstLiveConfigDisables() async throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration())?.purgePendingCrashReport()

                // No cached config, and the live one disabling autocapture arrives after install.
                server.remoteConfigErrorTracking = ["autocaptureExceptions": false]
                server.configResponseDelay = 0.5
                let config = killReportingConfig(liveConfig: true)
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                try seedKilledRun(storage)

                let sut = PostHogSDK.with(config)
                defer { sut.close() }
                await waitUntil(timeout: 10) { sut.getErrorTrackingIntegration() == nil }

                // Any `$exception` would be queued, and flushed, before this event.
                sut.capture("after config")
                let events = getBatchedEvents(server)
                #expect(events.contains { $0.event == "after config" })
                #expect(!events.contains { $0.event == "$exception" })
            }

            @Test("reports a low memory kill once the first live config says autocapture is on")
            func reportsKillWhenFirstLiveConfigEnables() throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration())?.purgePendingCrashReport()

                server.remoteConfigErrorTracking = ["autocaptureExceptions": true]
                server.configResponseDelay = 0.5
                let config = killReportingConfig(liveConfig: true)
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                try seedKilledRun(storage)

                let sut = PostHogSDK.with(config)
                defer { sut.close() }

                let event = try #require(getBatchedEvents(server).first { $0.event == "$exception" })
                #expect(event.distinctId == "killed-user")
                #expect(event.properties["$exception_source"] as? String == "ios.low_memory_kill")
            }

            @Test("opting out before the first live config resolves doesn't drop a previous run's kill")
            func optOutBeforeFirstLiveConfigKeepsPriorKill() async throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration())?.purgePendingCrashReport()

                server.remoteConfigErrorTracking = ["autocaptureExceptions": true]
                server.configResponseDelay = 0.5
                let config = killReportingConfig(liveConfig: true)
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                try seedKilledRun(storage)

                let sut = PostHogSDK.with(config)
                defer { sut.close() }

                sut.optOut()
                await waitUntil(timeout: 10) { sut.remoteConfig?.hasFetchedRemoteConfig == true }
                await MainActor.run {}

                sut.optIn()

                let exception = try #require(getBatchedEvents(server).first { $0.event == "$exception" })
                #expect(exception.distinctId == "killed-user")
                #expect(exception.properties["$exception_source"] as? String == "ios.low_memory_kill")
            }

            @Test("a kill found before the project setting is known is reported on a later launch")
            func unresolvedKillIsReportedOnALaterLaunch() throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration())?.purgePendingCrashReport()

                // Offline: no cached config and no live one, so the setting stays unknown for this launch.
                let config = killReportingConfig(liveConfig: false)
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                try seedKilledRun(storage)

                let offline = PostHogSDK.with(config)
                offline.close()
                PostHogErrorTrackingAutoCaptureIntegration.clearInstalls()

                // The next launch has a cached config turning autocapture on.
                let relaunchConfig = killReportingConfig(liveConfig: false, projectToken: config.projectToken)
                storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": true]])
                let sut = PostHogSDK.with(relaunchConfig)
                defer { sut.close() }

                let event = try #require(getBatchedEvents(server).first { $0.event == "$exception" })
                #expect(event.distinctId == "killed-user")
                #expect(event.properties["$exception_source"] as? String == "ios.low_memory_kill")
            }

            @Test("a kill of a run that was opted in is reported once an opted-out launch opts in again")
            func optedOutLaunchReportsKillAfterOptIn() throws {
                var usesMetricKit = false
                #if os(iOS) && compiler(>=6.4)
                    if #available(iOS 27.0, *) { usesMetricKit = true }
                #endif
                guard !usesMetricKit else { return }
                PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration())?.purgePendingCrashReport()

                let config = killReportingConfig(liveConfig: false)
                config.optOut = true
                let storage = PostHogStorage(config)
                storage.reset()
                defer { storage.reset() }
                storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": true]])
                try seedKilledRun(storage)

                let sut = PostHogSDK.with(config)
                defer { sut.close() }
                #expect(sut.getErrorTrackingIntegration() == nil)

                sut.optIn()

                let event = try #require(getBatchedEvents(server).first { $0.event == "$exception" })
                #expect(event.distinctId == "killed-user")
                #expect(event.properties["$exception_source"] as? String == "ios.low_memory_kill")
            }
        #endif

        #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
            @Test("low memory kills follow the remote exception autocapture setting")
            func lowMemoryKillsFollowRemoteConfig() {
                let token = "test_error_tracking_\(UUID().uuidString)"
                let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.disableFlushOnBackgroundForTesting = true
                config.disableReachabilityForTesting = true
                config.errorTrackingConfig.autoCapture = true
                config.errorTrackingConfig.captureLowMemoryKills = true

                let storage = PostHogStorage(config)
                defer { storage.reset() }
                storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": false]])
                let runState = storage.appFolderUrl.appendingPathComponent(PostHogRunStateTracker.fileName)
                try? Data("{}".utf8).write(to: runState)

                let sut = PostHogSDK.with(config)
                defer { sut.close() }

                #expect(sut.getErrorTrackingIntegration() == nil)
                #expect(!FileManager.default.fileExists(atPath: runState.path))
            }
        #endif

        @Test("error tracking integration uninstalls when a live config disabling autocapture landed before it subscribed")
        func errorTrackingUninstallsWhenRemoteConfigLandedDuringInstall() async {
            // As if the live /config landed while install ran, announced before the subscription existed.
            PostHogErrorTrackingAutoCaptureIntegration.beforeWatchingRemoteConfigForTesting = { postHog in
                postHog.remoteConfig?.applyLiveRemoteConfigWithoutNotifyingForTesting(["errorTracking": ["autocaptureExceptions": false]])
            }
            defer { PostHogErrorTrackingAutoCaptureIntegration.beforeWatchingRemoteConfigForTesting = nil }

            let sut = getSut(projectToken: "test_error_tracking_\(UUID().uuidString)", errorTrackingAutoCapture: true)
            defer { sut.close() }

            await waitUntil(timeout: 5) { sut.getErrorTrackingIntegration() == nil }
            #expect(sut.getErrorTrackingIntegration() == nil)
        }

        @Test("error tracking integration uninstalls when a disabling live config landed during an off-main install")
        func errorTrackingUninstallsWhenRemoteConfigLandedDuringOffMainInstall() async {
            PostHogErrorTrackingAutoCaptureIntegration.beforeWatchingRemoteConfigForTesting = { postHog in
                postHog.remoteConfig?.applyLiveRemoteConfigWithoutNotifyingForTesting(["errorTracking": ["autocaptureExceptions": false]])
            }
            defer { PostHogErrorTrackingAutoCaptureIntegration.beforeWatchingRemoteConfigForTesting = nil }

            let token = "test_error_tracking_\(UUID().uuidString)"
            let sut = await withCheckedContinuation { continuation in
                DispatchQueue.global().async {
                    continuation.resume(returning: self.getSut(projectToken: token, errorTrackingAutoCapture: true))
                }
            }
            defer { sut.close() }

            await waitUntil(timeout: 5) { sut.getErrorTrackingIntegration() == nil }
            #expect(sut.getErrorTrackingIntegration() == nil)
        }

        @Test("error tracking integration still uninstalls when reset() runs before main drains a disabling live config")
        func errorTrackingUninstallsWhenResetRunsBeforeMainDrainsDisablingConfig() async throws {
            server.remoteConfigErrorTracking = ["autocaptureExceptions": false]
            // Lands after install, which would otherwise skip the integration.
            server.configResponseDelay = 0.1
            server.flagsResponseDelay = 0.2

            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = false
            config.preloadFeatureFlags = false
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }
            storage.remove(key: .remoteConfig)

            let sut: PostHogSDK = try await MainActor.run {
                let sut = PostHogSDK.with(config)
                #expect(sut.getErrorTrackingIntegration() != nil)
                let deadline = Date().addingTimeInterval(5)
                while sut.remoteConfig?.hasFetchedRemoteConfig != true, Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.01)
                }
                try #require(sut.remoteConfig?.hasFetchedRemoteConfig == true)
                // Before main runs the queued onRemoteConfigLoaded.
                sut.reset()
                return sut
            }
            defer { sut.close() }

            await MainActor.run {}
            await MainActor.run {}
            try await Task.sleep(nanoseconds: 400_000_000)
            await MainActor.run {}

            #expect(sut.getErrorTrackingIntegration() == nil)
        }

        /// Only detects the race under Thread Sanitizer (`swift test --sanitize=thread`).
        @Test("opting out off main while main applies the remote config is thread-safe")
        func offMainOptOutRacingApplyRemoteConfigIsThreadSafe() async {
            // Kept alive so the work queued on main still finds them.
            var kept: [(sdk: PostHogSDK, integration: PostHogErrorTrackingAutoCaptureIntegration?)] = []
            defer { kept.forEach { $0.sdk.close() } }
            for _ in 0 ..< 50 {
                let token = "test_error_tracking_\(UUID().uuidString)"
                let created = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        let sdk = self.getSut(projectToken: token, disableRemoteConfig: true, errorTrackingAutoCapture: true)
                        let integration = sdk.getErrorTrackingIntegration()
                        sdk.optOut()
                        continuation.resume(returning: (sdk, integration))
                    }
                }
                kept.append(created)
                await MainActor.run {}
            }
            #expect(kept.allSatisfy { $0.integration != nil && $0.sdk.getErrorTrackingIntegration() == nil })
        }

        @Test("removing an integration that's no longer installed doesn't clear the install state of its replacement")
        func staleRemoveIntegrationDoesNotClearInstallState() throws {
            let first = getSut(projectToken: "test_error_tracking_\(UUID().uuidString)", errorTrackingAutoCapture: true)
            defer { first.close() }
            let staleIntegration = try #require(first.getErrorTrackingIntegration())

            first.optOut()
            first.optIn()
            let activeIntegration = try #require(first.getErrorTrackingIntegration())
            try #require(activeIntegration !== staleIntegration)

            first.removeIntegration(staleIntegration)

            #expect(first.getErrorTrackingIntegration() === activeIntegration)
            let second = getSut(projectToken: "test_error_tracking_\(UUID().uuidString)", errorTrackingAutoCapture: true)
            defer { second.close() }
            #expect(second.getErrorTrackingIntegration() == nil)
        }

        @Test("error tracking integration uninstalls when a live config has no error tracking setting")
        func errorTrackingUninstallsWhenRemoteConfigOmitsErrorTracking() async {
            server.remoteConfigErrorTracking = nil
            server.configResponseDelay = 0.5

            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = false
            config.preloadFeatureFlags = false
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }
            storage.remove(key: .remoteConfig)

            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            #expect(sut.getErrorTrackingIntegration() != nil)
            await waitUntil(timeout: 10) { sut.getErrorTrackingIntegration() == nil }
            #expect(sut.getErrorTrackingIntegration() == nil)
        }

        @Test("error tracking integration uninstalls when remote config loads with autocapture disabled")
        func errorTrackingUninstallsWhenRemoteConfigDisables() async {
            // Start with no cached config (hasFetchedRemoteConfig=false) → integration installs.
            // Then simulate remote config arriving with autocaptureExceptions=false → integration uninstalls.
            server.remoteConfigErrorTracking = ["autocaptureExceptions": false]
            // Hold the /config response so the installed-by-default state is observable before it lands.
            server.configResponseDelay = 0.5

            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = false
            config.preloadFeatureFlags = false
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }
            // Ensure no cached remote config so hasFetchedRemoteConfig starts false
            storage.remove(key: .remoteConfig)

            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            // Before /config arrives the integration must be installed (default-on)
            #expect(sut.getErrorTrackingIntegration() != nil)

            // Poll for the end state rather than awaiting onRemoteConfigLoaded: multicast callbacks
            // are unordered, so a subscriber can be notified before the integration's own removal
            // callback has run.
            await waitUntil(timeout: 10) { sut.getErrorTrackingIntegration() == nil }

            // After /config with autocaptureExceptions=false the integration must be removed
            #expect(sut.getErrorTrackingIntegration() == nil)
        }

        @Test("error tracking integration stays installed when remote config loads with autocapture enabled")
        func errorTrackingStaysInstalledWhenRemoteConfigEnables() async throws {
            server.remoteConfigErrorTracking = ["autocaptureExceptions": true]

            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = false
            config.preloadFeatureFlags = false
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }
            storage.remove(key: .remoteConfig)

            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            #expect(sut.getErrorTrackingIntegration() != nil)

            // onRemoteConfigLoaded is enqueued on main before hasFetchedRemoteConfig flips, so a
            // main-queue hop after the flag flips guarantees any removal callback has already run.
            await waitUntil(timeout: 10) { sut.remoteConfig?.hasFetchedRemoteConfig == true }
            try #require(sut.remoteConfig?.hasFetchedRemoteConfig == true)
            await MainActor.run {}

            #expect(sut.getErrorTrackingIntegration() != nil)
        }

        @Test("error tracking integration installs when live remote config enables after a cached-disabled start")
        func errorTrackingInstallsWhenRemoteConfigEnablesAfterCachedDisable() async throws {
            // Disk cache disables autocapture → integration is skipped at startup. The live /config
            // then enables it → the integration must install rather than wait for the next launch.
            server.remoteConfigErrorTracking = ["autocaptureExceptions": true]
            server.configResponseDelay = 0.5

            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = false
            config.preloadFeatureFlags = false
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }
            // Seed cached config with autocapture disabled so the startup gate skips installation.
            storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": false]])

            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            // Cached-disabled: not installed before the live /config lands.
            #expect(sut.getErrorTrackingIntegration() == nil)
            sut.addExceptionStep("before remote enable")

            // Live /config enables autocapture → integration installs.
            await waitUntil(timeout: 10) { sut.getErrorTrackingIntegration() != nil }
            #expect(sut.getErrorTrackingIntegration() != nil)

            // It gets the crash context and steps at once, not at the next change.
            let reporter = try #require(sut.getErrorTrackingIntegration()?.crashReporterForTesting)
            let customData = try crashCustomData(reporter)
            #expect(customData["distinct_id"] as? String == sut.getDistinctId())
            let steps = try #require(customData[PostHogExceptionStepFields.stepsKey] as? [[String: Any]])
            #expect(steps.map { $0[PostHogExceptionStepFields.message] as? String } == ["before remote enable"])
        }

        @Test("error tracking integration stays uninstalled when opted out before live remote config enables it")
        func errorTrackingNotInstalledWhenOptedOutBeforeRemoteConfigEnables() async throws {
            // Cached config disables autocapture → install is skipped and a live-config watcher is
            // registered. The app opts out before /config lands. When /config then enables autocapture,
            // the watcher must not install the integration while the user is opted out.
            server.remoteConfigErrorTracking = ["autocaptureExceptions": true]
            server.configResponseDelay = 0.5

            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = false
            config.preloadFeatureFlags = false
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true
            config.captureApplicationLifecycleEvents = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }
            storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": false]])

            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            #expect(sut.getErrorTrackingIntegration() == nil)

            sut.optOut()
            #expect(sut.isOptOut())
            try #require(sut.remoteConfig?.hasFetchedRemoteConfig == false)

            // onRemoteConfigLoaded is enqueued on main before hasFetchedRemoteConfig flips, so a
            // main-queue hop after the flag flips guarantees the watcher callback has already run.
            await waitUntil(timeout: 10) { sut.remoteConfig?.hasFetchedRemoteConfig == true }
            try #require(sut.remoteConfig?.hasFetchedRemoteConfig == true)
            await MainActor.run {}

            #expect(sut.isOptOut())
            #expect(sut.getErrorTrackingIntegration() == nil)

            // opting back in installs every integration, error tracking included
            sut.optIn()
            #expect(sut.getErrorTrackingIntegration() != nil)
            #expect(sut.getAppLifeCycleIntegration() != nil)
        }

        @Test("error tracking integration installs on re-install after a failed /config fetch")
        func errorTrackingInstallsAfterFailedRemoteConfigFetch() async {
            // A failed /config sets hasFetchedRemoteConfig=true but leaves no config data. A later
            // re-install (here via optIn) must not read that failure as a remote disable — it should
            // install by default, just as a first launch would.
            let token = "test_error_tracking_\(UUID().uuidString)"
            let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.disableReachabilityForTesting = true
            config.errorTrackingConfig.autoCapture = true
            config.optOut = true // integrations are not installed while opted out

            let storage = PostHogStorage(config)
            storage.reset() // no cached config → the only remote state is the simulated failed fetch
            defer { storage.reset() }

            let sut = PostHogSDK.with(config)
            defer { sut.close() }

            #expect(sut.getErrorTrackingIntegration() == nil) // opted out, not installed yet

            // Simulate a completed-but-failed /config: fetched flag set, no config data stored.
            sut.remoteConfig?.setRemoteConfigDidFetchForTesting(true)

            sut.optIn() // triggers re-install with a fetched-but-failed remote config
            #expect(sut.getErrorTrackingIntegration() != nil)
        }

        private func getCrashReportingSut() -> PostHogSDK {
            getSut(projectToken: "test_error_tracking_\(UUID().uuidString)", errorTrackingAutoCapture: true, flushAt: 1)
        }

        /// A live report occasionally fails to decode, so generation is retried (as in the processor tests).
        private func writePendingCrashReport(customData: [String: Any]) throws -> PHPLCrashReporter {
            let reporter = try #require(PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration()))
            reporter.customData = try JSONSerialization.data(withJSONObject: customData)

            var reportData: Data?
            for _ in 0 ..< 5 where reportData == nil {
                let data = try reporter.generateLiveReportAndReturnError()
                if (try? PHPLCrashReport(data: data)) != nil {
                    reportData = data
                }
            }

            let path = try #require(reporter.crashReportPath())
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try #require(reportData).write(to: URL(fileURLWithPath: path))
            try #require(reporter.hasPendingCrashReport())
            return reporter
        }

        private func crashCustomData(_ reporter: PHPLCrashReporter) throws -> [String: Any] {
            try #require(reporter.customData.flatMap { fromJSONData($0) })
        }

        @Test("opting out replaces the crash context with an opted-out marker")
        func optOutMarksCrashContextAsOptedOut() throws {
            let sut = getCrashReportingSut()
            defer { sut.close() }
            let reporter = try #require(sut.getErrorTrackingIntegration()?.crashReporterForTesting)

            let before = try crashCustomData(reporter)
            #expect(before["distinct_id"] != nil)
            #expect(before["event_properties"] != nil)
            #expect(before[PostHogCrashCustomDataWriter.optedOutKey] == nil)

            sut.optOut()

            let after = try crashCustomData(reporter)
            #expect(after[PostHogCrashCustomDataWriter.optedOutKey] as? Bool == true)
            #expect(after["distinct_id"] == nil)
            #expect(after["event_properties"] == nil)
        }

        @Test("closing while opted in leaves the crash context unmarked")
        func closeWhileOptedInKeepsCrashContext() throws {
            let sut = getCrashReportingSut()
            let reporter = try #require(sut.getErrorTrackingIntegration()?.crashReporterForTesting)

            sut.close()

            let after = try crashCustomData(reporter)
            #expect(after[PostHogCrashCustomDataWriter.optedOutKey] == nil)
            #expect(after["distinct_id"] != nil)
        }

        @Test("a pending crash report recorded while opted out is dropped on opt-in")
        func optInDropsCrashReportRecordedWhileOptedOut() throws {
            let sut = getCrashReportingSut()
            defer { sut.close() }
            sut.optOut()

            let reporter = try writePendingCrashReport(customData: [PostHogCrashCustomDataWriter.optedOutKey: true])
            defer { reporter.purgePendingCrashReport() }

            sut.optIn()
            #expect(!reporter.hasPendingCrashReport())

            // Any `$exception` from the pending report would be queued, and flushed, before this event.
            sut.capture("after opt-in")
            let events = getBatchedEvents(server)
            #expect(events.contains { $0.event == "after opt-in" })
            #expect(!events.contains { $0.event == "$exception" })
        }

        @Test("a pending crash report without the opted-out marker is still captured on opt-in")
        func optInCapturesCrashReportRecordedWhileOptedIn() throws {
            let sut = getCrashReportingSut()
            defer { sut.close() }
            sut.optOut()

            let reporter = try writePendingCrashReport(customData: [
                "distinct_id": "crashed-user",
                "event_properties": ["crash_time_prop": "kept"],
            ])
            defer { reporter.purgePendingCrashReport() }

            sut.optIn()

            let events = getBatchedEvents(server)
            let exception = try #require(events.first { $0.event == "$exception" })
            #expect(exception.distinctId == "crashed-user")
            #expect(exception.properties["crash_time_prop"] as? String == "kept")
            #expect(exception.properties["$exception_list"] != nil)
        }

        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            private final class CapturedEvents {
                private let lock = NSLock()
                private var recorded: [PostHogEvent] = []
                var events: [PostHogEvent] {
                    lock.withLock { recorded }
                }

                func record(_ event: PostHogEvent) {
                    lock.withLock { recorded.append(event) }
                }
            }

            private static let crashTouchTimestamp: Int64 = 1_700_000_000_123

            private static let crashTouches: [String: Any] = [
                "distinct_id": "touching-user",
                "$session_id": "crashed-session",
                "timestamp": crashTouchTimestamp,
                "records": [
                    ["type": 3, "timestamp": crashTouchTimestamp, "data": ["type": 7, "x": 10, "y": 20]],
                    ["type": 3, "timestamp": crashTouchTimestamp + 80, "data": ["type": 9, "x": 10, "y": 20]],
                ],
            ]

            /// Writes a pending crash report with `customData`, then reinstalls crash reporting through opt-in, which
            /// processes it as a launch after a crash would. Returns what the SDK captured.
            private func capturePendingCrashReport(customData: [String: Any], sessionReplay: Bool = true,
                                                   captureTouches: Bool = true) throws -> [PostHogEvent]
            {
                let captured = CapturedEvents()
                let sut = getSut(projectToken: "test_error_tracking_\(UUID().uuidString)", sessionReplay: sessionReplay,
                                 errorTrackingAutoCapture: true)
                {
                    captured.record($0)
                    return nil
                }
                defer { sut.close() }
                sut.config.sessionReplayConfig.captureTouches = captureTouches
                sut.optOut()

                let reporter = try writePendingCrashReport(customData: customData)
                defer { reporter.purgePendingCrashReport() }

                sut.optIn()
                #expect(!reporter.hasPendingCrashReport())
                return captured.events
            }

            @Test("touches pending at a crash are sent on the next launch as a $snapshot for the crashed session")
            func pendingReplayTouchesSentAfterCrash() throws {
                let events = try capturePendingCrashReport(customData: [
                    "distinct_id": "crashed-user",
                    "event_properties": ["$session_id": "crashed-session"],
                    PostHogCrashCustomDataWriter.replayTouchesKey: Self.crashTouches,
                ])

                let snapshot = try #require(events.first { $0.event == "$snapshot" })
                // The user the touches were recorded under, not the crash context's newer one.
                #expect(snapshot.distinctId == "touching-user")
                #expect(snapshot.properties["$session_id"] as? String == "crashed-session")
                #expect(snapshot.timestamp.toMillis() == Self.crashTouchTimestamp)
                let records = try #require(snapshot.properties["$snapshot_data"] as? [[String: Any]])
                #expect(records.compactMap { ($0["timestamp"] as? NSNumber)?.int64Value }
                    == [Self.crashTouchTimestamp, Self.crashTouchTimestamp + 80])
                #expect(events.contains { $0.event == "$exception" })
            }

            @Test("touches pending at a crash without their own distinct id are sent under the crash context's")
            func pendingReplayTouchesFallBackToCrashDistinctId() throws {
                var touches = Self.crashTouches
                touches["distinct_id"] = nil
                let events = try capturePendingCrashReport(customData: [
                    "distinct_id": "crashed-user",
                    PostHogCrashCustomDataWriter.replayTouchesKey: touches,
                ])

                let snapshot = try #require(events.first { $0.event == "$snapshot" })
                #expect(snapshot.distinctId == "crashed-user")
            }

            @Test("touches pending at a crash are not sent when the payload is incomplete",
                  arguments: ["empty records", "empty session id", "no timestamp"])
            func pendingReplayTouchesDroppedWhenIncomplete(missing: String) throws {
                var touches = Self.crashTouches
                switch missing {
                case "empty records": touches["records"] = [Any]()
                case "empty session id": touches["$session_id"] = ""
                default: touches["timestamp"] = nil
                }
                let events = try capturePendingCrashReport(customData: [
                    "distinct_id": "crashed-user",
                    PostHogCrashCustomDataWriter.replayTouchesKey: touches,
                ])

                #expect(!events.contains { $0.event == "$snapshot" })
                #expect(events.contains { $0.event == "$exception" })
            }

            @Test("closing removes the pending replay touches from the crash context")
            func closeClearsPendingReplayTouches() throws {
                let sut = getCrashReportingSut()
                let reporter = try #require(sut.getErrorTrackingIntegration()?.crashReporterForTesting)
                sut.onPendingReplayTouchesChanged.invoke(Self.crashTouches)
                #expect(try crashCustomData(reporter)[PostHogCrashCustomDataWriter.replayTouchesKey] != nil)

                sut.close()

                let after = try crashCustomData(reporter)
                #expect(after[PostHogCrashCustomDataWriter.replayTouchesKey] == nil)
                #expect(after["distinct_id"] != nil)
            }

            @Test("touches pending at a crash skip the replay buffer when crash reporting installs after replay")
            func pendingReplayTouchesSkipReplayBufferOnLateInstall() throws {
                // As when a live /config turns exception autocapture on after replay installed.
                let sut = getSut(projectToken: "test_error_tracking_\(UUID().uuidString)", sessionReplay: true, flushAt: 100)
                defer { sut.close() }
                let replayIntegration = try #require(sut.getReplayIntegration())
                let replayQueue = try #require(sut.replayQueue)
                #expect(replayIntegration.isBuffering)
                let depthBefore = replayQueue.depth
                let reporter = try writePendingCrashReport(customData: [
                    "distinct_id": "crashed-user",
                    "event_properties": ["$session_id": "crashed-session"],
                    PostHogCrashCustomDataWriter.replayTouchesKey: Self.crashTouches,
                ])
                defer { reporter.purgePendingCrashReport() }

                sut.addIntegration(PostHogErrorTrackingAutoCaptureIntegration())

                #expect(!reporter.hasPendingCrashReport())
                #expect(replayQueue.bufferDepth == 0)
                #expect(replayQueue.depth == depthBefore + 1)
            }

            @Test("touches pending at a crash are not sent when this launch has replay or touch capture off",
                  arguments: [(false, true), (true, false)])
            func pendingReplayTouchesDroppedWhenReplayOff(sessionReplay: Bool, captureTouches: Bool) throws {
                let events = try capturePendingCrashReport(customData: [
                    "distinct_id": "crashed-user",
                    PostHogCrashCustomDataWriter.replayTouchesKey: Self.crashTouches,
                ], sessionReplay: sessionReplay, captureTouches: captureTouches)

                #expect(!events.contains { $0.event == "$snapshot" })
                #expect(events.contains { $0.event == "$exception" })
            }

            @Test("touches pending at a crash recorded while opted out are not sent")
            func pendingReplayTouchesDroppedWhenOptedOut() throws {
                let events = try capturePendingCrashReport(customData: [
                    PostHogCrashCustomDataWriter.optedOutKey: true,
                    PostHogCrashCustomDataWriter.replayTouchesKey: Self.crashTouches,
                ])

                #expect(!events.contains { $0.event == "$snapshot" })
                #expect(!events.contains { $0.event == "$exception" })
            }
        #endif

        #if os(iOS) && !targetEnvironment(macCatalyst) && compiler(>=6.4)
            @Test("opting out keeps this process's saved context, reduced to the opted-out marker, for a later memory diagnostic")
            func optOutKeepsMarkedProcessContext() throws {
                guard #available(iOS 27.0, *) else { return }
                let sut = getCrashReportingSut()
                defer { sut.close() }
                let contextFile = try #require(sut.storage).appFolderUrl
                    .appendingPathComponent(PostHogProcessContextStore.directoryName)
                    .appendingPathComponent("\(ProcessInfo.processInfo.processIdentifier).json")

                sut.optOut()

                let saved = try #require(fromJSONData(try Data(contentsOf: contextFile)))
                #expect(saved[PostHogCrashCustomDataWriter.optedOutKey] as? Bool == true)
                #expect(saved["distinct_id"] == nil)
                #expect(saved["event_properties"] == nil)
            }
        #endif
    #endif

    #if os(iOS) || os(macOS)
        @Test("push notification opened integration installed only once, on first instance")
        func pushNotificationOpenedIntegrationInstalledOnce() async {
            let first = getSut(projectToken: "test_project_token", capturePushNotificationOpened: true)
            let second = getSut(projectToken: "test_project_token", capturePushNotificationOpened: true)

            #expect(first.getPushNotificationIntegration() != nil)
            #expect(second.getPushNotificationIntegration() == nil)

            first.close()
            second.close()
        }

        @Test("push notification opened integration not installed when the flag is disabled")
        func pushNotificationOpenedIntegrationNotInstalledWhenDisabled() async {
            let sut = getSut(projectToken: "test_project_token", capturePushNotificationOpened: false)

            #expect(sut.getPushNotificationIntegration() == nil)

            sut.close()
        }

        @Test("push notification opened integration skipped when swizzling is disabled")
        func pushNotificationOpenedIntegrationSkippedWithoutSwizzling() async {
            let sut = getSut(projectToken: "test_project_token", enableSwizzling: false, capturePushNotificationOpened: true)

            #expect(sut.getPushNotificationIntegration() == nil)

            sut.close()
        }

    #endif

    #if os(iOS)
        @Test("push notification subscription integration installed only once, on first instance")
        func pushNotificationSubscriptionIntegrationInstalledOnce() async {
            let first = getSut(projectToken: "test_project_token", capturePushNotificationSubscriptions: true)
            let second = getSut(projectToken: "test_project_token", capturePushNotificationSubscriptions: true)

            #expect(first.getPushNotificationSubscriptionIntegration() != nil)
            #expect(second.getPushNotificationSubscriptionIntegration() == nil)

            first.close()
            second.close()
        }

        @Test("push notification subscription integration not installed when the flag is disabled")
        func pushNotificationSubscriptionIntegrationNotInstalledWhenDisabled() async {
            let sut = getSut(projectToken: "test_project_token", capturePushNotificationSubscriptions: false)

            #expect(sut.getPushNotificationSubscriptionIntegration() == nil)

            sut.close()
        }

        @Test("push notification subscription integration skipped when swizzling is disabled")
        func pushNotificationSubscriptionIntegrationSkippedWithoutSwizzling() async {
            let sut = getSut(projectToken: "test_project_token", enableSwizzling: false, capturePushNotificationSubscriptions: true)

            #expect(sut.getPushNotificationSubscriptionIntegration() == nil)

            sut.close()
        }
    #endif
}
