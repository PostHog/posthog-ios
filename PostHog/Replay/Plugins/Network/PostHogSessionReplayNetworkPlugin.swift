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
        private weak var _postHog: PostHogSDK?
        private var _isActive = false
        private let maskLogLock = NSLock()
        private var hasLoggedMaskFailure = false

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
            maskLogLock.withLock { hasLoggedMaskFailure = false }

            let interceptor = URLSessionInterceptor(
                shouldCapture: shouldCaptureNetworkSample,
                shouldCaptureHeaders: shouldCaptureNetworkHeaders,
                shouldCaptureBodies: shouldCaptureNetworkBodies,
                shouldCaptureRequest: { [weak self] request in
                    self?.shouldCaptureNetworkRequest(request) ?? false
                },
                getMaskCallback: { [weak self] in
                    self?.postHog?.config.sessionReplayConfig.maskCapturedNetworkRequest
                },
                onMaskException: { [weak self] exception in
                    self?.logMaskFailureOnce(exception)
                },
                onCapture: handleNetworkSample,
                getSessionId: { [weak self] date in
                    self?.postHog?.sessionManager.getSessionId(at: date)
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
                    }
                )
                stateLock.withLock {
                    registrationId = id
                    _interceptor = interceptor
                    _isActive = true
                }
                hedgeLog("[Session Replay] Network telemetry plugin started")
            } catch {
                hedgeLog("[Session Replay] Failed to initialize network telemetry: \(error)")
            }
        }

        func stop() {
            let (id, interceptor) = stateLock.withLock { () -> (UUID?, URLSessionInterceptor?) in
                let currentId = registrationId
                let currentInterceptor = _interceptor
                registrationId = nil
                _interceptor = nil
                _postHog = nil
                _isActive = false
                return (currentId, currentInterceptor)
            }
            if let id {
                URLSessionInstrumentation.shared.unregister(id)
            }
            interceptor?.stop()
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
                if let interceptor = stateLock.withLock({ _interceptor }) {
                    await interceptor.drainForTesting()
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

            // When capturePerformance is a boolean, use it directly
            if let isEnabled = capturePerformanceValue as? Bool {
                return isEnabled
            }
            // When enabled, capturePerformance is an object, check network_timing key
            if let perfConfig = capturePerformanceValue as? [String: Any],
               let networkTiming = perfConfig["network_timing"] as? Bool
            {
                return networkTiming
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
            url.scheme?.lowercased() == apiHost.scheme?.lowercased()
                && url.host?.lowercased() == apiHost.host?.lowercased()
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

        private func shouldCaptureNetworkSample() -> Bool {
            guard let postHog else { return false }
            return isActive
                && postHog.config.sessionReplayConfig.captureNetworkTelemetry
                && Self.isEnabledRemotely(remoteConfig: postHog.remoteConfig?.getRemoteConfig())
                && postHog.isSessionReplayActive()
                && !postHog.isOptOut()
        }

        private func resolvedPayloadCapture() -> PostHogRemoteNetworkPayloadCapture? {
            guard let postHog, shouldCaptureNetworkSample() else { return nil }
            let config = postHog.config.sessionReplayConfig
            let remote = PostHogRemoteNetworkPayloadCapture.parse(from: postHog.remoteConfig?.getRemoteConfig())
            return PostHogRemoteNetworkPayloadCapture.resolve(
                local: (headers: config.captureNetworkHeaders, bodies: config.captureNetworkBodies),
                remote: remote
            )
        }

        private func shouldCaptureNetworkHeaders() -> Bool {
            resolvedPayloadCapture()?.recordHeaders ?? false
        }

        private func shouldCaptureNetworkBodies() -> Bool {
            resolvedPayloadCapture()?.recordBody ?? false
        }

        private func logMaskFailureOnce(_ exception: NSException) {
            let shouldLog = maskLogLock.withLock {
                guard !hasLoggedMaskFailure else { return false }
                hasLoggedMaskFailure = true
                return true
            }
            if shouldLog {
                hedgeLog("[Session Replay] maskCapturedNetworkRequest failed (\(exception.name.rawValue)); dropping network record.")
            }
        }

        private func shouldCaptureNetworkRequest(_ request: URLRequest) -> Bool {
            guard let postHog else { return false }

            return !Self.shouldIgnoreNetworkRequest(
                url: request.url,
                apiHost: postHog.config.host,
                snapshotEndpoint: postHog.config.snapshotEndpoint
            )
        }

        private func handleNetworkSample(sample: NetworkSample) {
            guard let postHog else { return }

            let timestamp = sample.timeOrigin

            let payloadData: [String: Any] = ["requests": [sample.toDict()]]
            let pluginData: [String: Any] = ["plugin": "rrweb/network@1", "payload": payloadData]
            let record: [String: Any] = ["type": 6, "data": pluginData, "timestamp": timestamp.toMillis()]

            postHog.captureReplayEvents([record], sessionId: sample.sessionId, date: timestamp)
        }
    }
#endif
