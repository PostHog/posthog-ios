#if os(iOS)
    import Foundation

    #if !SWIFT_PACKAGE || SessionReplay
        private struct ManualCaptureStartContext {
            let request: URLRequest?
            let rawRequestHeaders: [AnyHashable: Any]?
            let requestContentType: String?
            let requestBodyInput: PostHogNetworkBodyInput
            let requestBodyLength: Int64?
            let isDownload: Bool
            let sessionId: String?
            let startedTimingEligible: Bool
            let startState: PostHogSessionReplayNetworkCaptureState
            let timestamp: Date
            let start: UInt64
            let postHog: PostHogSDK
        }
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
            uploadBody: URLSessionUploadBodySource = .none,
            isDownload: Bool = false,
            action: () async throws -> (Result, URLResponse),
            postHog: PostHogSDK?
        ) async throws -> (Result, URLResponse) {
            #if !SWIFT_PACKAGE || SessionReplay
                guard let instance = postHog else {
                    return try await action()
                }
                if let request,
                   !PostHogNetworkPayloadCleaner.isSupportedHTTPURL(request.url)
                   || PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(request)
                   || PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                       url: request.url,
                       apiHost: instance.config.host,
                       snapshotEndpoint: instance.config.snapshotEndpoint
                   )
                {
                    return try await action()
                }

                let timestamp = Date()
                let startMillis = getMonotonicTimeInMilliseconds()
                var startState = instance.sessionReplayNetworkCaptureState()
                let startedTimingEligible = instance.isSetUp
                    && !instance.isOptOut()
                    && !startState.explicitlyStopped
                let sessionId = startedTimingEligible ? instance.sessionManager.getSessionId(at: timestamp) : nil
                if sessionId != nil, !startState.replayActive {
                    startState = instance.sessionReplayNetworkCaptureState()
                }
                let sessionReplayConfig = instance.config.sessionReplayConfig
                let canCapturePayloadsAtStart = startedTimingEligible
                    && sessionReplayConfig.captureNetworkTelemetry
                    && startState.remoteNetworkTimingEnabled
                    && startState.replayActive
                let resolvedStartPayloads = PostHogRemoteNetworkPayloadCapture.resolve(
                    local: (
                        headers: sessionReplayConfig.captureNetworkHeaders,
                        bodies: sessionReplayConfig.captureNetworkBodies
                    ),
                    remote: PostHogRemoteNetworkPayloadCapture(
                        recordHeaders: startState.remoteRecordHeaders,
                        recordBody: startState.remoteRecordBody
                    )
                )
                let rawRequestHeaders = (canCapturePayloadsAtStart && resolvedStartPayloads.recordHeaders)
                    ? request?.allHTTPHeaderFields
                    : nil
                let requestContentType = (canCapturePayloadsAtStart && resolvedStartPayloads.recordBody)
                    ? PostHogNetworkPayloadCleaner.contentType(from: request?.allHTTPHeaderFields)
                    : nil
                let requestBodyInput = URLSessionInterceptor.prepareRequestBodyInput(
                    request: request,
                    uploadBody: uploadBody,
                    url: request?.url,
                    captureBodies: canCapturePayloadsAtStart && resolvedStartPayloads.recordBody
                )
                let requestBodyLength = startedTimingEligible
                    ? URLSessionInterceptor.knownRequestBodySize(request: request, uploadBody: uploadBody)
                    : nil
                let context = ManualCaptureStartContext(
                    request: request,
                    rawRequestHeaders: rawRequestHeaders,
                    requestContentType: requestContentType,
                    requestBodyInput: requestBodyInput,
                    requestBodyLength: requestBodyLength,
                    isDownload: isDownload,
                    sessionId: sessionId,
                    startedTimingEligible: startedTimingEligible,
                    startState: startState,
                    timestamp: timestamp,
                    start: startMillis,
                    postHog: instance
                )

                do {
                    let (result, response) = try await action()
                    captureData(
                        context: context,
                        response: response,
                        responseData: isDownload ? nil : (result as? Data),
                        error: nil,
                        end: getMonotonicTimeInMilliseconds()
                    )
                    return (result, response)
                } catch {
                    captureData(
                        context: context,
                        response: nil,
                        responseData: nil,
                        error: error,
                        end: getMonotonicTimeInMilliseconds()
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
                uploadBody: .uncapturable,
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
                uploadBody: .data(bodyData),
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
                uploadBody: .uncapturable,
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
                uploadBody: .data(bodyData),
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
            private func captureData(
                context: ManualCaptureStartContext,
                response: URLResponse?,
                responseData: Data?,
                error: Error?,
                end: UInt64
            ) {
                let instance = context.postHog
                guard context.startedTimingEligible,
                      let sessionId = context.sessionId,
                      instance.isSetUp,
                      !instance.isOptOut()
                else {
                    return
                }

                let endState = instance.sessionReplayNetworkCaptureState()
                guard endState.replayActive,
                      !endState.explicitlyStopped,
                      endState.matchesGeneration(of: context.startState)
                else {
                    return
                }

                let effectiveURL = context.request?.url ?? response?.url
                guard PostHogNetworkPayloadCleaner.isSupportedHTTPURL(effectiveURL),
                      !PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(context.request),
                      !PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                          url: effectiveURL,
                          apiHost: instance.config.host,
                          snapshotEndpoint: instance.config.snapshotEndpoint
                      )
                else {
                    return
                }

                let sessionReplayConfig = instance.config.sessionReplayConfig
                let resolvedEndPayloads = PostHogRemoteNetworkPayloadCapture.resolve(
                    local: (
                        headers: sessionReplayConfig.captureNetworkHeaders,
                        bodies: sessionReplayConfig.captureNetworkBodies
                    ),
                    remote: PostHogRemoteNetworkPayloadCapture(
                        recordHeaders: endState.remoteRecordHeaders,
                        recordBody: endState.remoteRecordBody
                    )
                )
                let canCaptureHeadersAtEnd = context.startState.replayActive
                    && endState.allowsHeaders(from: context.startState)
                    && sessionReplayConfig.captureNetworkTelemetry
                    && context.startState.remoteNetworkTimingEnabled
                    && endState.remoteNetworkTimingEnabled
                    && resolvedEndPayloads.recordHeaders
                let canCaptureBodiesAtEnd = context.startState.replayActive
                    && endState.allowsBodies(from: context.startState)
                    && sessionReplayConfig.captureNetworkTelemetry
                    && context.startState.remoteNetworkTimingEnabled
                    && endState.remoteNetworkTimingEnabled
                    && resolvedEndPayloads.recordBody
                let httpMethod = context.request?.httpMethod ?? "GET"
                let preparedResponse = URLSessionInterceptor.prepareResponseBodyInput(
                    data: responseData,
                    url: effectiveURL,
                    httpMethod: httpMethod,
                    response: response,
                    error: error,
                    isDownloadTask: context.isDownload,
                    captureBodies: canCaptureBodiesAtEnd
                )
                let duration = end >= context.start ? Int64(end - context.start) : 0
                let urlString = effectiveURL?.absoluteString ?? ""

                var sample = NetworkSample(
                    sessionId: sessionId,
                    timeOrigin: context.timestamp,
                    url: urlString
                )
                sample.httpMethod = httpMethod
                sample.initiatorType = "fetch"
                sample.duration = duration
                sample.decodedBodySize = URLSessionInterceptor.computeTransferSize(
                    requestBodyLength: context.requestBodyLength,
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
                        startState: context.startState,
                        requestURL: effectiveURL,
                        rawRequestHeaders: canCaptureHeadersAtEnd ? context.rawRequestHeaders : nil,
                        requestContentType: canCaptureBodiesAtEnd ? context.requestContentType : nil,
                        requestBodyInput: canCaptureBodiesAtEnd ? context.requestBodyInput : .none,
                        response: response,
                        responseBodyInput: preparedResponse.input,
                        sawResponseBodyBytes: preparedResponse.sawBytes,
                        error: error,
                        requiresTimingGatesForRecord: false
                    )
                )
            }
        #endif
    }
#endif
