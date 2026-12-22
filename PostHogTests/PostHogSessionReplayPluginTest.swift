#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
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
