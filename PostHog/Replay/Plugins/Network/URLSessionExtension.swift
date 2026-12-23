#if os(iOS)
    import Foundation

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
                if let request,
                   !PostHogNetworkPayloadCleaner.isSupportedHTTPURL(request.url)
                   || PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(request)
                {
                    return try await action()
                }

                let instance = postHog ?? PostHogSDK.shared
                let timestamp = Date()
                let startMillis = getMonotonicTimeInMilliseconds()
                let startState = instance.sessionReplayNetworkCaptureState()
                let startedTimingEligible = instance.isSetUp
                    && !instance.isOptOut()
                    && instance.config.sessionReplayConfig.captureNetworkTelemetry
                    && !startState.explicitlyStopped
                let sessionId = startedTimingEligible ? instance.sessionManager.getSessionId(at: timestamp) : nil
                let canCapturePayloadsAtStart = startedTimingEligible
                    && startState.remoteNetworkTimingEnabled
                    && startState.replayActive
                let rawRequestHeaders = (canCapturePayloadsAtStart
                    && instance.config.sessionReplayConfig.captureNetworkHeaders
                    && startState.remoteRecordHeaders)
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
                    captureBodies: canCapturePayloadsAtStart
                        && instance.config.sessionReplayConfig.captureNetworkBodies
                        && startState.remoteRecordBody
                )
                let requestBodyLength = URLSessionInterceptor.knownRequestBodySize(
                    request: request,
                    uploadBody: uploadBody
                )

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
                        startedTimingEligible: startedTimingEligible,
                        startState: startState,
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
                        startedTimingEligible: startedTimingEligible,
                        startState: startState,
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
        ///     Defaults to `PostHogSDK.shared` when `nil`.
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
            // swiftlint:disable:next function_parameter_count
            private func captureData(
                request: URLRequest?,
                rawRequestHeaders: [AnyHashable: Any]?,
                requestBodyInput: PostHogNetworkBodyInput,
                requestBodyLength: Int64?,
                response: URLResponse?,
                responseData: Data?,
                isDownload: Bool,
                error: Error?,
                sessionId: String?,
                startedTimingEligible: Bool,
                startState: PostHogSessionReplayNetworkCaptureState,
                timestamp: Date,
                start: UInt64,
                end: UInt64,
                postHog instance: PostHogSDK
            ) {
                guard startedTimingEligible,
                      let sessionId,
                      instance.isSetUp,
                      !instance.isOptOut(),
                      instance.config.sessionReplayConfig.captureNetworkTelemetry
                else {
                    return
                }

                let endState = instance.sessionReplayNetworkCaptureState()
                let activationMatches = !startState.replayActive || endState.replayActivationGeneration == startState.replayActivationGeneration
                guard endState.remoteNetworkTimingEnabled,
                      endState.replayActive,
                      !endState.explicitlyStopped,
                      endState.lifecycleGeneration == startState.lifecycleGeneration,
                      endState.stopGeneration == startState.stopGeneration,
                      activationMatches
                else {
                    return
                }

                let effectiveURL = request?.url ?? response?.url
                guard PostHogNetworkPayloadCleaner.isSupportedHTTPURL(effectiveURL),
                      !PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(request),
                      !PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                          url: effectiveURL,
                          apiHost: instance.config.host,
                          snapshotEndpoint: instance.config.snapshotEndpoint
                      )
                else {
                    return
                }

                let httpMethod = request?.httpMethod ?? "GET"
                let preparedResponse = URLSessionInterceptor.prepareResponseBodyInput(
                    data: responseData,
                    url: effectiveURL,
                    httpMethod: httpMethod,
                    response: response,
                    error: error,
                    isDownloadTask: isDownload,
                    captureBodies: startState.replayActive
                        && instance.config.sessionReplayConfig.captureNetworkBodies
                        && endState.remoteRecordBody
                )
                let duration = end >= start ? Int64(end - start) : 0
                let urlString = effectiveURL?.absoluteString ?? ""

                var sample = NetworkSample(
                    sessionId: sessionId,
                    timeOrigin: timestamp,
                    url: urlString
                )
                sample.httpMethod = httpMethod
                sample.initiatorType = "fetch"
                sample.duration = duration
                sample.decodedBodySize = URLSessionInterceptor.computeTransferSize(
                    requestBodyLength: requestBodyLength,
                    httpMethod: httpMethod,
                    response: response,
                    error: error
                )

                if let urlResponse = response as? HTTPURLResponse {
                    sample.responseStatus = urlResponse.statusCode
                }

                instance.enqueueNetworkPostCopyRecord(
                    PostHogPendingNetworkRecord(
                        sample: sample,
                        startState: startState,
                        requestURL: effectiveURL,
                        rawRequestHeaders: rawRequestHeaders,
                        requestBodyInput: requestBodyInput,
                        response: response,
                        responseBodyInput: preparedResponse.input,
                        sawResponseBodyBytes: preparedResponse.sawBytes,
                        error: error
                    )
                )
            }
        #endif
    }
#endif
