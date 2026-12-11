//
//  PostHogRemoteConfigTest.swift
//  PostHog
//
//  Created by Yiannis Josephides on 20/01/2025.
//

@_spi(PostHogInternal) @testable import PostHog
import Testing
import XCTest

@Suite("Test Remote Config", .serialized)
enum PostHogRemoteConfigTest {
    class BaseTestClass {
        let config: PostHogConfig = {
            let c = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            c.disableRemoteConfigForTesting = true
            return c
        }()

        var server: MockPostHogServer!

        init() {
            server = MockPostHogServer()
            server.start()
            // important!
            let storage = PostHogStorage(config)
            storage.reset()
            // reset() intentionally KEEPS .remoteConfig (project-level config survives an identity
            // change). These suites share on-disk storage, so clear it explicitly to isolate tests.
            storage.remove(key: .remoteConfig)
        }

        deinit {
            server.stop()
            server = nil
        }

        func getSut(
            storage: PostHogStorage? = nil,
            config: PostHogConfig? = nil,
            featureFlagCalledCallback: ((_ flagKey: String, _ flagValue: Any?) -> Void)? = nil
        ) -> PostHogRemoteConfig {
            let theConfig = config ?? self.config
            let theStorage = storage ?? PostHogStorage(theConfig)
            let api = PostHogApi(theConfig)
            return PostHogRemoteConfig(theConfig, theStorage, api, { [:] }, featureFlagCalledCallback)
        }

        // async bridges over the SDK's callback-based reload APIs.
        func reloadRemoteConfig(_ sut: PostHogRemoteConfig) async {
            await withCheckedContinuation { continuation in
                sut.reloadRemoteConfig { _ in continuation.resume() }
            }
        }

        func loadFeatureFlags(_ sut: PostHogRemoteConfig) async {
            await withCheckedContinuation { continuation in
                sut.loadFeatureFlags(distinctId: "distinctId", anonymousId: "anonymousId", groups: ["group": "value"]) { _ in
                    continuation.resume()
                }
            }
        }

        func reloadConfigThenFlags(_ sut: PostHogRemoteConfig) async {
            await reloadRemoteConfig(sut)
            await loadFeatureFlags(sut)
        }
    }

    @Suite("Test remote config loading")
    class TestRemoteConfigLoading: BaseTestClass {
        @Test("loads cached remote config")
        func loadsCachedRemoteConfig() {
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            storage.setDictionary(forKey: .remoteConfig, contents: ["foo": "bar"])

            let sut = getSut(storage: storage)

            #expect(sut.getRemoteConfig() as? [String: String] == ["foo": "bar"])
        }

        @Test("remote config survives reset (project-level config)")
        func remoteConfigSurvivesReset() {
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": true]])

            storage.reset()

            #expect(storage.getDictionary(forKey: .remoteConfig) != nil)
        }

        #if os(iOS)
            @Test("clear() keeps the remote config marked as fetched")
            func clearKeepsRemoteConfigFetched() async {
                let sut = getSut()
                #expect(sut.hasFetchedRemoteConfig == false)

                await reloadRemoteConfig(sut)
                #expect(sut.hasFetchedRemoteConfig == true)

                // The cached /config survives reset() (project-level), so clear() must keep it marked
                // fetched — otherwise replay would re-await a first /config it already has and buffer
                // (then drop) the opening window of post-reset sessions that never re-fetch /config.
                sut.clear()
                #expect(sut.hasFetchedRemoteConfig == true)
            }
        #endif

        @Test("remote config fetches feature flags if missing")
        func remoteConfigLoadsFeatureFlagsIfNotPreviouslyLoaded() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = true
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)

            let bothLoaded = AsyncLatch(count: 2)
            let token1 = sut.onFeatureFlagsLoaded.subscribe { _ in
                bothLoaded.signal()
            }
            let token2 = sut.onRemoteConfigLoaded.subscribe { _ in
                bothLoaded.signal()
            }

            await bothLoaded.wait()

            #expect(sut.getRemoteConfig() != nil)
            #expect(sut.getFeatureFlags() != nil)

            _ = (token1, token2) // silence read warnings
        }

        @Test("remote config does not fetch feature flags if preloadFeatureFlags is disabled")
        func remoteConfigDoesNotFetchFeatureFlagsIfPreloadFeatureFlagsIsDisabled() async throws {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)

            var featureFlagsLoaded = false
            let remoteConfigLoaded = AsyncLatch()

            let token1 = sut.onFeatureFlagsLoaded.subscribe { _ in
                featureFlagsLoaded = true
            }
            let token2 = sut.onRemoteConfigLoaded.subscribe { _ in
                remoteConfigLoaded.signal()
            }

            await remoteConfigLoaded.wait()

            #expect(featureFlagsLoaded == false)
            #expect(sut.getRemoteConfig() != nil)
            #expect(sut.getFeatureFlags() == nil)

            _ = (token1, token2) // silence read warnings
        }

        @Test("remote config fetches feature flags on init even if flags are cached")
        func remoteConfigFetchesFeatureFlagsOnInitEvenIfFlagsAreCached() async throws {
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            // set cached flag
            storage.setDictionary(forKey: .enabledFeatureFlags, contents: ["some-flag": true])
            // return flipped cached flag
            server.featureFlags = ["some-flag": false]

            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = true
            config.storageManager = PostHogStorageManager(config)

            let sut = getSut(storage: storage, config: config)

            var featureFlagsLoaded = false
            let flagsLoaded = AsyncLatch()
            let token = sut.onFeatureFlagsLoaded.subscribe { _ in
                featureFlagsLoaded = true
                flagsLoaded.signal()
            }

            #expect(sut.getFeatureFlag("some-flag") as? Bool == true)

            // wait for flags to be loaded
            await flagsLoaded.wait()

            // test for new value
            #expect(featureFlagsLoaded == true)
            #expect(sut.getFeatureFlag("some-flag") as? Bool == false)
            _ = token // silence read warnings
        }

        @Test("remote config clears cached flags when hasFeatureFlags is false")
        func remoteConfigClearsCachedFlagsWhenHasFeatureFlagsIsFalse() async throws {
            // return flipped cached flag
            server.hasFeatureFlags = false
            server.featureFlags = [:]

            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            // set cached flag
            storage.setDictionary(forKey: .flags, contents: ["some-flag": true])
            storage.setDictionary(forKey: .enabledFeatureFlags, contents: ["some-flag": true])
            storage.setDictionary(forKey: .enabledFeatureFlagPayloads, contents: ["some-flag": true])

            let sut = getSut(storage: storage, config: config)

            let remoteConfigLoaded = AsyncLatch()
            let token = sut.onRemoteConfigLoaded.subscribe { _ in
                remoteConfigLoaded.signal()
            }

            await remoteConfigLoaded.wait()

            // The cache clearing runs asynchronously after onRemoteConfigLoaded fires and isn't tied to
            // any callback we can await, so poll the end state — returns the instant it clears rather
            // than blocking on a fixed delay.
            await waitUntil {
                storage.getDictionary(forKey: .flags).isNilOrEmpty &&
                    storage.getDictionary(forKey: .enabledFeatureFlags).isNilOrEmpty &&
                    storage.getDictionary(forKey: .enabledFeatureFlagPayloads).isNilOrEmpty
            }

            // test for empty cache
            #expect(storage.getDictionary(forKey: .flags).isNilOrEmpty == true)
            #expect(storage.getDictionary(forKey: .enabledFeatureFlags).isNilOrEmpty == true)
            #expect(storage.getDictionary(forKey: .enabledFeatureFlagPayloads).isNilOrEmpty == true)

            _ = token // silence read warnings
        }

        @Test("should not clear flags if remote config call fails")
        func shouldNotClearFlagsIfRemoteConfigCallFails() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            storage.setDictionary(forKey: .enabledFeatureFlags, contents: ["foo": true])

            // simulate a net call failure
            server.return500 = true

            let sut = getSut(storage: storage, config: config)

            let featureFlagsLoaded = AsyncLatch()
            let token = sut.onFeatureFlagsLoaded.subscribe { _ in
                featureFlagsLoaded.signal()
            }

            // wait for flags to load
            await featureFlagsLoaded.wait()

            // check that cached flag was not removed
            #expect(sut.getFeatureFlag("foo") as? Bool == true)

            _ = token // silence read warnings
        }

        @Test("should not clear flags if hasFeatureFlags key is missing")
        func shouldNotClearFlagsIfHasFeatureFlagsKeyIsMissing() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = true

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            storage.setDictionary(forKey: .enabledFeatureFlags, contents: ["foo": true])

            // removes `hasFeatureFlags` from response
            server.hasFeatureFlags = nil

            let sut = getSut(storage: storage, config: config)

            let featureFlagsLoaded = AsyncLatch()
            let token = sut.onFeatureFlagsLoaded.subscribe { _ in
                featureFlagsLoaded.signal()
            }

            // No completion signal fires for this path: with the key absent the SDK takes the
            // "leave flags alone" branch, and reloadFeatureFlags early-returns (canReloadFlagsForTesting
            // is false), so onFeatureFlagsLoaded never fires. This is therefore a bounded settle — wait
            // out the timeout so the async clear-or-keep decision has definitely run, *then* assert the
            // cache wasn't wiped. (A regression that wrongly cleared on a missing key would have done so
            // by now.) Don't wait on onRemoteConfigLoaded: it's posted to main before that decision runs.
            await featureFlagsLoaded.wait(timeout: 2)

            // check that cached flag was not removed
            #expect(sut.getFeatureFlag("foo") as? Bool == true)

            _ = token // silence read warnings
        }
    }

    // https://github.com/PostHog/posthog-android/issues/1037
    @Suite("Test remote config retry", .resetsGlobalState)
    class TestRemoteConfigRetry: BaseTestClass {
        @Test("a failed remote config is requested again")
        func failedRemoteConfigIsRequestedAgain() async {
            server.return500 = true
            let sut = getSut()
            await reloadRemoteConfig(sut)
            #expect(sut.getRemoteConfig() == nil)

            server.return500 = false
            sut.reloadRemoteConfigIfNotLoaded()
            await waitUntil { sut.getRemoteConfig() != nil }

            #expect(server.configRequestCount == 2)
            #expect(sut.getRemoteConfig() != nil)
        }

        @Test("flags listeners hear about every retry outcome")
        func flagsListenersHearEveryRetryOutcome() async {
            server.return500 = true
            server.hasFeatureFlags = false
            let sut = getSut()
            await reloadRemoteConfig(sut)
            let lock = NSLock()
            var notifications = 0
            let token = sut.onFeatureFlagsLoaded.subscribe { _ in lock.withLock { notifications += 1 } }

            sut.reloadRemoteConfigIfNotLoaded()
            await waitUntil { lock.withLock { notifications } == 1 && sut.hasRemoteConfigRetryPending }
            server.return500 = false
            sut.reloadRemoteConfigIfNotLoaded()
            await waitUntil { lock.withLock { notifications } == 2 }

            #expect(lock.withLock { notifications } == 2)
            #expect(server.configRequestCount == 3)
            _ = token
        }

        @Test("a loaded remote config is not requested again")
        func loadedRemoteConfigIsNotRequestedAgain() async {
            let sut = getSut()
            await reloadRemoteConfig(sut)

            sut.reloadRemoteConfigIfNotLoaded()
            await waitUntil(timeout: 0.5) { server.configRequestCount > 1 }

            #expect(server.configRequestCount == 1)
        }
    }

    @Suite("Test Feature Flag Loading Race Condition")
    class TestFeatureFlagLoadingRaceCondition: BaseTestClass {
        @Test("guard prevents concurrent requests and queues pending")
        func guardPreventsConcurrentRequestsAndQueuesPending() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)
            sut.canReloadFlagsForTesting = true

            server.flagsResponseDelay = 1.0

            var firstDone = false
            var secondDone = false
            let bothDone = AsyncLatch(count: 2)

            sut.loadFeatureFlags(distinctId: "first", anonymousId: nil, groups: [:]) { _ in
                firstDone = true
                bothDone.signal()
            }
            sut.loadFeatureFlags(distinctId: "second", anonymousId: nil, groups: [:]) { _ in
                secondDone = true
                bothDone.signal()
            }

            await bothDone.wait(timeout: 10)

            #expect(firstDone)
            #expect(secondDone)
            #expect(server.flagsRequests.count == 2)
        }

        @Test("survey refresh coalesces with a matching in-flight request")
        func surveyRefreshCoalescesWithMatchingRequest() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)
            sut.canReloadFlagsForTesting = true

            server.flagsResponseDelay = 0.1
            let bothDone = AsyncLatch(count: 2)

            sut.reloadFeatureFlags { _ in bothDone.signal() }
            sut.reloadFeatureFlagsForSurvey { _ in bothDone.signal() }
            await bothDone.wait()

            #expect(bothDone.isSignaled)
            #expect(server.flagsRequests.count == 1)
        }

        @Test("pending request uses correct identity after identify")
        func pendingRequestUsesCorrectIdentity() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)
            sut.canReloadFlagsForTesting = true

            server.flagsResponseDelay = 1.0

            let bothDone = AsyncLatch(count: 2)

            sut.loadFeatureFlags(distinctId: "anon_uuid", anonymousId: nil, groups: [:]) { _ in
                bothDone.signal()
            }
            sut.loadFeatureFlags(distinctId: "real_user_id", anonymousId: "anon_uuid", groups: [:]) { _ in
                bothDone.signal()
            }

            await bothDone.wait(timeout: 10)

            #expect(server.flagsRequests.count == 2)

            let secondRequest = server.flagsRequests[1]
            let body = server.parseRequest(secondRequest, gzip: false)
            #expect(body?["distinct_id"] as? String == "real_user_id")
            #expect(body?["$anon_distinct_id"] as? String == "anon_uuid")
        }

        @Test("pending request replaces earlier pending with latest")
        func pendingRequestReplacesEarlierPending() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)
            sut.canReloadFlagsForTesting = true

            server.flagsResponseDelay = 1.0

            var secondCallbackFired = false
            let firstAndThirdDone = AsyncLatch(count: 2)

            sut.loadFeatureFlags(distinctId: "first_id", anonymousId: nil, groups: [:]) { _ in
                firstAndThirdDone.signal()
            }
            sut.loadFeatureFlags(distinctId: "second_id", anonymousId: nil, groups: [:]) { _ in
                secondCallbackFired = true
            }
            sut.loadFeatureFlags(distinctId: "third_id", anonymousId: nil, groups: [:]) { _ in
                firstAndThirdDone.signal()
            }

            await firstAndThirdDone.wait(timeout: 10)

            #expect(server.flagsRequests.count == 2)
            #expect(secondCallbackFired)

            let secondRequest = server.flagsRequests[1]
            let body = server.parseRequest(secondRequest, gzip: false)
            #expect(body?["distinct_id"] as? String == "third_id")
        }

        @Test("callbacks fire for both initial and pending requests")
        func callbacksFireForBothRequests() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)
            sut.canReloadFlagsForTesting = true

            server.flagsResponseDelay = 1.0

            var firstResult: [String: Any]?
            var secondResult: [String: Any]?
            let bothResults = AsyncLatch(count: 2)

            sut.loadFeatureFlags(distinctId: "user1", anonymousId: nil, groups: [:]) { flags in
                firstResult = flags.featureFlags
                bothResults.signal()
            }
            sut.loadFeatureFlags(distinctId: "user2", anonymousId: nil, groups: [:]) { flags in
                secondResult = flags.featureFlags
                bothResults.signal()
            }

            await bothResults.wait(timeout: 10)

            #expect(firstResult != nil)
            #expect(secondResult != nil)
        }

        @Test("no pending queue when no concurrent load")
        func noPendingQueueWhenNoConcurrentLoad() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)
            let sut = getSut(config: config)
            sut.canReloadFlagsForTesting = true

            var result: [String: Any]?

            await withCheckedContinuation { continuation in
                sut.loadFeatureFlags(distinctId: "single_user", anonymousId: nil, groups: [:]) { flags in
                    result = flags.featureFlags
                    continuation.resume()
                }
            }

            #expect(server.flagsRequests.count == 1)
            #expect(result != nil)
        }

        @Test("reloadRemoteConfig concurrent calls do not crash")
        func reloadRemoteConfigConcurrentCallsDoNotCrash() async {
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
            config.preloadFeatureFlags = false
            let sut = getSut(config: config)

            await withCheckedContinuation { continuation in
                sut.reloadRemoteConfig { _ in
                    continuation.resume()
                }
                sut.reloadRemoteConfig()
            }

            #expect(sut.getRemoteConfig() != nil)
        }
    }

    #if os(iOS)
        @Suite("Test Session Replay Flags")
        class TestSessionReplayFlags: BaseTestClass {
            @Test("returns isSessionReplayFlagActive from the cached value unless mobile recordings are quota limited", arguments: [
                (nil, true),
                (["mobile_recordings"], false),
            ] as [([String]?, Bool)])
            func returnsIsSessionReplayFlagActiveFromCachedValue(quotaLimited: [String]?, expectedActive: Bool) {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var remoteConfig: [String: Any] = ["sessionRecording": ["test": 1]]
                remoteConfig["quotaLimited"] = quotaLimited
                storage.setDictionary(forKey: .remoteConfig, contents: remoteConfig)

                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive() == expectedActive)
            }

            @Test("returns isSessionReplayFlagActive false if there is no value")
            func returnsIsSessionReplayFlagActiveFalseIfThereIsNoValue() {
                let sut = getSut()

                #expect(sut.isSessionReplayFlagActive() == false)
            }

            @Test("remote config survives reset (project-level config)")
            func sessionReplayConfigSurvivesReset() {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                storage.setDictionary(forKey: .remoteConfig, contents: ["sessionRecording": ["endpoint": "/s/"]])

                // reset() clears user-scoped state but must keep the project-level remote config, so
                // replay can re-arm after an in-session identity change without an app restart.
                storage.reset()

                #expect(storage.getDictionary(forKey: .remoteConfig) != nil)
            }

            @Test("trigger groups survive clear() and re-activate for the new session")
            func triggerGroupsSurviveClear() {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                storage.setDictionary(forKey: .remoteConfig, contents: [
                    "sessionRecording": [
                        "endpoint": "/s/",
                        "version": 2,
                        "triggerGroups": [
                            ["id": "purchase", "sampleRate": 1, "conditions": ["matchType": "any", "events": [["name": "purchase_completed"]]]],
                        ],
                    ],
                ])

                let sut = getSut(storage: storage)
                #expect(sut.hasSessionRecordingTriggerGroups() == true)

                // The previous user's session activated the event-only group.
                let previousSessionId = UUID().uuidString
                #expect(sut.onSessionRecordingTriggerEvent(sessionId: previousSessionId, eventName: "purchase_completed", properties: nil) == true)
                #expect(sut.isSessionRecordingPermittedByTriggerGroups(sessionId: previousSessionId) == true)

                // Mimic reset(): clear() resets user-scoped state but must keep the project-level
                // groups, so a trigger event captured before the next /flags response is not lost.
                sut.clear()
                #expect(sut.hasSessionRecordingTriggerGroups() == true)

                // The old session's activation is gone and the group is pending for the new session...
                let newSessionId = UUID().uuidString
                #expect(sut.isSessionRecordingPermittedByTriggerGroups(sessionId: previousSessionId) == false)
                #expect(sut.hasPendingSessionRecordingTriggerGroups(sessionId: newSessionId) == true)

                // ...until a matching event activates it.
                #expect(sut.onSessionRecordingTriggerEvent(sessionId: newSessionId, eventName: "purchase_completed", properties: nil) == true)
                #expect(sut.isSessionRecordingPermittedByTriggerGroups(sessionId: newSessionId) == true)
            }

            @Test("returns isSessionReplayFlagActive false if recording is disabled remotely")
            func returnIsSessionReplayFlagActiveFalseIfFeatureFlagDisabled() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let recording: [String: Any] = ["test": 1]
                storage.setDictionary(forKey: .remoteConfig, contents: ["sessionRecording": recording])

                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive())

                // /config (returnReplay == false) now reports recording disabled, which must turn the flag off.
                await reloadRemoteConfig(sut)

                #expect(sut.isSessionReplayFlagActive() == false)
            }

            @Test("returns isSessionReplayFlagActive true if feature flag active")
            func returnIsSessionReplayFlagActiveTrueIfFeatureFlagActive() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }
                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true

                await reloadConfigThenFlags(sut)

                #expect(config.snapshotEndpoint == "/s/")
                #expect(sut.isSessionReplayFlagActive() == true)
            }

            @Test("mobile recordings quota limit in /config keeps replay inactive until lifted", arguments: [
                (nil, true),
                (["feature_flags"], true),
                (["mobile_recordings"], false),
            ] as [([String]?, Bool)])
            func mobileRecordingsQuotaLimitKeepsReplayInactive(quotaLimited: [String]?, expectedActive: Bool) async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }
                let sut = getSut(storage: storage)

                server.returnReplay = true
                server.remoteConfigQuotaLimited = quotaLimited

                await reloadConfigThenFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == expectedActive)

                server.remoteConfigQuotaLimited = nil

                await reloadConfigThenFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == true)
            }

            @Test("returns isSessionReplayFlagActive true if bool linked flag is enabled")
            func returnsIsSessionReplayFlagActiveTrueIfBoolLinkedFlagIsEnabled() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true
                server.returnReplayWithVariant = true

                await reloadConfigThenFlags(sut)

                #expect(config.snapshotEndpoint == "/s/")
                #expect(sut.isSessionReplayFlagActive() == true)
            }

            @Test("returns isSessionReplayFlagActive true if bool linked flag is disabled")
            func returnsIsSessionReplayFlagActiveTrueIfBoolLinkedFlagIsDisabled() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.replayVariantValue = false

                await reloadConfigThenFlags(sut)

                #expect(config.snapshotEndpoint == "/s/")
                #expect(sut.isSessionReplayFlagActive() == false)
            }

            @Test("returns isSessionReplayFlagActive true if multi variant linked flag is a match")
            func returnsIsSessionReplayFlagActiveTrueIfMultiVariantLinkedFlagIsAMatch() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.returnReplayWithMultiVariant = true
                server.replayVariantName = "recording-platform"
                server.replayVariantValue = ["flag": "recording-platform-check", "variant": "web"]

                await reloadConfigThenFlags(sut)

                #expect(config.snapshotEndpoint == "/s/")
                #expect(sut.isSessionReplayFlagActive() == true)
            }

            @Test("returns isSessionReplayFlagActive false if multi variant linked flag is not a match")
            func returnsIsSessionReplayFlagActiveFalseIfMultiVariantLinkedFlagIsNotAMatch() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.returnReplayWithMultiVariant = true
                server.replayVariantName = "recording-platform"
                server.replayVariantValue = ["flag": "recording-platform-check", "variant": "mobile"]

                await reloadConfigThenFlags(sut)

                #expect(config.snapshotEndpoint == "/s/")
                #expect(sut.isSessionReplayFlagActive() == false)
            }

            @Test("returns isSessionReplayFlagActive false if bool linked flag is missing")
            func returnsIsSessionReplayFlagActiveFalseIfBoolLinkedFlagIsMissing() async {
                let storage = PostHogStorage(config)

                let sut = getSut(storage: storage)

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.replayVariantName = "some-missing-flag"
                server.flagsSkipReplayVariantName = true

                await reloadConfigThenFlags(sut)

                #expect(config.snapshotEndpoint == "/s/")
                #expect(sut.isSessionReplayFlagActive() == false)

                storage.reset()
            }

            @Test("calls featureFlagCalledCallback when bool linked flag is checked")
            func callsFeatureFlagCalledCallbackWhenBoolLinkedFlagIsChecked() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var calledFlagKey: String?
                var calledFlagValue: Any?

                let sut = getSut(storage: storage) { flagKey, flagValue in
                    calledFlagKey = flagKey
                    calledFlagValue = flagValue
                }

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true
                server.returnReplayWithVariant = true

                await reloadConfigThenFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(calledFlagKey != nil)
                #expect(calledFlagValue != nil)
            }

            /// `$feature_flag_called` reads replay state under `sessionReplayLock`. That lock is not
            /// recursive, so the exposure callback has to run after it is released. Asking for the
            /// flag from another thread only returns while this callback is still on the stack if
            /// the lock is not held here. A timeout fails the test; it does not wedge the runner.
            @Test("linked flag callback does not run while sessionReplayLock is held")
            func linkedFlagCallbackDoesNotRunUnderSessionReplayLock() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let probe = LockProbe()
                let sut = getSut(storage: storage) { _, _ in
                    let entered = DispatchSemaphore(value: 0)
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = probe.sut?.isSessionReplayFlagActive()
                        _ = probe.sut?.getRecordingMinimumDuration()
                        entered.signal()
                    }
                    probe.note(acquiredInTime: entered.wait(timeout: .now() + 1) == .success)
                }
                probe.sut = sut

                server.returnReplay = true
                server.returnReplayWithVariant = true

                await reloadConfigThenFlags(sut)

                #expect(probe.timedOutCount == 0)
                #expect(probe.acquiredCount > 0)
                #expect(sut.isSessionReplayFlagActive() == true)
            }

            @Test("calls featureFlagCalledCallback when multi variant linked flag is checked")
            func callsFeatureFlagCalledCallbackWhenMultiVariantLinkedFlagIsChecked() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var calledFlagKey: String?
                var calledFlagValue: Any?

                let sut = getSut(storage: storage) { flagKey, flagValue in
                    calledFlagKey = flagKey
                    calledFlagValue = flagValue
                }

                #expect(sut.isSessionReplayFlagActive() == false)

                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.returnReplayWithMultiVariant = true
                server.replayVariantName = "recording-platform"
                server.replayVariantValue = ["flag": "recording-platform-check", "variant": "web"]

                await reloadConfigThenFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(calledFlagKey == "recording-platform-check")
                #expect(calledFlagValue as? String == "web")
            }

            @Test("linked flag report after a flags response sees the committed flags, not the bootstrap", arguments: [false, true])
            func linkedFlagReportAfterFlagsResponseSeesCommittedFlags(errorsWhileComputingFlags: Bool) async throws {
                let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.bootstrap = PostHogBootstrapConfig(featureFlags: ["recording-platform-check": "ios"], featureFlagPayloads: nil)
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                struct Report {
                    let value: String?
                    let usedBootstrapValue: Bool?
                    let requestId: String?
                    let flagId: Int?
                }
                var reports: [Report] = []
                var sut: PostHogRemoteConfig?
                sut = getSut(storage: storage, config: config) { flagKey, flagValue in
                    let details = sut?.getFeatureFlagDetails(flagKey) as? [String: Any]
                    let metadata = details?["metadata"] as? [String: Any]
                    reports.append(Report(
                        value: flagValue as? String,
                        usedBootstrapValue: sut?.getBootstrapCallMetadata(flagKey)?.usedBootstrapValue,
                        requestId: sut?.lastRequestId,
                        flagId: metadata?["id"] as? Int
                    ))
                }
                let remoteConfig = try #require(sut)

                server.version = 4
                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.returnReplayWithMultiVariant = true
                server.replayVariantValue = ["flag": "recording-platform-check", "variant": "web"]
                server.errorsWhileComputingFlags = errorsWhileComputingFlags

                await reloadRemoteConfig(remoteConfig)
                let beforeFlags = try #require(reports.last)
                #expect(beforeFlags.value == "ios")
                #expect(beforeFlags.usedBootstrapValue == true)

                await loadFeatureFlags(remoteConfig)
                let afterFlags = try #require(reports.last)
                #expect(reports.count == 2)
                #expect(afterFlags.value == "web")
                #expect(afterFlags.usedBootstrapValue == false)
                #expect(afterFlags.requestId == "0f801b5b-0776-42ca-b0f7-8375c95730bf")
                #expect(afterFlags.flagId == 6)
            }

            @Test("a flags response dropped by reset() reports no linked flag")
            func flagsResponseDroppedByResetReportsNoLinkedFlag() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var reportedValues: [Any?] = []
                let sut = getSut(storage: storage) { _, flagValue in
                    reportedValues.append(flagValue)
                }

                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.returnReplayWithMultiVariant = true
                server.replayVariantValue = ["flag": "recording-platform-check", "variant": "web"]

                await reloadRemoteConfig(sut)
                #expect(reportedValues.isEmpty)

                server.flagsResponseDelay = 0.3
                await withCheckedContinuation { continuation in
                    sut.loadFeatureFlags(distinctId: "distinctId", anonymousId: "anonymousId", groups: [:]) { _ in
                        continuation.resume()
                    }
                    sut.clear()
                }

                #expect(reportedValues.isEmpty)
                #expect(sut.isSessionReplayFlagActive() == false)
            }

            @Test("a reset() during the linked flag report hands the load callback the post-reset result")
            func resetDuringLinkedFlagReportHandsCallbackPostResetResult() async throws {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var sut: PostHogRemoteConfig?
                var didReset = false
                sut = getSut(storage: storage) { _, _ in
                    guard !didReset, let sut else { return }
                    didReset = true
                    sut.clear()
                    self.server.featureFlags = ["post-reset-flag": true]
                    sut.loadFeatureFlags(distinctId: "newDistinctId", anonymousId: "newAnonymousId", groups: [:])
                }
                let remoteConfig = try #require(sut)

                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.returnReplayWithMultiVariant = true
                server.replayVariantValue = ["flag": "recording-platform-check", "variant": "web"]

                await reloadRemoteConfig(remoteConfig)

                let result = await withCheckedContinuation { continuation in
                    remoteConfig.loadFeatureFlags(distinctId: "distinctId", anonymousId: "anonymousId", groups: [:]) { result in
                        continuation.resume(returning: result)
                    }
                }

                #expect(didReset)
                #expect(result.featureFlags?["post-reset-flag"] as? Bool == true)
            }

            @Test("does not call featureFlagCalledCallback when sendFeatureFlagEvent is disabled")
            func doesNotCallFeatureFlagCalledCallbackWhenSendFeatureFlagEventDisabled() async {
                let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
                config.sendFeatureFlagEvent = false
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var callbackInvoked = false

                let sut = getSut(storage: storage, config: config) { _, _ in
                    callbackInvoked = true
                }

                server.returnReplay = true
                server.returnReplayWithVariant = true

                await reloadConfigThenFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(callbackInvoked == false)
            }

            @Test("does not call featureFlagCalledCallback when no linked flag")
            func doesNotCallFeatureFlagCalledCallbackWhenNoLinkedFlag() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var callbackInvoked = false

                let sut = getSut(storage: storage) { _, _ in
                    callbackInvoked = true
                }

                server.returnReplay = true

                await reloadConfigThenFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(callbackInvoked == false)
            }

            private func expectNoLinkedFlagReportUnderReactNative(expectedActive: Bool, configure: () -> Void) async {
                let originalSdkName = postHogSdkName
                postHogSdkName = "posthog-react-native"
                defer { postHogSdkName = originalSdkName }

                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let recorder = ExposureRecorder()
                let sut = getSut(storage: storage) { key, value in
                    recorder.record(key, value)
                }

                server.returnReplay = true
                server.returnReplayWithVariant = true
                configure()

                await reloadConfigThenFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == expectedActive)
                #expect(recorder.all.isEmpty)
            }

            @Test("v1 bool linked flag is not reported under react native when true")
            func v1BoolLinkedFlagIsNotReportedUnderReactNativeWhenTrue() async {
                await expectNoLinkedFlagReportUnderReactNative(expectedActive: true) {}
            }

            @Test("v1 bool linked flag is not reported under react native when false")
            func v1BoolLinkedFlagIsNotReportedUnderReactNativeWhenFalse() async {
                await expectNoLinkedFlagReportUnderReactNative(expectedActive: false) {
                    server.replayVariantValue = false
                }
            }

            @Test("v1 variant linked flag is not reported under react native")
            func v1VariantLinkedFlagIsNotReportedUnderReactNative() async {
                await expectNoLinkedFlagReportUnderReactNative(expectedActive: true) {
                    server.returnReplayWithMultiVariant = true
                    server.replayVariantName = "recording-platform"
                    server.replayVariantValue = ["flag": "recording-platform-check", "variant": "web"]
                }
            }

            private func cachedLinkedFlagSut(recorder: ExposureRecorder) -> PostHogRemoteConfig {
                let storage = PostHogStorage(config)
                storage.setDictionary(forKey: .remoteConfig, contents: [
                    "sessionRecording": ["endpoint": "/s/", "linkedFlag": "v1-flag"],
                ])
                storage.setDictionary(forKey: .enabledFeatureFlags, contents: ["v1-flag": true])
                return getSut(storage: storage) { key, value in
                    recorder.record(key, value)
                }
            }

            @Test("the cache preload at init reports the v1 linked flag from the cached flags")
            func cachePreloadReportsV1LinkedFlagFromCachedFlags() {
                defer { PostHogStorage(config).reset() }

                let recorder = ExposureRecorder()
                let sut = cachedLinkedFlagSut(recorder: recorder)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(recorder.keys == ["v1-flag"])
            }

            @Test("the cache preload at init does not report the v1 linked flag under react native")
            func cachePreloadDoesNotReportV1LinkedFlagUnderReactNative() {
                let originalSdkName = postHogSdkName
                postHogSdkName = "posthog-react-native"
                defer { postHogSdkName = originalSdkName }
                defer { PostHogStorage(config).reset() }

                let recorder = ExposureRecorder()
                let sut = cachedLinkedFlagSut(recorder: recorder)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(recorder.all.isEmpty)
            }

            @Test("session replay re-arms from cached config after reset")
            func sessionReplayReArmsFromCachedConfigAfterReset() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                server.returnReplay = true
                server.sessionRecordingSampleRate = "0.42"

                let sut = getSut(storage: storage)

                // /config (the only source of recording config) populates the in-memory recording
                // state and persists the whole config to storage under .remoteConfig.
                await reloadRemoteConfig(sut)
                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(sut.getRecordingSampleRate() == 0.42)

                // Mimic reset(): storage.reset() KEEPS the persisted .remoteConfig (project-level, not
                // user data) while clearing user state; clear() resets the in-memory replay flags but
                // keeps the cached remote config, so the following /flags reload can re-evaluate replay.
                storage.reset()
                sut.clear()
                #expect(sut.isSessionReplayFlagActive() == false)
                #expect(sut.getRecordingSampleRate() == nil)

                // The post-reset /flags reload carries no sessionRecording, so replay must re-arm from
                // the retained .remoteConfig (the else branch), without waiting for an app restart.
                await loadFeatureFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(sut.getRecordingSampleRate() == 0.42)
            }

            @Test("replay stays off after reset when the new user does not match the linked flag")
            func sessionReplayStaysOffAfterResetWhenLinkedFlagMissing() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                // Recording is gated on a linked flag the post-reset user won't have:
                // /config advertises linkedFlag, /flags omits it.
                server.returnReplay = true
                server.returnReplayWithVariant = true
                server.replayVariantName = "some-missing-flag"
                server.flagsSkipReplayVariantName = true

                let sut = getSut(storage: storage)

                // /config caches the recording config (with linkedFlag) under .remoteConfig.
                await reloadRemoteConfig(sut)
                #expect(storage.getDictionary(forKey: .remoteConfig) != nil)

                storage.reset()
                sut.clear()

                // The post-reset /flags reload hits the else branch and re-evaluates the cached
                // config against the new user's flags. The linked flag is missing, so replay must
                // stay off rather than blindly re-arming.
                await loadFeatureFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == false)
            }

            @Test("session replay re-arms from cached config on a quota-limited flags reload")
            func sessionReplayReArmsOnQuotaLimitedFlagsReload() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                server.returnReplay = true
                server.sessionRecordingSampleRate = "0.42"

                let sut = getSut(storage: storage)

                await reloadRemoteConfig(sut)
                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(sut.getRecordingSampleRate() == 0.42)

                storage.reset()
                sut.clear()
                #expect(sut.isSessionReplayFlagActive() == false)
                #expect(sut.getRecordingSampleRate() == nil)

                server.quotaLimitFeatureFlags = true
                await loadFeatureFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == true)
                #expect(sut.getRecordingSampleRate() == 0.42)
            }

            @Test("flags reload with no cached recording config leaves replay inactive")
            func flagsReloadWithoutCachedRecordingConfigLeavesReplayInactive() async {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let sut = getSut(storage: storage)
                #expect(sut.isSessionReplayFlagActive() == false)

                await loadFeatureFlags(sut)

                #expect(sut.isSessionReplayFlagActive() == false)
            }

            final class LockProbe: @unchecked Sendable {
                var sut: PostHogRemoteConfig?
                private let lock = NSLock()
                private var acquired = 0
                private var timedOut = 0
                func note(acquiredInTime: Bool) {
                    lock.withLock {
                        if acquiredInTime {
                            acquired += 1
                        } else {
                            timedOut += 1
                        }
                    }
                }

                var acquiredCount: Int { lock.withLock { acquired } }
                var timedOutCount: Int { lock.withLock { timedOut } }
            }

            final class ExposureRecorder: @unchecked Sendable {
                private let lock = NSLock()
                private var entries: [(key: String, value: Any?)] = []

                func record(_ key: String, _ value: Any?) {
                    lock.withLock { entries.append((key, value)) }
                }

                var all: [(key: String, value: Any?)] { lock.withLock { entries } }
                var keys: [String] { all.map(\.key) }
                func values(for key: String) -> [Any?] {
                    all.filter { $0.key == key }.map(\.value)
                }
            }

            private func flagGroup(_ id: String, flag: Any) -> [String: Any] {
                ["id": id, "sampleRate": 1, "conditions": ["matchType": "any", "flag": flag]]
            }

            private func exposureSut(
                recorder: ExposureRecorder,
                groups: [[String: Any]],
                flags: [String: Any]? = nil,
                config: PostHogConfig? = nil,
                storage: PostHogStorage? = nil
            ) -> PostHogRemoteConfig {
                server.returnReplay = true
                server.sessionRecordingTriggerGroups = groups
                server.featureFlags = flags
                return getSut(storage: storage, config: config) { key, value in
                    recorder.record(key, value)
                }
            }

            @Test("trigger group flag leg reports a true value")
            func triggerGroupFlagLegReportsTrueValue() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(recorder: recorder, groups: [flagGroup("g1", flag: "flag-a")], flags: ["flag-a": true])

                await reloadConfigThenFlags(sut)

                #expect(recorder.keys == ["flag-a"])
                #expect(recorder.values(for: "flag-a").first as? Bool == true)
            }

            @Test("trigger group flag leg reports a false value")
            func triggerGroupFlagLegReportsFalseValue() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(recorder: recorder, groups: [flagGroup("g1", flag: "flag-a")], flags: ["flag-a": false])

                await reloadConfigThenFlags(sut)

                #expect(recorder.keys == ["flag-a"])
                #expect(recorder.values(for: "flag-a").first as? Bool == false)
            }

            @Test("trigger group flag leg reports a variant value")
            func triggerGroupFlagLegReportsVariantValue() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(
                    recorder: recorder,
                    groups: [flagGroup("g1", flag: ["flag": "flag-a", "variant": "b"])],
                    flags: ["flag-a": "b"]
                )

                await reloadConfigThenFlags(sut)

                #expect(recorder.keys == ["flag-a"])
                #expect(recorder.values(for: "flag-a").first as? String == "b")
            }

            @Test("trigger group variant form reports a boolean flag value unchanged")
            func triggerGroupVariantFormReportsBoolValueUnchanged() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(
                    recorder: recorder,
                    groups: [flagGroup("g1", flag: ["flag": "flag-a", "variant": "b"])],
                    flags: ["flag-a": true]
                )

                await reloadConfigThenFlags(sut)

                #expect(recorder.keys == ["flag-a"])
                #expect(recorder.values(for: "flag-a").first as? Bool == true)
            }

            @Test("trigger group flag leg reports nothing when the flag is absent")
            func triggerGroupAbsentFlagReportsNothing() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(recorder: recorder, groups: [flagGroup("g1", flag: "flag-a")])

                await reloadConfigThenFlags(sut)

                #expect(recorder.values(for: "flag-a").isEmpty)
            }

            @Test("two groups naming the same flag report it once per pass")
            func twoGroupsWithSameFlagReportOncePerPass() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(
                    recorder: recorder,
                    groups: [flagGroup("g1", flag: "flag-a"), flagGroup("g2", flag: ["flag": "flag-a", "variant": "b"])],
                    flags: ["flag-a": true]
                )

                await reloadConfigThenFlags(sut)

                #expect(recorder.keys == ["flag-a"])
            }

            @Test("two groups naming different flags report both in group order")
            func twoGroupsWithDifferentFlagsReportBoth() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(
                    recorder: recorder,
                    groups: [flagGroup("g1", flag: "flag-a"), flagGroup("g2", flag: "flag-b")],
                    flags: ["flag-a": true, "flag-b": "x"]
                )

                await reloadConfigThenFlags(sut)

                #expect(recorder.keys == ["flag-a", "flag-b"])
            }

            @Test("trigger group without a flag leg reports nothing")
            func triggerGroupWithoutFlagLegReportsNothing() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(
                    recorder: recorder,
                    groups: [
                        ["id": "g1", "sampleRate": 1, "conditions": ["matchType": "any", "events": [["name": "purchase_completed"]]]],
                        ["id": "g2", "sampleRate": 1, "conditions": ["matchType": "any", "urls": [["url": "/checkout", "matching": "regex"]]]],
                    ],
                    flags: ["flag-a": true]
                )

                await reloadConfigThenFlags(sut)

                #expect(recorder.all.isEmpty)
            }

            @Test("trigger group flag leg is not reported when sendFeatureFlagEvent is disabled")
            func triggerGroupFlagLegRespectsSendFeatureFlagEventFalse() async {
                let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
                config.sendFeatureFlagEvent = false
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let recorder = ExposureRecorder()
                let sut = exposureSut(
                    recorder: recorder,
                    groups: [flagGroup("g1", flag: "flag-a")],
                    flags: ["flag-a": true],
                    config: config,
                    storage: storage
                )

                await reloadConfigThenFlags(sut)

                #expect(recorder.all.isEmpty)
            }

            @Test("v1 linked flag next to trigger groups is not reported")
            func v1LinkedFlagNextToTriggerGroupsIsNotReported() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(recorder: recorder, groups: [flagGroup("g1", flag: "flag-a")], flags: ["flag-a": false])
                server.returnReplayWithVariant = true

                await reloadConfigThenFlags(sut)

                #expect(recorder.keys == ["flag-a"])
                #expect(recorder.values(for: server.replayVariantName).isEmpty)
                #expect(sut.isSessionReplayFlagActive() == true)
            }

            @Test("trigger group flag callback does not run while sessionReplayLock is held")
            func triggerGroupFlagCallbackDoesNotRunUnderSessionReplayLock() async {
                let probe = LockProbe()
                server.returnReplay = true
                server.sessionRecordingTriggerGroups = [flagGroup("g1", flag: "flag-a")]
                server.featureFlags = ["flag-a": true]
                let sut = getSut { _, _ in
                    let entered = DispatchSemaphore(value: 0)
                    DispatchQueue.global(qos: .userInitiated).async {
                        _ = probe.sut?.isSessionReplayFlagActive()
                        _ = probe.sut?.getRecordingMinimumDuration()
                        entered.signal()
                    }
                    probe.note(acquiredInTime: entered.wait(timeout: .now() + 1) == .success)
                }
                probe.sut = sut

                await reloadConfigThenFlags(sut)

                #expect(probe.timedOutCount == 0)
                #expect(probe.acquiredCount > 0)
            }

            @Test("trigger group flag leg is not reported under react native")
            func triggerGroupFlagLegIsNotReportedUnderReactNative() async {
                let originalSdkName = postHogSdkName
                postHogSdkName = "posthog-react-native"
                defer { postHogSdkName = originalSdkName }

                let recorder = ExposureRecorder()
                let sut = exposureSut(recorder: recorder, groups: [flagGroup("g1", flag: "flag-a")], flags: ["flag-a": true])

                await reloadConfigThenFlags(sut)

                #expect(recorder.all.isEmpty)
            }

            @Test("quota limited flags reload reports the group flag again from cache")
            func quotaLimitedFlagsReloadRearmsGroupFlagFromCache() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(recorder: recorder, groups: [flagGroup("g1", flag: "flag-a")], flags: ["flag-a": true])

                await reloadConfigThenFlags(sut)
                #expect(recorder.keys == ["flag-a"])

                server.quotaLimitFeatureFlags = true
                await loadFeatureFlags(sut)

                #expect(recorder.keys == ["flag-a", "flag-a"])
            }

            @Test("a reset() during a trigger group flag leg report stops the remaining reports of that pass")
            func resetDuringTriggerGroupFlagLegReportStopsRemainingReports() async throws {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let recorder = ExposureRecorder()
                var sut: PostHogRemoteConfig?
                sut = getSut(storage: storage) { key, value in
                    recorder.record(key, value)
                    sut?.clear()
                }
                let remoteConfig = try #require(sut)

                server.returnReplay = true
                server.sessionRecordingTriggerGroups = [flagGroup("g1", flag: "flag-a"), flagGroup("g2", flag: "flag-b")]
                server.featureFlags = ["flag-a": true, "flag-b": true]

                await reloadConfigThenFlags(remoteConfig)

                #expect(recorder.keys == ["flag-a"])
            }

            @Test("the cache preload at init reports the trigger group flag legs from the cached flags")
            func cachePreloadReportsTriggerGroupFlagLegsFromCachedFlags() {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                storage.setDictionary(forKey: .remoteConfig, contents: [
                    "sessionRecording": [
                        "endpoint": "/s/",
                        "linkedFlag": "v1-flag",
                        "version": 2,
                        "triggerGroups": [flagGroup("g1", flag: "flag-a"), flagGroup("g2", flag: "flag-b")],
                    ],
                ])
                storage.setDictionary(forKey: .enabledFeatureFlags, contents: ["flag-a": "control", "v1-flag": true])

                let recorder = ExposureRecorder()
                _ = getSut(storage: storage) { key, value in
                    recorder.record(key, value)
                }

                #expect(recorder.keys == ["flag-a"])
                #expect(recorder.values(for: "flag-a").first as? String == "control")
            }

            @Test("trigger group flag leg report after a flags response sees the committed flags, not the bootstrap")
            func triggerGroupFlagLegReportAfterFlagsResponseSeesCommittedFlags() async throws {
                let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.bootstrap = PostHogBootstrapConfig(featureFlags: ["recording-platform-check": "ios"], featureFlagPayloads: nil)
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                struct Report {
                    let value: String?
                    let usedBootstrapValue: Bool?
                    let requestId: String?
                    let flagId: Int?
                }
                var reports: [Report] = []
                var sut: PostHogRemoteConfig?
                sut = getSut(storage: storage, config: config) { flagKey, flagValue in
                    let details = sut?.getFeatureFlagDetails(flagKey) as? [String: Any]
                    let metadata = details?["metadata"] as? [String: Any]
                    reports.append(Report(
                        value: flagValue as? String,
                        usedBootstrapValue: sut?.getBootstrapCallMetadata(flagKey)?.usedBootstrapValue,
                        requestId: sut?.lastRequestId,
                        flagId: metadata?["id"] as? Int
                    ))
                }
                let remoteConfig = try #require(sut)

                server.version = 4
                server.returnReplay = true
                server.sessionRecordingTriggerGroups = [flagGroup("g1", flag: "recording-platform-check")]

                await reloadRemoteConfig(remoteConfig)
                let beforeFlags = try #require(reports.last)
                #expect(beforeFlags.value == "ios")
                #expect(beforeFlags.usedBootstrapValue == true)

                await loadFeatureFlags(remoteConfig)
                let afterFlags = try #require(reports.last)
                #expect(reports.count == 2)
                #expect(afterFlags.value == "web")
                #expect(afterFlags.usedBootstrapValue == false)
                #expect(afterFlags.requestId == "0f801b5b-0776-42ca-b0f7-8375c95730bf")
                #expect(afterFlags.flagId == 6)
            }

            @Test("a partial flags response reports a trigger group flag leg with the value the committed flags keep")
            func partialFlagsResponseReportsGroupFlagWithKeptValue() async {
                let recorder = ExposureRecorder()
                let sut = exposureSut(recorder: recorder, groups: [flagGroup("g1", flag: "bool-value")])
                await reloadConfigThenFlags(sut)
                #expect(recorder.values(for: "bool-value").count == 1)

                server.errorsWhileComputingFlags = true
                await loadFeatureFlags(sut)

                #expect(sut.getFeatureFlag("bool-value") as? Bool == true)
                #expect(recorder.values(for: "bool-value").count == 2)
                #expect(recorder.values(for: "bool-value").last.flatMap { $0 } as? Bool == true)
            }

            @Test("a reset() during the trigger group flag leg report hands the load callback the post-reset result")
            func resetDuringTriggerGroupFlagLegReportHandsCallbackPostResetResult() async throws {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var sut: PostHogRemoteConfig?
                var didReset = false
                sut = getSut(storage: storage) { _, _ in
                    guard !didReset, let sut else { return }
                    didReset = true
                    sut.clear()
                    self.server.featureFlags = ["post-reset-flag": true]
                    sut.loadFeatureFlags(distinctId: "newDistinctId", anonymousId: "newAnonymousId", groups: [:])
                }
                let remoteConfig = try #require(sut)

                server.returnReplay = true
                server.sessionRecordingTriggerGroups = [flagGroup("g1", flag: "recording-platform-check")]

                await reloadRemoteConfig(remoteConfig)

                let result = await withCheckedContinuation { continuation in
                    remoteConfig.loadFeatureFlags(distinctId: "distinctId", anonymousId: "anonymousId", groups: [:]) { result in
                        continuation.resume(returning: result)
                    }
                }

                #expect(didReset)
                #expect(result.featureFlags?["post-reset-flag"] as? Bool == true)
            }

            @Test("a reset() during the first /config trigger group flag leg report stops the second report")
            func resetDuringConfigTriggerGroupFlagLegReportStopsRemainingReports() async throws {
                let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.bootstrap = PostHogBootstrapConfig(featureFlags: ["flag-a": true, "flag-b": true], featureFlagPayloads: nil)
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                let recorder = ExposureRecorder()
                var sut: PostHogRemoteConfig?
                sut = getSut(storage: storage, config: config) { key, value in
                    recorder.record(key, value)
                    sut?.clear()
                }
                let remoteConfig = try #require(sut)

                server.returnReplay = true
                server.sessionRecordingTriggerGroups = [flagGroup("g1", flag: "flag-a"), flagGroup("g2", flag: "flag-b")]

                await reloadRemoteConfig(remoteConfig)

                #expect(recorder.keys == ["flag-a"])
            }

            @Test("a reset() during the /config trigger group flag leg report keeps the project's trigger groups")
            func resetDuringConfigTriggerGroupFlagLegReportKeepsTriggerGroups() async throws {
                let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9001")
                config.disableRemoteConfigForTesting = true
                config.bootstrap = PostHogBootstrapConfig(featureFlags: ["flag-a": true], featureFlagPayloads: nil)
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var sut: PostHogRemoteConfig?
                var didReset = false
                sut = getSut(storage: storage, config: config) { _, _ in
                    didReset = true
                    sut?.clear()
                }
                let remoteConfig = try #require(sut)

                server.returnReplay = true
                server.sessionRecordingTriggerGroups = [flagGroup("g1", flag: "flag-a")]

                await reloadRemoteConfig(remoteConfig)

                #expect(didReset)
                #expect(remoteConfig.hasSessionRecordingTriggerGroups())
            }

            @Test("a reset() during the quota limited reload's trigger group flag leg report hands the callback the post-reset result")
            func resetDuringQuotaLimitedFlagLegReportHandsCallbackPostResetResult() async throws {
                let storage = PostHogStorage(config)
                defer { storage.reset() }

                var sut: PostHogRemoteConfig?
                var armed = false
                var didReset = false
                sut = getSut(storage: storage) { _, _ in
                    guard armed, !didReset, let sut else { return }
                    didReset = true
                    sut.clear()
                    self.server.quotaLimitFeatureFlags = false
                    self.server.featureFlags = ["post-reset-flag": true]
                    sut.loadFeatureFlags(distinctId: "newDistinctId", anonymousId: "newAnonymousId", groups: [:])
                }
                let remoteConfig = try #require(sut)

                server.returnReplay = true
                server.sessionRecordingTriggerGroups = [flagGroup("g1", flag: "flag-a")]
                server.featureFlags = ["flag-a": true]

                await reloadConfigThenFlags(remoteConfig)

                armed = true
                server.quotaLimitFeatureFlags = true
                let result = await withCheckedContinuation { continuation in
                    remoteConfig.loadFeatureFlags(distinctId: "distinctId", anonymousId: "anonymousId", groups: [:]) { result in
                        continuation.resume(returning: result)
                    }
                }

                #expect(didReset)
                #expect(result.featureFlags?["post-reset-flag"] as? Bool == true)
            }
        }
    #endif

    // MARK: Error Tracking Config

    // Note: We don't yet support the errorTrackingAutocaptureTriggers and suppressionRules features.

    @Suite("Test Error Tracking Config")
    class TestErrorTrackingConfig: BaseTestClass {
        private func makeIsolatedConfig(disableRemoteConfigForTesting: Bool = true) -> PostHogConfig {
            let config = PostHogConfig(projectToken: "\(testProjectToken)-\(UUID().uuidString)", host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = disableRemoteConfigForTesting
            return config
        }

        @Test("returns isAutocaptureExceptionsEnabled false by default")
        func returnsAutocaptureExceptionsDisabledByDefault() {
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            #expect(sut.isAutocaptureExceptionsEnabled() == false)
        }

        @Test("returns isAutocaptureExceptionsEnabled true from cached config")
        func returnsAutocaptureExceptionsEnabledFromCache() {
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": true]])

            let sut = getSut(storage: storage, config: config)

            #expect(sut.isAutocaptureExceptionsEnabled() == true)
        }

        @Test("returns isAutocaptureExceptionsEnabled false from cached config when disabled")
        func returnsAutocaptureExceptionsDisabledFromCache() {
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": false]])

            let sut = getSut(storage: storage, config: config)

            #expect(sut.isAutocaptureExceptionsEnabled() == false)
        }

        @Test("enables autocapture exceptions from remote config dict")
        func enablesAutocaptureExceptionsFromRemoteConfigDict() async {
            let config = makeIsolatedConfig(disableRemoteConfigForTesting: false)
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)

            server.remoteConfigErrorTracking = ["autocaptureExceptions": true]

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            let remoteConfigLoaded = AsyncLatch()
            let token = sut.onRemoteConfigLoaded.subscribe { _ in
                remoteConfigLoaded.signal()
            }

            await remoteConfigLoaded.wait()

            #expect(sut.isAutocaptureExceptionsEnabled() == true)
            #expect(storage.getDictionary(forKey: .remoteConfig) != nil)

            _ = token
        }

        @Test("error tracking re-arms from cached config after reset")
        func errorTrackingReArmsFromCachedConfigAfterReset() async {
            let config = makeIsolatedConfig()
            server.remoteConfigErrorTracking = ["autocaptureExceptions": true]

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            // /config (the only source of error-tracking config) enables autocapture and persists
            // it under .errorTracking.
            await reloadRemoteConfig(sut)
            #expect(sut.isAutocaptureExceptionsEnabled() == true)

            // Mimic reset(): storage.reset() wipes the cached remote config but KEEPS the persisted
            // .errorTracking slice (project-level, not user data); clear() zeroes the in-memory flag.
            storage.reset()
            sut.clear()
            #expect(sut.isAutocaptureExceptionsEnabled() == false)

            // The post-reset /flags reload carries no errorTracking and the cached remote config is
            // gone, so autocapture must re-arm from the persisted .errorTracking slice.
            await loadFeatureFlags(sut)
            #expect(sut.isAutocaptureExceptionsEnabled() == true)
        }

        @Test("disables autocapture exceptions from remote config dict")
        func disablesAutocaptureExceptionsFromRemoteConfigDict() async {
            let config = makeIsolatedConfig(disableRemoteConfigForTesting: false)
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)

            server.remoteConfigErrorTracking = ["autocaptureExceptions": false]

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            let remoteConfigLoaded = AsyncLatch()
            let token = sut.onRemoteConfigLoaded.subscribe { _ in
                remoteConfigLoaded.signal()
            }

            await remoteConfigLoaded.wait()

            #expect(remoteConfigLoaded.isSignaled)
            #expect(sut.isAutocaptureExceptionsEnabled() == false)

            _ = token
        }

        @Test("disables autocapture exceptions when errorTracking is boolean false")
        func disablesAutocaptureExceptionsWhenErrorTrackingIsBooleanFalse() async {
            let config = makeIsolatedConfig(disableRemoteConfigForTesting: false)
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)

            server.remoteConfigErrorTracking = false

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            // Pre-cache an enabled config to verify it gets disabled
            storage.setDictionary(forKey: .remoteConfig, contents: ["errorTracking": ["autocaptureExceptions": true]])

            let sut = getSut(storage: storage, config: config)

            // Should initially be true from cache
            #expect(sut.isAutocaptureExceptionsEnabled() == true)

            let remoteConfigLoaded = AsyncLatch()
            let token = sut.onRemoteConfigLoaded.subscribe { _ in
                remoteConfigLoaded.signal()
            }

            await remoteConfigLoaded.wait()

            #expect(sut.isAutocaptureExceptionsEnabled() == false)

            _ = token
        }

        @Test("disables autocapture exceptions when errorTracking key is missing")
        func disablesAutocaptureExceptionsWhenErrorTrackingKeyIsMissing() async {
            let config = makeIsolatedConfig(disableRemoteConfigForTesting: false)
            config.preloadFeatureFlags = false
            config.storageManager = PostHogStorageManager(config)

            server.remoteConfigErrorTracking = nil

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            let remoteConfigLoaded = AsyncLatch()
            let token = sut.onRemoteConfigLoaded.subscribe { _ in
                remoteConfigLoaded.signal()
            }

            await remoteConfigLoaded.wait()

            #expect(remoteConfigLoaded.isSignaled)
            #expect(sut.isAutocaptureExceptionsEnabled() == false)

            _ = token
        }

        @Test("error tracking re-arms from cached config on a quota-limited flags reload")
        func errorTrackingReArmsOnQuotaLimitedFlagsReload() async {
            let config = makeIsolatedConfig()
            server.remoteConfigErrorTracking = ["autocaptureExceptions": true]

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            await reloadRemoteConfig(sut)
            #expect(sut.isAutocaptureExceptionsEnabled() == true)

            storage.reset()
            sut.clear()
            #expect(sut.isAutocaptureExceptionsEnabled() == false)

            server.quotaLimitFeatureFlags = true
            await loadFeatureFlags(sut)

            #expect(sut.isAutocaptureExceptionsEnabled() == true)
        }

        @Test("flags reload with no cached error tracking does not re-arm it")
        func flagsReloadWithoutCachedErrorTrackingDoesNotReArm() async {
            let config = makeIsolatedConfig()

            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)
            #expect(sut.isAutocaptureExceptionsEnabled() == false)

            await loadFeatureFlags(sut)

            #expect(sut.isAutocaptureExceptionsEnabled() == false)
        }
    }

    @Suite("Test Capture Performance Config")
    class TestCapturePerformanceConfig: BaseTestClass {
        private func makeIsolatedConfig(disableRemoteConfigForTesting: Bool = true) -> PostHogConfig {
            let config = PostHogConfig(projectToken: "\(testProjectToken)-\(UUID().uuidString)", host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = disableRemoteConfigForTesting
            return config
        }

        @Test("capture performance stays in the cached remote config across reset")
        func capturePerformanceSurvivesReset() async {
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            await reloadRemoteConfig(sut)
            #expect(sut.getRemoteConfig()?["capturePerformance"] != nil)

            storage.reset()
            sut.clear()

            #expect(storage.getDictionary(forKey: .remoteConfig) != nil)
            #expect(sut.getRemoteConfig()?["capturePerformance"] != nil)
        }
    }

    @Suite("Test minimal flag called events gate")
    class TestMinimalFlagCalledEventsGate: BaseTestClass {
        private func makeIsolatedConfig() -> PostHogConfig {
            let config = PostHogConfig(projectToken: "\(testProjectToken)-\(UUID().uuidString)", host: "http://localhost:9001")
            config.disableRemoteConfigForTesting = true
            return config
        }

        @Test("gate is off by default and stays off when the response omits the field")
        func gateOffWhenFieldAbsent() async {
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)

            #expect(sut.sendMinimalFlagCalledEvents == false)

            await loadFeatureFlags(sut)

            #expect(sut.sendMinimalFlagCalledEvents == false)
        }

        @Test("gate persists alongside cached flags across a simulated restart")
        func gatePersistsAcrossRestart() async {
            server.minimalFlagCalledEvents = true
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)
            await loadFeatureFlags(sut)

            #expect(sut.sendMinimalFlagCalledEvents == true)

            // a fresh instance on the same storage re-reads the persisted gate
            let restarted = getSut(storage: storage, config: config)

            #expect(restarted.sendMinimalFlagCalledEvents == true)
        }

        @Test("gate turns off when a later response no longer carries it")
        func gateClearsWhenFieldDisappears() async {
            server.minimalFlagCalledEvents = true
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)
            await loadFeatureFlags(sut)

            #expect(sut.sendMinimalFlagCalledEvents == true)

            server.minimalFlagCalledEvents = false
            await loadFeatureFlags(sut)

            #expect(sut.sendMinimalFlagCalledEvents == false)
        }

        @Test("clear() drops the persisted gate")
        func clearDropsGate() async {
            server.minimalFlagCalledEvents = true
            let config = makeIsolatedConfig()
            let storage = PostHogStorage(config)
            defer { storage.reset() }

            let sut = getSut(storage: storage, config: config)
            await loadFeatureFlags(sut)

            #expect(sut.sendMinimalFlagCalledEvents == true)

            sut.clear()

            #expect(sut.sendMinimalFlagCalledEvents == false)
        }
    }
}
