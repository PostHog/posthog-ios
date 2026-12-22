#if os(iOS)
    import Foundation

    #if !SWIFT_PACKAGE || SessionReplay
        private final class URLSessionExtensionMaskFailureLogger {
            private let lock = NSLock()
            private var hasLogged = false

            func logOnce(_ exception: NSException) {
                let shouldLog = lock.withLock {
                    guard !hasLogged else { return false }
                    hasLogged = true
                    return true
                }
                if shouldLog {
                    hedgeLog("[Session Replay] maskCapturedNetworkRequest failed (\(exception.name.rawValue)); dropping network record.")
                }
            }
        }

        private let urlSessionExtensionMaskFailureLogger = URLSessionExtensionMaskFailureLogger()
    #endif

    /// Convenience URLSession APIs that capture session replay network telemetry for manual requests.
    public extension URLSession {
        private func getMonotonicTimeInMilliseconds() -> UInt64 {
            // Get the raw mach time
            let machTime = mach_absolute_time()

            // Get timebase info to convert to nanoseconds
            var timebaseInfo = mach_timebase_info_data_t()
            mach_timebase_info(&timebaseInfo)

            // Convert mach time to nanoseconds
            let nanoTime = machTime * UInt64(timebaseInfo.numer) / UInt64(timebaseInfo.denom)

            // Convert nanoseconds to milliseconds
            return nanoTime / 1_000_000
        }

        private func executeRequest<Result>(
            request: URLRequest? = nil,
            uploadBodyData: Data? = nil,
            isFileUpload: Bool = false,
            isDownload: Bool = false,
            action: () async throws -> (Result, URLResponse),
            postHog: PostHogSDK?
        ) async throws -> (Result, URLResponse) {
            #if !SWIFT_PACKAGE || SessionReplay
                let instance = postHog ?? PostHogSDK.shared
                let timestamp = Date()
                let startMillis = getMonotonicTimeInMilliseconds()
                let startedEligible = instance.isSetUp && !instance.isOptOut()
                let startEpoch = instance.replayQueue?.bufferEpoch
                let sessionId = startedEligible ? instance.sessionManager.getSessionId(at: timestamp) : nil
                let initialPayloadCapture = Self.resolvedPayloadCapture(
                    instance: instance,
                    startedEligible: startedEligible
                )
                let rawRequestHeaders = (initialPayloadCapture?.recordHeaders ?? false)
                    ? request?.allHTTPHeaderFields
                    : nil
                let uploadBody: URLSessionUploadBodySource
                if isFileUpload {
                    uploadBody = .uncapturable
                } else if let uploadBodyData {
                    uploadBody = .data(uploadBodyData)
                } else {
                    uploadBody = .none
                }
                let requestBodyInput = URLSessionInterceptor.prepareRequestBodyInput(
                    request: request,
                    uploadBody: uploadBody,
                    url: request?.url,
                    captureBodies: initialPayloadCapture?.recordBody ?? false
                )
                let requestBodyLength = uploadBodyData?.count ?? request?.httpBody?.count ?? 0

                do {
                    let (result, response) = try await action()
                    let endMillis = getMonotonicTimeInMilliseconds()
                    captureData(
                        request: request,
                        rawRequestHeaders: rawRequestHeaders,
                        requestBodyInput: requestBodyInput,
                        requestBodyLength: requestBodyLength,
                        response: response,
                        responseData: isDownload ? nil : (result as? Data),
                        isDownload: isDownload,
                        error: nil,
                        sessionId: sessionId,
                        startedEligible: startedEligible,
                        startEpoch: startEpoch,
                        timestamp: timestamp,
                        start: startMillis,
                        end: endMillis,
                        postHog: instance
                    )
                    return (result, response)
                } catch {
                    let endMillis = getMonotonicTimeInMilliseconds()
                    captureData(
                        request: request,
                        rawRequestHeaders: rawRequestHeaders,
                        requestBodyInput: requestBodyInput,
                        requestBodyLength: requestBodyLength,
                        response: nil,
                        responseData: nil,
                        isDownload: isDownload,
                        error: error,
                        sessionId: sessionId,
                        startedEligible: startedEligible,
                        startEpoch: startEpoch,
                        timestamp: timestamp,
                        start: startMillis,
                        end: endMillis,
                        postHog: instance
                    )
                    throw error
                }
            #else
                return try await action()
            #endif
        }

        /// Performs `data(for:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - request: Request to execute.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.data(for:)`.
        func postHogData(for request: URLRequest, postHog: PostHogSDK? = nil) async throws -> (Data, URLResponse) {
            try await executeRequest(request: request, action: { try await data(for: request) }, postHog: postHog)
        }

        /// Performs `data(from:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - url: URL to request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.data(from:)`.
        func postHogData(from url: URL, postHog: PostHogSDK? = nil) async throws -> (Data, URLResponse) {
            try await executeRequest(request: URLRequest(url: url), action: { try await data(from: url) }, postHog: postHog)
        }

        /// Performs `upload(for:fromFile:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - request: Upload request to execute.
        ///   - fileURL: File URL to upload.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.upload(for:fromFile:)`.
        func postHogUpload(
            for request: URLRequest,
            fromFile fileURL: URL,
            postHog: PostHogSDK? = nil
        ) async throws -> (Data, URLResponse) {
            try await executeRequest(
                request: request,
                isFileUpload: true,
                action: { try await upload(for: request, fromFile: fileURL) },
                postHog: postHog
            )
        }

        /// Performs `upload(for:from:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - request: Upload request to execute.
        ///   - bodyData: Request body data to upload.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.upload(for:from:)`.
        func postHogUpload(
            for request: URLRequest,
            from bodyData: Data,
            postHog: PostHogSDK? = nil
        ) async throws -> (Data, URLResponse) {
            try await executeRequest(
                request: request,
                uploadBodyData: bodyData,
                action: { try await upload(for: request, from: bodyData) },
                postHog: postHog
            )
        }

        /// Performs `data(for:delegate:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - request: Request to execute.
        ///   - delegate: Task delegate for the request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.data(for:delegate:)`.
        func postHogData(
            for request: URLRequest,
            delegate: (any URLSessionTaskDelegate)? = nil,
            postHog: PostHogSDK? = nil
        ) async throws -> (Data, URLResponse) {
            try await executeRequest(request: request, action: { try await data(for: request, delegate: delegate) }, postHog: postHog)
        }

        /// Performs `data(from:delegate:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - url: URL to request.
        ///   - delegate: Task delegate for the request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.data(from:delegate:)`.
        func postHogData(
            from url: URL,
            delegate: (any URLSessionTaskDelegate)? = nil,
            postHog: PostHogSDK? = nil
        ) async throws -> (Data, URLResponse) {
            try await executeRequest(
                request: URLRequest(url: url),
                action: { try await data(from: url, delegate: delegate) },
                postHog: postHog
            )
        }

        /// Performs `upload(for:fromFile:delegate:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - request: Upload request to execute.
        ///   - fileURL: File URL to upload.
        ///   - delegate: Task delegate for the request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.upload(for:fromFile:delegate:)`.
        func postHogUpload(
            for request: URLRequest,
            fromFile fileURL: URL,
            delegate: (any URLSessionTaskDelegate)? = nil,
            postHog: PostHogSDK? = nil
        ) async throws -> (Data, URLResponse) {
            try await executeRequest(
                request: request,
                isFileUpload: true,
                action: { try await upload(for: request, fromFile: fileURL, delegate: delegate) },
                postHog: postHog
            )
        }

        /// Performs `upload(for:from:delegate:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - request: Upload request to execute.
        ///   - bodyData: Request body data to upload.
        ///   - delegate: Task delegate for the request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The data and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.upload(for:from:delegate:)`.
        func postHogUpload(
            for request: URLRequest,
            from bodyData: Data,
            delegate: (any URLSessionTaskDelegate)? = nil,
            postHog: PostHogSDK? = nil
        ) async throws -> (Data, URLResponse) {
            try await executeRequest(
                request: request,
                uploadBodyData: bodyData,
                action: { try await upload(for: request, from: bodyData, delegate: delegate) },
                postHog: postHog
            )
        }

        /// Performs `download(for:delegate:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - request: Download request to execute.
        ///   - delegate: Task delegate for the request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The downloaded file URL and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.download(for:delegate:)`.
        func postHogDownload(
            for request: URLRequest,
            delegate: (any URLSessionTaskDelegate)? = nil,
            postHog: PostHogSDK? = nil
        ) async throws -> (URL, URLResponse) {
            try await executeRequest(
                request: request,
                isDownload: true,
                action: { try await download(for: request, delegate: delegate) },
                postHog: postHog
            )
        }

        /// Performs `download(from:delegate:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - url: URL to download.
        ///   - delegate: Task delegate for the request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The downloaded file URL and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.download(from:delegate:)`.
        func postHogDownload(
            from url: URL,
            delegate: (any URLSessionTaskDelegate)? = nil,
            postHog: PostHogSDK? = nil
        ) async throws -> (URL, URLResponse) {
            try await executeRequest(
                request: URLRequest(url: url),
                isDownload: true,
                action: { try await download(from: url, delegate: delegate) },
                postHog: postHog
            )
        }

        /// Performs `download(resumeFrom:delegate:)` and captures network telemetry for session replay.
        ///
        /// - Parameters:
        ///   - resumeData: Resume data from a previously cancelled download.
        ///   - delegate: Task delegate for the request.
        ///   - postHog: SDK instance used to read the session ID and emit telemetry.
        ///     Pass an initialized instance; `nil` performs the request without capturing replay telemetry.
        /// - Returns: The downloaded file URL and URL response returned by `URLSession`.
        /// - Throws: Any error thrown by `URLSession.download(resumeFrom:delegate:)`.
        func postHogDownload(
            resumeFrom resumeData: Data,
            delegate: (any URLSessionTaskDelegate)? = nil,
            postHog: PostHogSDK? = nil
        ) async throws -> (URL, URLResponse) {
            try await executeRequest(
                isDownload: true,
                action: { try await download(resumeFrom: resumeData, delegate: delegate) },
                postHog: postHog
            )
        }

        // MARK: Private methods

        #if !SWIFT_PACKAGE || SessionReplay
            private static func resolvedPayloadCapture(
                instance: PostHogSDK,
                startedEligible: Bool
            ) -> PostHogRemoteNetworkPayloadCapture? {
                guard startedEligible,
                      instance.isSetUp,
                      !instance.isOptOut(),
                      instance.config.sessionReplayConfig.captureNetworkTelemetry,
                      instance.isSessionReplayNetworkTimingEnabledRemotely(),
                      instance.isSessionReplayActive()
                else {
                    return nil
                }

                let config = instance.config.sessionReplayConfig
                let remote = PostHogRemoteNetworkPayloadCapture.parse(from: instance.remoteConfig?.getRemoteConfig())
                return PostHogRemoteNetworkPayloadCapture.resolve(
                    local: (headers: config.captureNetworkHeaders, bodies: config.captureNetworkBodies),
                    remote: remote
                )
            }

            // swiftlint:disable:next function_parameter_count
            private func captureData(
                request: URLRequest?,
                rawRequestHeaders: [AnyHashable: Any]?,
                requestBodyInput: PostHogNetworkBodyInput,
                requestBodyLength: Int,
                response: URLResponse?,
                responseData: Data?,
                isDownload: Bool,
                error: Error?,
                sessionId: String?,
                startedEligible: Bool,
                startEpoch: Int?,
                timestamp: Date,
                start: UInt64,
                end: UInt64,
                postHog instance: PostHogSDK
            ) {
                guard startedEligible,
                      let sessionId,
                      instance.isSetUp,
                      !instance.isOptOut(),
                      instance.replayQueue?.bufferEpoch == startEpoch
                else {
                    return
                }

                guard instance.config.sessionReplayConfig.captureNetworkTelemetry,
                      PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: instance.remoteConfig?.getRemoteConfig()),
                      instance.isSessionReplayActive()
                else {
                    return
                }

                let effectiveURL = request?.url ?? response?.url
                guard !PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                    url: effectiveURL,
                    apiHost: instance.config.host,
                    snapshotEndpoint: instance.config.snapshotEndpoint
                ) else {
                    return
                }

                let remote = PostHogRemoteNetworkPayloadCapture.parse(from: instance.remoteConfig?.getRemoteConfig())
                let payloadCapture = PostHogRemoteNetworkPayloadCapture.resolve(
                    local: (
                        headers: instance.config.sessionReplayConfig.captureNetworkHeaders,
                        bodies: instance.config.sessionReplayConfig.captureNetworkBodies
                    ),
                    remote: remote
                )

                let preparedResponse = URLSessionInterceptor.prepareResponseBodyInput(
                    data: responseData,
                    url: effectiveURL,
                    response: response,
                    error: error,
                    isDownloadTask: isDownload,
                    captureBodies: payloadCapture.recordBody
                )
                let maskCallback = instance.config.sessionReplayConfig.maskCapturedNetworkRequest
                let duration = end >= start ? Int64(end - start) : 0
                let httpMethod = request?.httpMethod ?? "GET"
                let urlString = effectiveURL?.absoluteString ?? ""

                PostHogReplayIntegration.dispatchQueue.async {
                    var sample = NetworkSample(
                        sessionId: sessionId,
                        timeOrigin: timestamp,
                        url: urlString
                    )
                    sample.httpMethod = httpMethod
                    sample.initiatorType = "fetch"
                    sample.duration = duration

                    // The UI treats transferSize 0 as coming from cache; omit it on errors.
                    if error == nil {
                        let transferSize = Int64(requestBodyLength) + max(0, response?.expectedContentLength ?? 0)
                        if transferSize > 0 {
                            sample.decodedBodySize = transferSize
                        }
                    }

                    if let urlResponse = response as? HTTPURLResponse {
                        sample.responseStatus = urlResponse.statusCode
                    }

                    guard let cleanedSample = PostHogNetworkPayloadCleaner.apply(
                        to: sample,
                        requestURL: effectiveURL,
                        rawRequestHeaders: rawRequestHeaders,
                        requestBodyInput: requestBodyInput,
                        response: response,
                        responseBodyInput: preparedResponse.input,
                        sawResponseBodyBytes: preparedResponse.sawBytes,
                        error: error,
                        captureHeaders: payloadCapture.recordHeaders,
                        captureBodies: payloadCapture.recordBody,
                        maskCallback: maskCallback,
                        onMaskException: { exception in
                            urlSessionExtensionMaskFailureLogger.logOnce(exception)
                        }
                    ) else {
                        return
                    }

                    let payloadData: [String: Any] = ["requests": [cleanedSample.toDict()]]
                    let pluginData: [String: Any] = ["plugin": "rrweb/network@1", "payload": payloadData]
                    let recordingData: [String: Any] = ["type": 6, "data": pluginData, "timestamp": timestamp.toMillis()]

                    instance.captureReplayEvents([recordingData], sessionId: sessionId, date: timestamp)
                }
            }
        #endif
    }
#endif
