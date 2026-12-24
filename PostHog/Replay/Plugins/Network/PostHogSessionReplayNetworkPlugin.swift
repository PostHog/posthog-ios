//
//  PostHogSessionReplayNetworkPlugin.swift
//  PostHog
//
//  Created by Ioannis Josephides on 28/05/2025.
//

#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation

    /// Session replay plugin that captures network requests using URLSession swizzling.
    final class PostHogSessionReplayNetworkPlugin: PostHogSessionReplayPlugin {
        private let stateLock = NSLock()
        private var _interceptor: URLSessionInterceptor?
        private var registrationId: UUID?
        private var stopSubscriptionToken: UUID?
        private weak var _postHog: PostHogSDK?
        private var _isActive = false

        private var postHog: PostHogSDK? {
            get { stateLock.withLock { _postHog } }
            set { stateLock.withLock { _postHog = newValue } }
        }

        private var isActive: Bool {
            get { stateLock.withLock { _isActive } }
            set { stateLock.withLock { _isActive = newValue } }
        }

        required init() { /**/ }

        func start(postHog: PostHogSDK) {
            self.postHog = postHog

            let interceptor = URLSessionInterceptor(
                getStartState: { [weak self] in self?.captureStartState() },
                getCurrentState: { [weak self] in self?.currentCaptureState() },
                shouldCaptureHeaders: { [weak self] state in
                    self?.shouldCaptureNetworkHeaders(state: state) ?? false
                },
                shouldCaptureBodies: { [weak self] state in
                    self?.shouldCaptureNetworkBodies(state: state) ?? false
                },
                shouldCaptureRequest: { [weak self] request in
                    self?.shouldCaptureNetworkRequest(request) ?? false
                },
                enqueuePostCopy: { [weak self] record in
                    self?.postHog?.enqueueNetworkPostCopyRecord(record)
                },
                getSessionId: { [weak self] date in
                    self?.postHog?.sessionManager.getSessionId(at: date)
                },
                forwardsDelegateCallbacks: { [weak self] delegate in
                    guard let postHog = self?.postHog,
                          let phDelegate = delegate as? PostHogURLSessionDelegate
                    else {
                        return false
                    }
                    return phDelegate.targets(postHog)
                }
            )

            do {
                let id = try URLSessionInstrumentation.shared.register(
                    taskCreatedWithContext: { [weak interceptor] task, session, uploadBody, hasCompletionHandler, isDownloadTask in
                        interceptor?.taskCreated(
                            task: task,
                            session: session,
                            uploadBody: uploadBody,
                            hasCompletionHandler: hasCompletionHandler,
                            isDownloadTask: isDownloadTask
                        )
                    },
                    taskCompletedWithData: { [weak interceptor] task, data, error, isDownloadTask in
                        interceptor?.taskCompleted(
                            task: task,
                            responseData: data,
                            error: error,
                            isDownloadTask: isDownloadTask
                        )
                    },
                    taskDataReceived: { [weak interceptor] task, data in
                        interceptor?.didReceive(data: data, for: task)
                    },
                    taskDelegateCompleted: { [weak interceptor] task, error in
                        interceptor?.didComplete(task: task, error: error)
                    },
                    onTaskResumed: { [weak interceptor] task in
                        interceptor?.taskResumed(task: task)
                    }
                )
                let stopToken = postHog.subscribeToReplayNetworkStops { [weak interceptor] in
                    interceptor?.handleReplayStopped()
                }
                stateLock.withLock {
                    registrationId = id
                    stopSubscriptionToken = stopToken
                    _interceptor = interceptor
                    _isActive = true
                }
                hedgeLog("[Session Replay] Network telemetry plugin started")
            } catch {
                hedgeLog("[Session Replay] Failed to initialize network telemetry: \(error)")
            }
        }

        func stop() {
            struct StoppedState {
                let id: UUID?
                let stopToken: UUID?
                let postHog: PostHogSDK?
                let interceptor: URLSessionInterceptor?
            }

            let stopped = stateLock.withLock { () -> StoppedState in
                let current = StoppedState(
                    id: registrationId,
                    stopToken: stopSubscriptionToken,
                    postHog: _postHog,
                    interceptor: _interceptor
                )
                registrationId = nil
                stopSubscriptionToken = nil
                _interceptor = nil
                _postHog = nil
                _isActive = false
                return current
            }
            if let stopToken = stopped.stopToken, let currentPostHog = stopped.postHog {
                currentPostHog.unsubscribeFromReplayNetworkStops(stopToken)
            }
            if let id = stopped.id {
                URLSessionInstrumentation.shared.unregister(id)
            }
            stopped.interceptor?.stop()
            hedgeLog("[Session Replay] Network telemetry plugin stopped")
        }

        func didReceive(data: Data, for task: URLSessionTask) {
            stateLock.withLock { _interceptor }?.didReceive(data: data, for: task)
        }

        func didComplete(task: URLSessionTask, error: Error?) {
            stateLock.withLock { _interceptor }?.didComplete(task: task, error: error)
        }

        #if TESTING
            func drainForTesting() async {
                let (interceptor, currentPostHog) = stateLock.withLock { (_interceptor, _postHog) }
                if let interceptor {
                    await interceptor.drainForTesting()
                }
                if let currentPostHog {
                    await currentPostHog.drainNetworkPostCopyQueueForTesting()
                }
            }
        #endif

        func resume() {
            guard !isActive else { return }
            isActive = true
            hedgeLog("[Session Replay] Network telemetry plugin resumed")
        }

        func pause() {
            guard isActive else { return }
            isActive = false
            hedgeLog("[Session Replay] Network telemetry plugin paused")
        }

        // see: https://github.com/PostHog/posthog-js/blob/c81ee34096a780b13e97a862197d4a6fdedb749a/packages/browser/src/extensions/replay/external/lazy-loaded-session-recorder.ts#L470-L492
        static func isEnabledRemotely(remoteConfig: [String: Any]?) -> Bool {
            guard let capturePerformanceValue = remoteConfig?["capturePerformance"] else {
                // No remote config means disabled
                return false
            }

            // Short-circuit when capturePerformance is JSON true
            if PostHogRemoteNetworkPayloadCapture.isTrue(capturePerformanceValue) {
                return true
            }
            // When enabled, capturePerformance is an object, check network_timing key
            if let perfConfig = capturePerformanceValue as? [String: Any] {
                return PostHogRemoteNetworkPayloadCapture.isTrue(perfConfig["network_timing"])
            }
            // fallback to disabled
            return false
        }

        /// Mirrors the browser SDK's replay network capture filtering by ignoring
        /// PostHog's own ingestion requests relative to the configured API host.
        static func shouldIgnoreNetworkRequest(url: URL?, apiHost: URL, snapshotEndpoint: String) -> Bool {
            guard let url, matchesAPIHost(url, apiHost: apiHost) else {
                return false
            }

            let path = strippingAPIHostPathPrefix(from: url.path, apiHostPath: apiHost.path)
            // The SDK no longer sends to /batch, but React Native apps record replay through
            // this plugin while their JS SDK still posts there.
            let ignoredPaths = [snapshotEndpoint, "/batch", "/e/", "/i/"]

            return ignoredPaths.contains { ignoredPath in
                pathMatches(path, ignoredPath: ignoredPath)
            }
        }

        private static func matchesAPIHost(_ url: URL, apiHost: URL) -> Bool {
            guard let urlHost = PostHogNetworkPayloadCleaner.normalizeHostname(url.host),
                  let apiHostName = PostHogNetworkPayloadCleaner.normalizeHostname(apiHost.host)
            else {
                return false
            }
            return url.scheme?.lowercased() == apiHost.scheme?.lowercased()
                && urlHost == apiHostName
                && effectivePort(for: url) == effectivePort(for: apiHost)
        }

        private static func effectivePort(for url: URL) -> Int? {
            if let port = url.port {
                return port
            }

            switch url.scheme?.lowercased() {
            case "http":
                return 80
            case "https":
                return 443
            default:
                return nil
            }
        }

        private static func strippingAPIHostPathPrefix(from path: String, apiHostPath: String) -> String {
            let normalizedAPIHostPath = normalizedAPIHostPathPrefix(apiHostPath)

            guard !normalizedAPIHostPath.isEmpty,
                  path == normalizedAPIHostPath || path.hasPrefix("\(normalizedAPIHostPath)/")
            else {
                return path
            }

            let strippedPath = String(path.dropFirst(normalizedAPIHostPath.count))
            if strippedPath.isEmpty {
                return "/"
            }

            return strippedPath.hasPrefix("/") ? strippedPath : "/\(strippedPath)"
        }

        private static func normalizedAPIHostPathPrefix(_ path: String) -> String {
            guard !path.isEmpty, path != "/" else {
                return ""
            }

            return path.hasSuffix("/") ? String(path.dropLast()) : path
        }

        private static func pathMatches(_ path: String, ignoredPath: String) -> Bool {
            let normalizedIgnoredPath = normalizedIgnoredPathPrefix(ignoredPath)
            guard !normalizedIgnoredPath.isEmpty else {
                return false
            }

            if normalizedIgnoredPath.hasSuffix("/") {
                let exactPath = String(normalizedIgnoredPath.dropLast())
                return path == exactPath || path.hasPrefix(normalizedIgnoredPath)
            }

            return path == normalizedIgnoredPath || path.hasPrefix("\(normalizedIgnoredPath)/")
        }

        private static func normalizedIgnoredPathPrefix(_ path: String) -> String {
            let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPath.isEmpty else {
                return ""
            }

            return trimmedPath.hasPrefix("/") ? trimmedPath : "/\(trimmedPath)"
        }

        private func captureStartState() -> PostHogSessionReplayNetworkCaptureState? {
            guard isActive,
                  let state = currentCaptureState(),
                  state.remoteNetworkTimingEnabled,
                  !state.explicitlyStopped
            else {
                return nil
            }
            return state
        }

        private func currentCaptureState() -> PostHogSessionReplayNetworkCaptureState? {
            let (currentPostHog, isStarted) = stateLock.withLock { (_postHog, _interceptor != nil) }
            guard let currentPostHog,
                  isStarted,
                  currentPostHog.isSetUp,
                  !currentPostHog.isOptOut(),
                  currentPostHog.config.sessionReplayConfig.captureNetworkTelemetry
            else {
                return nil
            }
            return currentPostHog.sessionReplayNetworkCaptureState()
        }

        private func resolvedPayloadCapture(
            state: PostHogSessionReplayNetworkCaptureState
        ) -> PostHogRemoteNetworkPayloadCapture? {
            guard let postHog else { return nil }
            let config = postHog.config.sessionReplayConfig
            return PostHogRemoteNetworkPayloadCapture.resolve(
                local: (headers: config.captureNetworkHeaders, bodies: config.captureNetworkBodies),
                remote: PostHogRemoteNetworkPayloadCapture(
                    recordHeaders: state.remoteRecordHeaders,
                    recordBody: state.remoteRecordBody
                )
            )
        }

        private func shouldCaptureNetworkHeaders(state: PostHogSessionReplayNetworkCaptureState) -> Bool {
            resolvedPayloadCapture(state: state)?.recordHeaders ?? false
        }

        private func shouldCaptureNetworkBodies(state: PostHogSessionReplayNetworkCaptureState) -> Bool {
            resolvedPayloadCapture(state: state)?.recordBody ?? false
        }

        private func shouldCaptureNetworkRequest(_ request: URLRequest) -> Bool {
            guard let postHog,
                  PostHogNetworkPayloadCleaner.isSupportedHTTPURL(request.url),
                  !PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(request)
            else {
                return false
            }

            return !Self.shouldIgnoreNetworkRequest(
                url: request.url,
                apiHost: postHog.config.host,
                snapshotEndpoint: postHog.config.snapshotEndpoint
            )
        }
    }
#endif
