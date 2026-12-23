#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    import OHHTTPStubs
    import OHHTTPStubsSwift
    @_spi(PostHogInternal) @testable import PostHog
    #if !SWIFT_PACKAGE
        import CwlCatchException
    #endif
    import Testing

    @Suite("Session Replay Plugin Remote Config Tests")
    class PostHogSessionReplayPluginTests {
        struct IgnoredNetworkRequestCase: CustomTestStringConvertible {
            let name: String
            let requestURL: String
            let apiHost: String
            let snapshotEndpoint: String
            let expected: Bool

            var testDescription: String { name }
        }

        // MARK: - Console Logs Plugin Tests

        @Test("Console logs plugin disabled when remote config is nil")
        func consoleLogsPluginDisabledWhenConfigNil() {
            #expect(PostHogSessionReplayConsoleLogsPlugin.isEnabledRemotely(remoteConfig: nil) == false)
        }

        @Test("Console logs plugin disabled when sessionRecording missing")
        func consoleLogsPluginDisabledWhenSessionRecordingMissing() {
            let config: [String: Any] = ["someOtherKey": true]
            #expect(PostHogSessionReplayConsoleLogsPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        @Test("Console logs plugin enabled when consoleLogRecordingEnabled is true")
        func consoleLogsPluginEnabledWhenTrue() {
            let config: [String: Any] = [
                "sessionRecording": ["consoleLogRecordingEnabled": true],
            ]
            #expect(PostHogSessionReplayConsoleLogsPlugin.isEnabledRemotely(remoteConfig: config) == true)
        }

        @Test("Console logs plugin disabled when consoleLogRecordingEnabled is missing")
        func consoleLogsPluginDisabledWhenKeyMissing() {
            let config: [String: Any] = [
                "sessionRecording": ["otherKey": "value"],
            ]
            #expect(PostHogSessionReplayConsoleLogsPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        @Test("Console logs plugin disabled when consoleLogRecordingEnabled is false")
        func consoleLogsPluginDisabledWhenFalse() {
            let config: [String: Any] = [
                "sessionRecording": ["consoleLogRecordingEnabled": false],
            ]
            #expect(PostHogSessionReplayConsoleLogsPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        // MARK: - Network Plugin Tests

        @Test("Network plugin disabled when remote config is nil")
        func networkPluginDisabledWhenConfigNil() {
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: nil) == false)
        }

        @Test("Network plugin disabled when capturePerformance missing")
        func networkPluginDisabledWhenCapturePerformanceMissing() {
            let config: [String: Any] = ["someOtherKey": true]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        @Test("Network plugin enabled when capturePerformance is true")
        func networkPluginEnabledWhenCapturePerformanceIsTrue() {
            let config: [String: Any] = ["capturePerformance": true]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == true)
        }

        @Test("Network plugin enabled when capturePerformance is an object")
        func networkPluginEnabledWhenCapturePerformanceIsObject() {
            let config: [String: Any] = [
                "capturePerformance": [
                    "network_timing": true,
                    "web_vitals": false,
                ],
            ]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == true)
        }

        @Test("Network plugin disabled when capturePerformance object has network_timing false")
        func networkPluginDisabledWhenNetworkTimingFalse() {
            let config: [String: Any] = [
                "capturePerformance": [
                    "network_timing": false,
                    "web_vitals": true,
                ],
            ]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        @Test("Network plugin disabled when capturePerformance is empty object")
        func networkPluginDisabledWhenEmptyObject() {
            let config: [String: Any] = [
                "capturePerformance": [:],
            ]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        @Test("Network plugin disabled when capturePerformance object missing network_timing")
        func networkPluginDisabledWhenNetworkTimingMissing() {
            let config: [String: Any] = [
                "capturePerformance": [
                    "web_vitals": true,
                ],
            ]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        @Test("Network plugin disabled when capturePerformance object has null web_vitals_allowed_metrics")
        func networkPluginDisabledWhenNetworkTimingIsNull() {
            let config: [String: Any?] = [
                "capturePerformance": [
                    "network_timing": true,
                    "web_vitals_allowed_metrics": nil,
                ],
            ]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == true)
        }

        @Test("Network plugin disabled when capturePerformance object has NSNull web_vitals_allowed_metrics")
        func networkPluginDisabledWhenNetworkTimingIsNSNull() {
            let config: [String: Any?] = [
                "capturePerformance": [
                    "network_timing": true,
                    "web_vitals_allowed_metrics": NSNull(),
                ],
            ]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == true)
        }

        @Test("Network plugin disabled when capturePerformance is false")
        func networkPluginDisabledWhenCapturePerformanceIsFalse() {
            let config: [String: Any] = [
                "capturePerformance": false,
            ]
            #expect(PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: config) == false)
        }

        // MARK: - Remote network timing SPI

        private func makeSdk(
            cachedRemoteConfig: [String: Any]?,
            sessionReplay: Bool = true,
            captureNetworkTelemetry: Bool = true,
            captureNetworkHeaders: Bool = false,
            captureNetworkBodies: Bool = false
        ) -> PostHogSDK {
            let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
            config.sessionReplay = sessionReplay
            config.sessionReplayConfig.captureNetworkTelemetry = captureNetworkTelemetry
            config.sessionReplayConfig.captureNetworkHeaders = captureNetworkHeaders
            config.sessionReplayConfig.captureNetworkBodies = captureNetworkBodies
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.preloadFeatureFlags = false
            config.disableRemoteConfigForTesting = true
            if let cachedRemoteConfig {
                PostHogStorage(config).setDictionary(forKey: .remoteConfig, contents: cachedRemoteConfig)
            }
            PostHogReplayIntegration.clearInstalls()
            return PostHogSDK.with(config)
        }

        @Test("Remote network timing SPI returns false with no cached remote config")
        func remoteNetworkTimingFalseWithoutCachedConfig() {
            let sut = makeSdk(cachedRemoteConfig: nil)
            defer { sut.close() }

            #expect(sut.isSessionReplayNetworkTimingEnabledRemotely() == false)
        }

        @Test("Remote network timing SPI returns the cached capturePerformance value", arguments: [
            (["network_timing": true] as Any, true),
            (["network_timing": false] as Any, false),
            (false as Any, false),
        ])
        func remoteNetworkTimingReadsCachedConfig(capturePerformance: Any, expected: Bool) {
            let sut = makeSdk(cachedRemoteConfig: ["capturePerformance": capturePerformance])
            defer { sut.close() }

            #expect(sut.isSessionReplayNetworkTimingEnabledRemotely() == expected)
        }

        @Test("Remote network timing SPI ignores the local captureNetworkTelemetry flag", arguments: [true, false])
        func remoteNetworkTimingIgnoresLocalFlag(remoteEnabled: Bool) {
            let sut = makeSdk(
                cachedRemoteConfig: ["capturePerformance": ["network_timing": remoteEnabled]],
                captureNetworkTelemetry: false
            )
            defer { sut.close() }

            #expect(sut.isSessionReplayNetworkTimingEnabledRemotely() == remoteEnabled)
        }

        // MARK: - Remote network payload capture SPIs

        @Test("Remote network payload capture SPIs return false with no cached remote config")
        func remoteNetworkPayloadCaptureFalseWithoutCachedConfig() {
            let sut = makeSdk(cachedRemoteConfig: nil, captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            #expect(sut.isSessionReplayNetworkHeadersEnabledRemotely() == false)
            #expect(sut.isSessionReplayNetworkBodiesEnabledRemotely() == false)
        }

        @Test("Remote network payload capture SPIs read recordHeaders and recordBody independently", arguments: [
            (true, false),
            (false, true),
            (true, true),
            (false, false),
        ])
        func remoteNetworkPayloadCaptureReadsFlagsIndependently(recordHeaders: Bool, recordBody: Bool) {
            let sut = makeSdk(
                cachedRemoteConfig: [
                    "sessionRecording": [
                        "networkPayloadCapture": [
                            "recordHeaders": recordHeaders,
                            "recordBody": recordBody,
                        ],
                    ],
                ],
                captureNetworkHeaders: !recordHeaders,
                captureNetworkBodies: !recordBody
            )
            defer { sut.close() }

            #expect(sut.isSessionReplayNetworkHeadersEnabledRemotely() == recordHeaders)
            #expect(sut.isSessionReplayNetworkBodiesEnabledRemotely() == recordBody)
        }

        @Test("Remote network payload capture SPIs reject non-boolean values", arguments: [
            ["sessionRecording": ["networkPayloadCapture": ["recordHeaders": NSNumber(value: 1), "recordBody": NSNumber(value: 1)]]],
            ["sessionRecording": ["networkPayloadCapture": ["recordHeaders": "true", "recordBody": "true"]]],
            ["sessionRecording": ["networkPayloadCapture": ["recordHeaders": ["request": true], "recordBody": ["request": true]]]],
            ["sessionRecording": ["networkPayloadCapture": ["recordHeaders": NSNull(), "recordBody": NSNull()]]],
            ["sessionRecording": true],
        ] as [[String: Any]])
        func remoteNetworkPayloadCaptureRejectsNonBooleans(remoteConfig: [String: Any]) {
            let sut = makeSdk(
                cachedRemoteConfig: remoteConfig,
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            #expect(sut.isSessionReplayNetworkHeadersEnabledRemotely() == false)
            #expect(sut.isSessionReplayNetworkBodiesEnabledRemotely() == false)
        }

        @Test("Remote network payload capture SPIs survive reset")
        func remoteNetworkPayloadCaptureSurvivesReset() {
            let sut = makeSdk(cachedRemoteConfig: [
                "sessionRecording": [
                    "networkPayloadCapture": [
                        "recordHeaders": true,
                        "recordBody": true,
                    ],
                ],
            ])
            defer { sut.close() }

            sut.reset()

            #expect(sut.isSessionReplayNetworkHeadersEnabledRemotely() == true)
            #expect(sut.isSessionReplayNetworkBodiesEnabledRemotely() == true)
        }

        @Test("captureReplayEvents SPI is accessible and drops records when replay is not installed")
        func captureReplayEventsSPIDropsWithoutReplay() {
            let sut = makeSdk(cachedRemoteConfig: nil, sessionReplay: false)
            defer { sut.close() }

            sut.captureReplayEvents([["type": 5]], sessionId: "session-1", date: Date())
        }

        // MARK: - Wrapper network capture state & synchronous gate SPIs

        private func makeNetworkLifecycleSdk(
            cachedRemoteConfig: [String: Any]?,
            host: String = "http://localhost:9001",
            sessionReplay: Bool = true,
            optOut: Bool = false,
            snapshots: ReplaySnapshots? = nil
        ) -> PostHogSDK {
            let config = PostHogConfig(projectToken: UUID().uuidString, host: host)
            config.sessionReplay = sessionReplay
            config.optOut = optOut
            config.persistOptOut = false
            config.sessionReplayConfig.captureNetworkTelemetry = false
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.preloadFeatureFlags = false
            config.disableRemoteConfigForTesting = true
            config.captureApplicationLifecycleEvents = false
            config.captureScreenViews = false
            if let snapshots {
                config.setBeforeSend { event in
                    snapshots.record(event)
                    return nil
                }
            }
            if let cachedRemoteConfig {
                PostHogStorage(config).setDictionary(forKey: .remoteConfig, contents: cachedRemoteConfig)
            }
            PostHogReplayIntegration.clearInstalls()
            return PostHogSDK.with(config)
        }

        private func fullRemoteConfig(
            sessionRecordingEnabled: Bool = true,
            networkTiming: Bool = true,
            recordHeaders: Bool = true,
            recordBody: Bool = true
        ) -> [String: Any] {
            let sessionRecording: Any = if sessionRecordingEnabled {
                [
                    "endpoint": "/s/",
                    "networkPayloadCapture": [
                        "recordHeaders": recordHeaders,
                        "recordBody": recordBody,
                    ],
                ] as [String: Any]
            } else {
                false
            }
            return [
                "sessionRecording": sessionRecording,
                "capturePerformance": [
                    "network_timing": networkTiming,
                ],
            ]
        }

        private func sampleWrapperRequestItem() -> [String: Any] {
            [
                "name": "https://api.example.com/items",
                "method": "POST",
                "responseStatus": 200,
                "duration": Int64(42),
                "requestHeaders": ["content-type": "application/json"],
                "responseHeaders": ["content-type": "application/json"],
                "requestBody": "{\"a\":1}",
                "responseBody": "{\"ok\":true}",
            ]
        }

        private func capturedNetworkRequests(from snapshots: ReplaySnapshots) -> [[String: Any]] {
            snapshots.posts.flatMap { post in
                post.data.compactMap { record -> [String: Any]? in
                    guard record["type"] as? Int == 6,
                          let data = record["data"] as? [String: Any],
                          data["plugin"] as? String == "rrweb/network@1",
                          let payload = data["payload"] as? [String: Any],
                          let requests = payload["requests"] as? [[String: Any]]
                    else {
                        return nil
                    }
                    return requests.first
                }
            }
        }

        private func reloadRemoteConfig(
            on sut: PostHogSDK,
            host: String,
            payload: [String: Any]
        ) async throws {
            let urlHost = try #require(URL(string: host)?.host)
            let token = sut.config.projectToken
            let data = try JSONSerialization.data(withJSONObject: payload)
            let stubHandle = stub(condition: isHost(urlHost) && isPath("/array/\(token)/config")) { _ in
                HTTPStubsResponse(data: data, statusCode: 200, headers: ["Content-Type": "application/json"])
            }
            defer { HTTPStubs.removeStub(stubHandle) }

            await withCheckedContinuation { continuation in
                sut.remoteConfig?.reloadRemoteConfig { _ in
                    DispatchQueue.main.async {
                        continuation.resume()
                    }
                }
            }
            await drainReplayQueue()
        }

        @Test("Network capture state tracks initial generations before and after activation")
        func networkCaptureStateTracksInitialActivation() {
            let inactiveSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: false
            )
            defer { inactiveSut.close() }

            let beforeStart = inactiveSut.sessionReplayNetworkCaptureState()
            #expect(beforeStart.replayActive == false)
            #expect(beforeStart.optedOut == false)
            #expect(beforeStart.explicitlyStopped == false)
            #expect(beforeStart.replayActivationGeneration == 0)
            #expect(beforeStart.stopGeneration == 0)
            #expect(beforeStart.lifecycleGeneration == 0)
            #expect(beforeStart.remoteNetworkTimingEnabled == true)
            #expect(beforeStart.remoteRecordHeaders == true)
            #expect(beforeStart.remoteRecordBody == true)

            inactiveSut.startSessionRecording()

            let afterStart = inactiveSut.sessionReplayNetworkCaptureState()
            #expect(afterStart.replayActive == true)
            #expect(afterStart.optedOut == false)
            #expect(afterStart.explicitlyStopped == false)
            #expect(afterStart.replayActivationGeneration == 1)
            #expect(afterStart.stopGeneration == 0)
            #expect(afterStart.lifecycleGeneration == beforeStart.lifecycleGeneration)

            let activeSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true
            )
            defer { activeSut.close() }

            let initialActive = activeSut.sessionReplayNetworkCaptureState()
            #expect(initialActive.replayActive == true)
            #expect(initialActive.optedOut == false)
            #expect(initialActive.explicitlyStopped == false)
            #expect(initialActive.replayActivationGeneration == 1)
            #expect(initialActive.stopGeneration == 0)
            #expect(initialActive.lifecycleGeneration == 0)
        }

        @Test("stopSessionRecording increments stopGeneration while active and inactive, and ignores opt-out")
        func stopSessionRecordingUpdatesStateAndIgnoresOptOut() {
            let inactiveSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: false
            )
            defer { inactiveSut.close() }

            let initial = inactiveSut.sessionReplayNetworkCaptureState()
            #expect(initial.replayActive == false)
            #expect(initial.optedOut == false)
            #expect(initial.explicitlyStopped == false)
            #expect(initial.stopGeneration == 0)
            #expect(initial.lifecycleGeneration == 0)

            inactiveSut.stopSessionRecording()
            let firstStop = inactiveSut.sessionReplayNetworkCaptureState()
            #expect(firstStop.replayActive == false)
            #expect(firstStop.explicitlyStopped == true)
            #expect(firstStop.stopGeneration == 1)

            inactiveSut.stopSessionRecording()
            let secondStop = inactiveSut.sessionReplayNetworkCaptureState()
            #expect(secondStop.replayActive == false)
            #expect(secondStop.explicitlyStopped == true)
            #expect(secondStop.stopGeneration == 2)

            inactiveSut.optOut()
            let optedOut = inactiveSut.sessionReplayNetworkCaptureState()
            #expect(optedOut.optedOut == true)
            #expect(optedOut.lifecycleGeneration == secondStop.lifecycleGeneration + 1)

            inactiveSut.stopSessionRecording()
            let stopWhileOptedOut = inactiveSut.sessionReplayNetworkCaptureState()
            #expect(stopWhileOptedOut.optedOut == true)
            #expect(stopWhileOptedOut.stopGeneration == 2)
            #expect(stopWhileOptedOut.explicitlyStopped == true)

            let activeSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true
            )
            defer { activeSut.close() }

            let activeInitial = activeSut.sessionReplayNetworkCaptureState()
            #expect(activeInitial.replayActive == true)
            #expect(activeInitial.optedOut == false)
            #expect(activeInitial.replayActivationGeneration == 1)
            #expect(activeInitial.stopGeneration == 0)
            #expect(activeInitial.lifecycleGeneration == 0)

            activeSut.stopSessionRecording()
            let afterActiveStop = activeSut.sessionReplayNetworkCaptureState()
            #expect(afterActiveStop.replayActive == false)
            #expect(afterActiveStop.optedOut == false)
            #expect(afterActiveStop.explicitlyStopped == true)
            #expect(afterActiveStop.replayActivationGeneration == 1)
            #expect(afterActiveStop.stopGeneration == 1)

            activeSut.optOut()
            let activeOptedOut = activeSut.sessionReplayNetworkCaptureState()
            #expect(activeOptedOut.optedOut == true)
            #expect(activeOptedOut.lifecycleGeneration == afterActiveStop.lifecycleGeneration + 1)
            activeSut.stopSessionRecording()
            #expect(activeSut.sessionReplayNetworkCaptureState().stopGeneration == 1)
        }

        @Test("startSessionRecording clears explicitlyStopped and increments activation without resetting stopGeneration")
        func startSessionRecordingClearsStopAndIncrementsActivation() {
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true
            )
            defer { sut.close() }

            let initial = sut.sessionReplayNetworkCaptureState()
            #expect(initial.optedOut == false)
            #expect(initial.lifecycleGeneration == 0)
            #expect(initial.replayActivationGeneration == 1)
            #expect(initial.stopGeneration == 0)

            sut.stopSessionRecording()
            let stopped = sut.sessionReplayNetworkCaptureState()
            #expect(stopped.replayActive == false)
            #expect(stopped.explicitlyStopped == true)
            #expect(stopped.replayActivationGeneration == 1)
            #expect(stopped.stopGeneration == 1)

            sut.startSessionRecording()
            let restarted = sut.sessionReplayNetworkCaptureState()
            #expect(restarted.replayActive == true)
            #expect(restarted.optedOut == false)
            #expect(restarted.explicitlyStopped == false)
            #expect(restarted.replayActivationGeneration == 2)
            #expect(restarted.stopGeneration == 1)
        }

        @Test("onSessionReplayNetworkCaptureStateChanged pushes updates across stop, start, remote config, and unsubscribe")
        func stateChangeListenerReceivesLiveUpdatesAndUnsubscribes() async throws {
            let host = "https://\(UUID().uuidString.lowercased()).posthog.test"
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                host: host,
                sessionReplay: true
            )
            defer { sut.close() }

            _ = sut.sessionReplayNetworkCaptureState()

            final class RecordedStates: @unchecked Sendable {
                private let lock = NSLock()
                private var items: [PostHogSessionReplayNetworkCaptureState] = []

                func append(_ state: PostHogSessionReplayNetworkCaptureState) {
                    lock.withLock { items.append(state) }
                }

                var all: [PostHogSessionReplayNetworkCaptureState] {
                    lock.withLock { items }
                }
            }

            let recorded = RecordedStates()
            let unsubscribe = sut.onSessionReplayNetworkCaptureStateChanged { state in
                recorded.append(state)
            }

            sut.stopSessionRecording()
            #expect(recorded.all.last?.explicitlyStopped == true)
            #expect(recorded.all.last?.stopGeneration == 1)
            #expect(recorded.all.last?.replayActive == false)

            sut.startSessionRecording()
            #expect(recorded.all.last?.explicitlyStopped == false)
            #expect(recorded.all.last?.replayActivationGeneration == 2)
            #expect(recorded.all.last?.replayActive == true)

            try await reloadRemoteConfig(
                on: sut,
                host: host,
                payload: fullRemoteConfig(recordHeaders: false, recordBody: false)
            )
            #expect(recorded.all.last?.remoteRecordHeaders == false)
            #expect(recorded.all.last?.remoteRecordBody == false)
            #expect(recorded.all.last?.remoteNetworkTimingEnabled == true)

            try await reloadRemoteConfig(
                on: sut,
                host: host,
                payload: fullRemoteConfig(networkTiming: false, recordHeaders: false, recordBody: false)
            )
            #expect(recorded.all.last?.remoteNetworkTimingEnabled == false)

            try await reloadRemoteConfig(
                on: sut,
                host: host,
                payload: fullRemoteConfig(sessionRecordingEnabled: false, networkTiming: false, recordHeaders: false, recordBody: false)
            )
            #expect(recorded.all.last?.replayActive == false)
            #expect(recorded.all.last?.stopGeneration == 2)

            let countBeforeUnsubscribe = recorded.all.count
            unsubscribe()
            sut.stopSessionRecording()
            #expect(recorded.all.count == countBeforeUnsubscribe)
        }

        @Test("optIn after stopSessionRecording and optOut preserves explicitlyStopped and generations without transient active state")
        func optInAfterStopAndOptOutPreservesExplicitlyStopped() {
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true
            )
            defer { sut.close() }

            let initial = sut.sessionReplayNetworkCaptureState()
            #expect(initial.replayActive == true)
            #expect(initial.optedOut == false)
            #expect(initial.explicitlyStopped == false)

            sut.stopSessionRecording()
            let stopped = sut.sessionReplayNetworkCaptureState()
            #expect(stopped.replayActive == false)
            #expect(stopped.explicitlyStopped == true)
            #expect(stopped.replayActivationGeneration == initial.replayActivationGeneration)
            #expect(stopped.stopGeneration == initial.stopGeneration + 1)

            sut.optOut()
            let optedOut = sut.sessionReplayNetworkCaptureState()
            #expect(optedOut.optedOut == true)
            #expect(optedOut.replayActive == false)
            #expect(optedOut.explicitlyStopped == true)
            #expect(optedOut.replayActivationGeneration == stopped.replayActivationGeneration)
            #expect(optedOut.stopGeneration == stopped.stopGeneration)

            final class RecordedStates: @unchecked Sendable {
                private let lock = NSLock()
                private var items: [PostHogSessionReplayNetworkCaptureState] = []

                func append(_ state: PostHogSessionReplayNetworkCaptureState) {
                    lock.withLock { items.append(state) }
                }

                var all: [PostHogSessionReplayNetworkCaptureState] {
                    lock.withLock { items }
                }
            }

            let recorded = RecordedStates()
            let unsubscribe = sut.onSessionReplayNetworkCaptureStateChanged { state in
                recorded.append(state)
            }
            defer { unsubscribe() }

            sut.optIn()

            let optInStates = recorded.all
            #expect(!optInStates.isEmpty)
            #expect(optInStates.allSatisfy { !$0.replayActive && $0.explicitlyStopped })
            #expect(optInStates.allSatisfy {
                $0.replayActivationGeneration == optedOut.replayActivationGeneration
                    && $0.stopGeneration == optedOut.stopGeneration
            })

            let finalState = sut.sessionReplayNetworkCaptureState()
            #expect(finalState.optedOut == false)
            #expect(finalState.replayActive == false)
            #expect(finalState.explicitlyStopped == true)
            #expect(finalState.replayActivationGeneration == optedOut.replayActivationGeneration)
            #expect(finalState.stopGeneration == optedOut.stopGeneration)
            #expect(finalState.lifecycleGeneration == optedOut.lifecycleGeneration + 1)
            #expect(optInStates.last == finalState)
        }

        @Test("captureWrapperReplayNetworkRecord handles unknown start mirror fail-closed")
        func wrapperCaptureUnknownMirrorMatrix() async {
            let snapshots = ReplaySnapshots()
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true,
                snapshots: snapshots
            )
            defer { sut.close() }

            let initial = sut.sessionReplayNetworkCaptureState()
            #expect(initial.optedOut == false)
            #expect(initial.lifecycleGeneration == 0)
            #expect(initial.stopGeneration == 0)

            let accepted = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .unknown
            )
            #expect(accepted == true)
            await drainReplayQueue()

            let requests = capturedNetworkRequests(from: snapshots)
            #expect(requests.count == 1)
            #expect(requests[0]["requestHeaders"] == nil)
            #expect(requests[0]["responseHeaders"] == nil)
            #expect(requests[0]["requestBody"] == nil)
            #expect(requests[0]["responseBody"] == nil)
            #expect(requests[0]["name"] as? String == "https://api.example.com/items")

            sut.stopSessionRecording()
            sut.startSessionRecording()
            let restarted = sut.sessionReplayNetworkCaptureState()
            #expect(restarted.stopGeneration == 1)

            let rejectedAfterStopStart = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .unknown
            )
            #expect(rejectedAfterStopStart == false)
            await drainReplayQueue()
            #expect(capturedNetworkRequests(from: snapshots).count == 1)
        }

        @Test("captureWrapperReplayNetworkRecord handles knownInactive start mirror")
        func wrapperCaptureKnownInactiveMirrorMatrix() async {
            let snapshots = ReplaySnapshots()
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: false,
                snapshots: snapshots
            )
            defer { sut.close() }

            let initial = sut.sessionReplayNetworkCaptureState()
            #expect(initial.replayActive == false)
            #expect(initial.optedOut == false)
            #expect(initial.lifecycleGeneration == 0)
            #expect(initial.stopGeneration == 0)

            sut.startSessionRecording()
            let accepted = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .knownInactive,
                startStopGeneration: initial.stopGeneration,
                startLifecycleGeneration: initial.lifecycleGeneration
            )
            #expect(accepted == true)
            await drainReplayQueue()

            let requests = capturedNetworkRequests(from: snapshots)
            #expect(requests.count == 1)
            #expect(requests[0]["requestHeaders"] == nil)
            #expect(requests[0]["responseHeaders"] == nil)
            #expect(requests[0]["requestBody"] == nil)
            #expect(requests[0]["responseBody"] == nil)

            sut.stopSessionRecording()
            let stopped = sut.sessionReplayNetworkCaptureState()
            let rejectedWhileStopped = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .knownInactive,
                startStopGeneration: stopped.stopGeneration,
                startLifecycleGeneration: stopped.lifecycleGeneration
            )
            #expect(rejectedWhileStopped == false)

            sut.startSessionRecording()
            let rejectedAfterStopChange = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .knownInactive,
                startStopGeneration: initial.stopGeneration,
                startLifecycleGeneration: initial.lifecycleGeneration
            )
            #expect(rejectedAfterStopChange == false)
            await drainReplayQueue()
            #expect(capturedNetworkRequests(from: snapshots).count == 1)
        }

        @Test("captureWrapperReplayNetworkRecord enforces active mirror generations and remote payload toggles")
        func wrapperCaptureActiveMirrorMatrix() async throws {
            let host = "https://\(UUID().uuidString.lowercased()).posthog.test"
            let snapshots = ReplaySnapshots()
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                host: host,
                sessionReplay: true,
                snapshots: snapshots
            )
            defer { sut.close() }

            let startState = sut.sessionReplayNetworkCaptureState()
            let acceptedFull = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration
            )
            #expect(acceptedFull == true)
            await drainReplayQueue()

            let fullRequests = capturedNetworkRequests(from: snapshots)
            #expect(fullRequests.count == 1)
            #expect(fullRequests[0]["requestHeaders"] as? [String: String] == ["content-type": "application/json"])
            #expect(fullRequests[0]["responseHeaders"] as? [String: String] == ["content-type": "application/json"])
            #expect(fullRequests[0]["requestBody"] as? String == "{\"a\":1}")
            #expect(fullRequests[0]["responseBody"] as? String == "{\"ok\":true}")

            try await reloadRemoteConfig(
                on: sut,
                host: host,
                payload: fullRemoteConfig(recordHeaders: false, recordBody: true)
            )
            let acceptedNoHeaders = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration
            )
            #expect(acceptedNoHeaders == true)
            await drainReplayQueue()
            let noHeadersRequest = capturedNetworkRequests(from: snapshots)[1]
            #expect(noHeadersRequest["requestHeaders"] == nil)
            #expect(noHeadersRequest["responseHeaders"] == nil)
            #expect(noHeadersRequest["requestBody"] as? String == "{\"a\":1}")
            #expect(noHeadersRequest["responseBody"] as? String == "{\"ok\":true}")

            try await reloadRemoteConfig(
                on: sut,
                host: host,
                payload: fullRemoteConfig(recordHeaders: true, recordBody: false)
            )
            let acceptedNoBodies = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration
            )
            #expect(acceptedNoBodies == true)
            await drainReplayQueue()
            let noBodiesRequest = capturedNetworkRequests(from: snapshots)[2]
            #expect(noBodiesRequest["requestHeaders"] as? [String: String] == ["content-type": "application/json"])
            #expect(noBodiesRequest["responseHeaders"] as? [String: String] == ["content-type": "application/json"])
            #expect(noBodiesRequest["requestBody"] == nil)
            #expect(noBodiesRequest["responseBody"] == nil)

            sut.stopSessionRecording()
            #expect(sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration
            ) == false)

            sut.startSessionRecording()
            #expect(sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration
            ) == false)

            let restartedState = sut.sessionReplayNetworkCaptureState()
            sut.reset()
            let afterResetState = sut.sessionReplayNetworkCaptureState()
            #expect(afterResetState.lifecycleGeneration == restartedState.lifecycleGeneration + 1)
            #expect(sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: restartedState.replayActivationGeneration,
                startStopGeneration: restartedState.stopGeneration,
                startLifecycleGeneration: restartedState.lifecycleGeneration
            ) == false)

            sut.optOut()
            sut.optIn()
            let afterConsentToggle = sut.sessionReplayNetworkCaptureState()
            #expect(afterConsentToggle.optedOut == false)
            #expect(afterConsentToggle.lifecycleGeneration == afterResetState.lifecycleGeneration + 2)
            #expect(sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: afterResetState.replayActivationGeneration,
                startStopGeneration: afterResetState.stopGeneration,
                startLifecycleGeneration: afterResetState.lifecycleGeneration
            ) == false)

            await drainReplayQueue()
            #expect(capturedNetworkRequests(from: snapshots).count == 3)
        }

        @Test("captureWrapperReplayNetworkRecord rejects unknown start mirror after close/setup, optOut/optIn, and inactive reset")
        func wrapperCaptureRejectsUnknownMirrorAfterLifecycleTransitions() async {
            let snapshots = ReplaySnapshots()

            // close() + setup() keeps stop/activation/lifecycle counters monotonic and sets optedOut while closed.
            let closeReSetupSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true,
                snapshots: snapshots
            )
            defer { closeReSetupSut.close() }
            let savedConfig = closeReSetupSut.config
            let beforeClose = closeReSetupSut.sessionReplayNetworkCaptureState()
            #expect(beforeClose.optedOut == false)
            #expect(beforeClose.lifecycleGeneration == 0)
            #expect(beforeClose.stopGeneration == 0)
            #expect(beforeClose.replayActivationGeneration == 1)

            closeReSetupSut.close()
            let whileClosed = closeReSetupSut.sessionReplayNetworkCaptureState()
            #expect(whileClosed.optedOut == true)
            #expect(whileClosed.lifecycleGeneration == 1)
            #expect(whileClosed.stopGeneration == 1)
            #expect(whileClosed.replayActivationGeneration == 1)

            closeReSetupSut.setup(savedConfig)
            let afterReSetup = closeReSetupSut.sessionReplayNetworkCaptureState()
            #expect(afterReSetup.optedOut == false)
            #expect(afterReSetup.lifecycleGeneration == 2)
            #expect(afterReSetup.stopGeneration == 1)
            #expect(afterReSetup.replayActivationGeneration == 2)
            #expect(closeReSetupSut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .unknown
            ) == false)

            // optOut() + optIn() bumps lifecycleGeneration so unknown start mirror fails closed.
            let consentSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true,
                snapshots: snapshots
            )
            defer { consentSut.close() }
            consentSut.optOut()
            #expect(consentSut.sessionReplayNetworkCaptureState().optedOut == true)
            consentSut.optIn()
            let afterOptIn = consentSut.sessionReplayNetworkCaptureState()
            #expect(afterOptIn.optedOut == false)
            #expect(afterOptIn.lifecycleGeneration == 2)
            #expect(consentSut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .unknown
            ) == false)

            // reset() while replay is inactive bumps lifecycleGeneration without bumping stopGeneration.
            let inactiveResetSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: false,
                snapshots: snapshots
            )
            defer { inactiveResetSut.close() }
            let beforeReset = inactiveResetSut.sessionReplayNetworkCaptureState()
            #expect(beforeReset.replayActive == false)
            #expect(beforeReset.stopGeneration == 0)
            #expect(beforeReset.lifecycleGeneration == 0)

            inactiveResetSut.reset()
            inactiveResetSut.remoteConfig?.setSessionReplayFlagActiveForTesting(true)
            let afterReset = inactiveResetSut.sessionReplayNetworkCaptureState()
            #expect(afterReset.stopGeneration == 0)
            #expect(afterReset.lifecycleGeneration == 1)

            inactiveResetSut.startSessionRecording()
            let afterStart = inactiveResetSut.sessionReplayNetworkCaptureState()
            #expect(afterStart.replayActive == true)
            #expect(afterStart.stopGeneration == 0)
            #expect(afterStart.lifecycleGeneration == 1)
            #expect(inactiveResetSut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .unknown
            ) == false)

            await drainReplayQueue()
            #expect(capturedNetworkRequests(from: snapshots).isEmpty)
        }

        @Test("captureWrapperReplayNetworkRecord fails closed when required generation parameters are nil")
        func wrapperCaptureRejectsNilGenerations() async {
            let snapshots = ReplaySnapshots()
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: false,
                snapshots: snapshots
            )
            defer { sut.close() }

            let inactiveState = sut.sessionReplayNetworkCaptureState()
            sut.startSessionRecording()
            let activeState = sut.sessionReplayNetworkCaptureState()
            #expect(activeState.replayActive == true)

            #expect(sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: activeState.replayActivationGeneration,
                startStopGeneration: activeState.stopGeneration,
                startLifecycleGeneration: nil
            ) == false)
            #expect(sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .knownInactive,
                startStopGeneration: inactiveState.stopGeneration,
                startLifecycleGeneration: nil
            ) == false)
            #expect(sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                startMirrorState: .knownInactive,
                startStopGeneration: nil,
                startLifecycleGeneration: inactiveState.lifecycleGeneration
            ) == false)

            await drainReplayQueue()
            #expect(capturedNetworkRequests(from: snapshots).isEmpty)
        }

        @Test("State change listener re-entrancy and concurrent lock acquisition complete without deadlock")
        func stateChangeListenerConcurrentReentrancyDoesNotDeadlock() {
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true
            )
            defer { sut.close() }

            final class RecordedStates: @unchecked Sendable {
                private let lock = NSLock()
                private var items: [PostHogSessionReplayNetworkCaptureState] = []

                func append(_ state: PostHogSessionReplayNetworkCaptureState) {
                    lock.withLock { items.append(state) }
                }

                var all: [PostHogSessionReplayNetworkCaptureState] {
                    lock.withLock { items }
                }
            }

            // Recursive because synchronous listener delivery runs on the calling thread when no other delivery is active.
            let customLock = NSRecursiveLock()
            let recorded = RecordedStates()
            let unsubscribe = sut.onSessionReplayNetworkCaptureStateChanged { state in
                customLock.withLock {
                    recorded.append(state)
                    _ = sut.sessionReplayNetworkCaptureState()
                    _ = sut.isSessionReplayActive()
                }
            }
            defer { unsubscribe() }

            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                for iteration in 0 ..< 40 {
                    customLock.withLock {
                        if iteration.isMultiple(of: 2) {
                            sut.stopSessionRecording()
                        } else {
                            sut.startSessionRecording()
                        }
                    }
                }
                group.leave()
            }

            for iteration in 0 ..< 40 {
                if iteration.isMultiple(of: 2) {
                    sut.stopSessionRecording()
                } else {
                    sut.startSessionRecording()
                }
            }

            group.wait()

            let finalState = sut.sessionReplayNetworkCaptureState()
            let states = recorded.all
            #expect(!states.isEmpty)
            #expect(states.last == finalState)
            for index in 1 ..< states.count {
                let previous = states[index - 1]
                let current = states[index]
                #expect(previous != current)
                #expect(previous.lifecycleGeneration <= current.lifecycleGeneration)
                if previous.lifecycleGeneration == current.lifecycleGeneration {
                    #expect(previous.stopGeneration <= current.stopGeneration)
                    if previous.stopGeneration == current.stopGeneration {
                        #expect(previous.replayActivationGeneration <= current.replayActivationGeneration)
                    }
                }
            }
        }

        @Test("optIn pushes replayActive == true without polling sessionReplayNetworkCaptureState")
        func optInPushesActiveStateWithoutPolling() {
            final class RecordedStates: @unchecked Sendable {
                private let lock = NSLock()
                private var items: [PostHogSessionReplayNetworkCaptureState] = []

                func append(_ state: PostHogSessionReplayNetworkCaptureState) {
                    lock.withLock { items.append(state) }
                }

                var all: [PostHogSessionReplayNetworkCaptureState] {
                    lock.withLock { items }
                }
            }

            // Covers installIntegrations() path (config.sessionReplay == true).
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true
            )
            defer { sut.close() }

            sut.optOut()
            let recorded = RecordedStates()
            let unsubscribe = sut.onSessionReplayNetworkCaptureStateChanged { state in
                recorded.append(state)
            }
            defer { unsubscribe() }

            sut.optIn()

            #expect(recorded.all.last?.optedOut == false)
            #expect(recorded.all.last?.replayActive == true)
            #expect(recorded.all.contains { $0.replayActive })

            // Covers installReplayIntegration() path (config.sessionReplay == false, started explicitly).
            let manualSut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: false
            )
            defer { manualSut.close() }

            manualSut.startSessionRecording()
            manualSut.optOut()
            let manualRecorded = RecordedStates()
            let manualUnsubscribe = manualSut.onSessionReplayNetworkCaptureStateChanged { state in
                manualRecorded.append(state)
            }
            defer { manualUnsubscribe() }

            manualSut.optIn()

            #expect(manualRecorded.all.last?.optedOut == false)
            #expect(manualRecorded.all.last?.replayActive == true)
            #expect(manualRecorded.all.contains { $0.replayActive })
        }

        @Test("Fresh setup pushes replayActive == true without polling sessionReplayNetworkCaptureState")
        func setupPushesActiveStateWithoutPolling() {
            final class RecordedStates: @unchecked Sendable {
                private let lock = NSLock()
                private var items: [PostHogSessionReplayNetworkCaptureState] = []

                func append(_ state: PostHogSessionReplayNetworkCaptureState) {
                    lock.withLock { items.append(state) }
                }

                func clear() {
                    lock.withLock { items.removeAll() }
                }

                var all: [PostHogSessionReplayNetworkCaptureState] {
                    lock.withLock { items }
                }
            }

            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true
            )
            defer { sut.close() }

            let savedConfig = sut.config
            let recorded = RecordedStates()
            let unsubscribe = sut.onSessionReplayNetworkCaptureStateChanged { state in
                recorded.append(state)
            }
            defer { unsubscribe() }

            sut.close()
            recorded.clear()

            sut.setup(savedConfig)

            #expect(recorded.all.last?.optedOut == false)
            #expect(recorded.all.last?.replayActive == true)
            #expect(recorded.all.contains { $0.replayActive })
        }

        @Test("endSession pushes replayActive == false and startSession pushes replayActive == true without polling")
        func endSessionAndStartSessionPushStateAndBlockStaleWrapperRecord() async {
            final class RecordedStates: @unchecked Sendable {
                private let lock = NSLock()
                private var items: [PostHogSessionReplayNetworkCaptureState] = []

                func append(_ state: PostHogSessionReplayNetworkCaptureState) {
                    lock.withLock { items.append(state) }
                }

                func clear() {
                    lock.withLock { items.removeAll() }
                }

                var all: [PostHogSessionReplayNetworkCaptureState] {
                    lock.withLock { items }
                }
            }

            let snapshots = ReplaySnapshots()
            let sut = makeNetworkLifecycleSdk(
                cachedRemoteConfig: fullRemoteConfig(),
                sessionReplay: true,
                snapshots: snapshots
            )
            defer { sut.close() }

            let initial = sut.sessionReplayNetworkCaptureState()
            #expect(initial.replayActive == true)

            let recorded = RecordedStates()
            let unsubscribe = sut.onSessionReplayNetworkCaptureStateChanged { state in
                recorded.append(state)
            }
            defer { unsubscribe() }

            sut.endSession()
            let afterEnd = recorded.all.last
            #expect(afterEnd?.replayActive == false)
            #expect(afterEnd?.stopGeneration == initial.stopGeneration + 1)

            recorded.clear()
            sut.startSession()
            let afterStart = recorded.all.last
            #expect(afterStart?.replayActive == true)
            #expect(afterStart?.replayActivationGeneration == initial.replayActivationGeneration + 1)

            let accepted = sut.captureWrapperReplayNetworkRecord(
                sampleWrapperRequestItem(),
                timestamp: Date(),
                sessionId: nil,
                startMirrorState: .active,
                startReplayActivationGeneration: initial.replayActivationGeneration,
                startStopGeneration: initial.stopGeneration,
                startLifecycleGeneration: initial.lifecycleGeneration,
                startHeadersDisableGeneration: initial.headersDisableGeneration,
                startBodyDisableGeneration: initial.bodyDisableGeneration
            )
            #expect(accepted == false)

            await drainReplayQueue()
            #expect(capturedNetworkRequests(from: snapshots).isEmpty)

            // Regression: startSession() into a sampled-out session must not transiently push replayActive == true.
            recorded.clear()
            sut.endSession()
            #expect(recorded.all.last?.replayActive == false)

            recorded.clear()
            sut.config.sessionReplayConfig.sampleRate = 0
            sut.startSession()
            #expect(recorded.all.allSatisfy { !$0.replayActive })
            #expect(sut.sessionReplayNetworkCaptureState().replayActive == false)
        }

        @Test("Network replay capture ignores PostHog ingestion requests", arguments: [
            IgnoredNetworkRequestCase(
                name: "ignores snapshot ingestion on the configured host",
                requestURL: "https://us.i.posthog.com/s/?ip=1",
                apiHost: "https://us.i.posthog.com",
                snapshotEndpoint: "/s/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "ignores capture V1 ingestion on the configured host",
                requestURL: "https://us.i.posthog.com/i/v1/analytics/events",
                apiHost: "https://us.i.posthog.com",
                snapshotEndpoint: "/s/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "ignores batch ingestion on the configured host",
                requestURL: "https://us.i.posthog.com/batch",
                apiHost: "https://us.i.posthog.com",
                snapshotEndpoint: "/s/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "ignores replay ingestion behind a reverse proxy path",
                requestURL: "https://app.posthog.com/ingest/s/?ip=1",
                apiHost: "https://app.posthog.com/ingest",
                snapshotEndpoint: "/s/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "ignores capture V1 ingestion behind a reverse proxy path",
                requestURL: "https://app.posthog.com/ingest/i/v1/analytics/events",
                apiHost: "https://app.posthog.com/ingest",
                snapshotEndpoint: "/s/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "ignores batch ingestion behind a reverse proxy path",
                requestURL: "https://app.posthog.com/ingest/batch",
                apiHost: "https://app.posthog.com/ingest",
                snapshotEndpoint: "/s/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "ignores a remotely configured snapshot endpoint",
                requestURL: "https://us.i.posthog.com/newS/?ip=1",
                apiHost: "https://us.i.posthog.com",
                snapshotEndpoint: "/newS/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "ignores legacy ingestion paths on the configured host",
                requestURL: "https://us.i.posthog.com/i/v0/e/?ip=1",
                apiHost: "https://us.i.posthog.com",
                snapshotEndpoint: "/s/",
                expected: true
            ),
            IgnoredNetworkRequestCase(
                name: "does not ignore non ingestion paths on the configured host",
                requestURL: "https://us.i.posthog.com/flags?v=2",
                apiHost: "https://us.i.posthog.com",
                snapshotEndpoint: "/s/",
                expected: false
            ),
            IgnoredNetworkRequestCase(
                name: "does not ignore requests outside the reverse proxy base path",
                requestURL: "https://app.posthog.com/ingest-extra/batch",
                apiHost: "https://app.posthog.com/ingest",
                snapshotEndpoint: "/s/",
                expected: false
            ),
            IgnoredNetworkRequestCase(
                name: "does not ignore third party hosts with similar paths",
                requestURL: "https://api.example.com/batch",
                apiHost: "https://us.i.posthog.com",
                snapshotEndpoint: "/s/",
                expected: false
            ),
        ])
        func networkReplayCaptureIgnoresPostHogIngestionRequests(_ testCase: IgnoredNetworkRequestCase) throws {
            let requestURL = try #require(URL(string: testCase.requestURL))
            let apiHost = try #require(URL(string: testCase.apiHost))

            #expect(
                PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                    url: requestURL,
                    apiHost: apiHost,
                    snapshotEndpoint: testCase.snapshotEndpoint
                ) == testCase.expected
            )
        }

        #if !SWIFT_PACKAGE
            @Test("Task resume fallback ignores AVFoundation tasks that throw on currentRequest")
            func taskResumeFallbackIgnoresAVFoundationTasksThatThrowOnCurrentRequest() throws {
                let swizzler = try URLSessionSwizzler.TaskResume.build { request in
                    var modifiedRequest = request
                    modifiedRequest.setValue("1", forHTTPHeaderField: "X-PostHog-Test")
                    return modifiedRequest
                }

                let task = ThrowingAggregateAssetDownloadTask()

                let exception = NSException.catchException {
                    swizzler.modifyTaskRequests(task)
                }

                #expect(exception == nil)
                #expect(task.didAttemptCurrentRequestMutation == false)
            }

            @Test("Task resume fallback ignores generic getter exceptions when probing currentRequest")
            func taskResumeFallbackIgnoresGenericGetterExceptionsWhenProbingCurrentRequest() throws {
                let swizzler = try URLSessionSwizzler.TaskResume.build { request in
                    var modifiedRequest = request
                    modifiedRequest.setValue("1", forHTTPHeaderField: "X-PostHog-Test")
                    return modifiedRequest
                }

                let task = ThrowingCurrentRequestTask()

                let exception = NSException.catchException {
                    swizzler.modifyTaskRequests(task)
                }

                #expect(exception == nil)
                #expect(task.didAttemptCurrentRequestMutation == false)
            }

            @Test("Task resume fallback ignores tasks whose currentRequest is nil")
            func taskResumeFallbackIgnoresTasksWhoseCurrentRequestIsNil() throws {
                let swizzler = try URLSessionSwizzler.TaskResume.build { request in
                    var modifiedRequest = request
                    modifiedRequest.setValue("1", forHTTPHeaderField: "X-PostHog-Test")
                    return modifiedRequest
                }

                let task = NilCurrentRequestTask()

                let exception = NSException.catchException {
                    swizzler.modifyTaskRequests(task)
                }

                #expect(exception == nil)
                #expect(task.currentRequest == nil)
                #expect(task.didAttemptCurrentRequestMutation == false)
            }

            @Test("Task resume fallback still rewrites standard request-backed tasks")
            func taskResumeFallbackStillRewritesStandardRequestBackedTasks() throws {
                let swizzler = try URLSessionSwizzler.TaskResume.build { request in
                    var modifiedRequest = request
                    modifiedRequest.setValue("1", forHTTPHeaderField: "X-PostHog-Test")
                    return modifiedRequest
                }

                let url = try #require(URL(string: "https://example.com"))
                let task = MutableCurrentRequestTask(request: URLRequest(url: url))

                swizzler.modifyTaskRequests(task)

                #expect(task.currentRequest?.value(forHTTPHeaderField: "X-PostHog-Test") == "1")
            }

            @Test("Task resume fallback ignores setter exceptions when mutating currentRequest")
            func taskResumeFallbackIgnoresSetterExceptionsWhenMutatingCurrentRequest() throws {
                let swizzler = try URLSessionSwizzler.TaskResume.build { request in
                    var modifiedRequest = request
                    modifiedRequest.setValue("1", forHTTPHeaderField: "X-PostHog-Test")
                    return modifiedRequest
                }

                let url = try #require(URL(string: "https://example.com"))
                let task = ThrowingCurrentRequestSetterTask(request: URLRequest(url: url))

                let exception = NSException.catchException {
                    swizzler.modifyTaskRequests(task)
                }

                #expect(exception == nil)
                #expect(task.currentRequest?.value(forHTTPHeaderField: "X-PostHog-Test") == nil)
            }
        #endif
    }

    #if !SWIFT_PACKAGE
        @objc(TestAVAggregateAssetDownloadTaskNoChildTask)
        private final class ThrowingAggregateAssetDownloadTask: URLSessionTask, @unchecked Sendable {
            private(set) var didAttemptCurrentRequestMutation = false

            override var currentRequest: URLRequest? {
                NSException(
                    name: NSExceptionName("UnsupportedCurrentRequest"),
                    reason: "AVAggregateAssetDownloadTask does not support currentRequest",
                    userInfo: nil
                ).raise()
                return nil
            }

            override func setValue(_ value: Any?, forKey key: String) {
                if key == "currentRequest" {
                    didAttemptCurrentRequestMutation = true
                }

                super.setValue(value, forKey: key)
            }
        }

        private final class ThrowingCurrentRequestTask: URLSessionTask, @unchecked Sendable {
            private(set) var didAttemptCurrentRequestMutation = false

            override var currentRequest: URLRequest? {
                NSException(
                    name: NSExceptionName("UnsupportedCurrentRequest"),
                    reason: "Task does not support currentRequest",
                    userInfo: nil
                ).raise()
                return nil
            }

            override func setValue(_ value: Any?, forKey key: String) {
                if key == "currentRequest" {
                    didAttemptCurrentRequestMutation = true
                }

                super.setValue(value, forKey: key)
            }
        }

        private final class NilCurrentRequestTask: URLSessionTask, @unchecked Sendable {
            private(set) var didAttemptCurrentRequestMutation = false

            override var currentRequest: URLRequest? {
                nil
            }

            override func setValue(_ value: Any?, forKey key: String) {
                if key == "currentRequest" {
                    didAttemptCurrentRequestMutation = true
                }

                super.setValue(value, forKey: key)
            }
        }

        private final class MutableCurrentRequestTask: URLSessionTask, @unchecked Sendable {
            private var storedCurrentRequest: NSURLRequest?

            init(request: URLRequest) {
                storedCurrentRequest = request as NSURLRequest
                super.init()
            }

            override var currentRequest: URLRequest? {
                storedCurrentRequest as URLRequest?
            }

            @objc(setCurrentRequest:)
            func setCurrentRequest(_ request: NSURLRequest) {
                storedCurrentRequest = request
            }
        }

        private final class ThrowingCurrentRequestSetterTask: URLSessionTask, @unchecked Sendable {
            private let storedCurrentRequest: NSURLRequest

            init(request: URLRequest) {
                storedCurrentRequest = request as NSURLRequest
                super.init()
            }

            override var currentRequest: URLRequest? {
                storedCurrentRequest as URLRequest
            }

            override func setValue(_ value: Any?, forKey key: String) {
                if key == "currentRequest" {
                    NSException(
                        name: NSExceptionName("UnsupportedCurrentRequestMutation"),
                        reason: "Task does not support mutating currentRequest",
                        userInfo: nil
                    ).raise()
                }

                super.setValue(value, forKey: key)
            }
        }
    #endif
#endif
