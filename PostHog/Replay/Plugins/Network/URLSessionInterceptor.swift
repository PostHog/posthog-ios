/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)

    import Foundation

    class URLSessionInterceptor {
        private final class TrackedSample {
            var sample: NetworkSample
            let startState: PostHogSessionReplayNetworkCaptureState
            let requestURL: URL?
            let rawRequestHeaders: [AnyHashable: Any]?
            let requestBodyInput: PostHogNetworkBodyInput
            let requestBodyLength: Int64?
            let hasCompletionHandler: Bool
            var expectsDelegateCompletion: Bool
            let isDownloadTask: Bool
            var observedResponse: URLResponse?
            var responseBodyBuffer: Data?
            var responseBodyDeniedHost = false
            var responseBodyDeclaredTooLarge = false
            var responseBodyOverflowed = false
            var responseBodyCaptureDisabled = false
            var sawResponseBodyBytes = false

            init(
                sample: NetworkSample,
                startState: PostHogSessionReplayNetworkCaptureState,
                requestURL: URL?,
                rawRequestHeaders: [AnyHashable: Any]?,
                requestBodyInput: PostHogNetworkBodyInput,
                requestBodyLength: Int64?,
                hasCompletionHandler: Bool,
                expectsDelegateCompletion: Bool,
                isDownloadTask: Bool
            ) {
                self.sample = sample
                self.startState = startState
                self.requestURL = requestURL
                self.rawRequestHeaders = rawRequestHeaders
                self.requestBodyInput = requestBodyInput
                self.requestBodyLength = requestBodyLength
                self.hasCompletionHandler = hasCompletionHandler
                self.expectsDelegateCompletion = expectsDelegateCompletion
                self.isDownloadTask = isDownloadTask
            }
        }

        private let tasksLock = NSLock()
        private let getStartState: () -> PostHogSessionReplayNetworkCaptureState?
        private let getCurrentState: () -> PostHogSessionReplayNetworkCaptureState?
        private let shouldCaptureHeaders: (PostHogSessionReplayNetworkCaptureState) -> Bool
        private let shouldCaptureBodies: (PostHogSessionReplayNetworkCaptureState) -> Bool
        private let shouldCaptureRequest: (URLRequest) -> Bool
        private let enqueuePostCopy: (PostHogPendingNetworkRecord) -> Void
        private let getSessionId: (Date) -> String?

        /// An internal queue for synchronising the access to `samplesByTask`.
        private let queue = DispatchQueue(label: "com.posthog.URLSessionInterceptor", target: .global(qos: .utility))
        private var samplesByTask: [URLSessionTask: TrackedSample] = [:]
        private var generation: UInt64 = 0

        init(
            getStartState: @escaping () -> PostHogSessionReplayNetworkCaptureState?,
            getCurrentState: @escaping () -> PostHogSessionReplayNetworkCaptureState?,
            shouldCaptureHeaders: @escaping (PostHogSessionReplayNetworkCaptureState) -> Bool,
            shouldCaptureBodies: @escaping (PostHogSessionReplayNetworkCaptureState) -> Bool,
            shouldCaptureRequest: @escaping (URLRequest) -> Bool,
            enqueuePostCopy: @escaping (PostHogPendingNetworkRecord) -> Void,
            getSessionId: @escaping (Date) -> String?
        ) {
            self.getStartState = getStartState
            self.getCurrentState = getCurrentState
            self.shouldCaptureHeaders = shouldCaptureHeaders
            self.shouldCaptureBodies = shouldCaptureBodies
            self.shouldCaptureRequest = shouldCaptureRequest
            self.enqueuePostCopy = enqueuePostCopy
            self.getSessionId = getSessionId
        }

        // MARK: - Body Input & Size Helpers

        static func knownRequestBodySize(request: URLRequest?, uploadBody: URLSessionUploadBodySource) -> Int64? {
            let declaredLength = PostHogNetworkPayloadCleaner.declaredContentLength(from: request?.allHTTPHeaderFields)
            switch uploadBody {
            case let .data(data):
                return Int64(data.count)
            case .uncapturable:
                return (declaredLength ?? -1) >= 0 ? declaredLength : nil
            case .none:
                if request?.httpBodyStream != nil {
                    return (declaredLength ?? -1) >= 0 ? declaredLength : nil
                }
                if let httpBody = request?.httpBody {
                    return Int64(httpBody.count)
                }
                if let declaredLength, declaredLength >= 0 {
                    return declaredLength
                }
                return 0
            }
        }

        static func computeTransferSize(
            requestBodyLength: Int64?,
            httpMethod: String?,
            response: URLResponse?,
            error: Error?
        ) -> Int64? {
            guard error == nil, let response, let reqSize = requestBodyLength, reqSize >= 0 else {
                return nil
            }
            let resSize: Int64?
            if httpMethod?.uppercased() == "HEAD" {
                resSize = 0
            } else if let httpResponse = response as? HTTPURLResponse,
                      PostHogNetworkPayloadCleaner.isResponseStatusBodyless(httpResponse.statusCode)
            {
                resSize = 0
            } else if response.expectedContentLength >= 0 {
                resSize = response.expectedContentLength
            } else {
                resSize = nil
            }
            guard let resSize else {
                return nil
            }
            let (total, overflow) = reqSize.addingReportingOverflow(resSize)
            return (!overflow && total > 0) ? total : nil
        }

        static func prepareRequestBodyInput(
            request: URLRequest?,
            uploadBody: URLSessionUploadBodySource,
            url: URL?,
            captureBodies: Bool
        ) -> PostHogNetworkBodyInput {
            guard captureBodies else {
                return .none
            }

            guard let data = extractRequestBodyData(request: request, uploadBody: uploadBody) else {
                return (uploadBody == .uncapturable || request?.httpBodyStream != nil) ? .uncapturable : .none
            }

            let rawHeaders = request?.allHTTPHeaderFields
            let declaredLength = PostHogNetworkPayloadCleaner.declaredContentLength(from: rawHeaders)
            if declaredLength == 0 || data.isEmpty && (declaredLength ?? 0) <= 0 {
                return .none
            }
            if isRequestBodyIneligible(rawHeaders: rawHeaders) {
                return .none
            }
            if PostHogNetworkPayloadCleaner.deniedHostMarker(for: url) != nil {
                return .deniedHost
            }
            let maxBytes = PostHogNetworkPayloadCleaner.maxBodySizeBytes
            if (declaredLength ?? 0) > Int64(maxBytes) {
                return .declaredTooLarge
            }
            guard !data.isEmpty else {
                return .none
            }
            return data.count > maxBytes ? .streamedTooLarge : .data(data)
        }

        private static func extractRequestBodyData(request: URLRequest?, uploadBody: URLSessionUploadBodySource) -> Data? {
            switch uploadBody {
            case .uncapturable:
                return nil
            case let .data(uploadData):
                return uploadData
            case .none:
                return request?.httpBodyStream != nil ? nil : (request?.httpBody ?? Data())
            }
        }

        private static func isRequestBodyIneligible(rawHeaders: [AnyHashable: Any]?) -> Bool {
            PostHogNetworkPayloadCleaner.isBinaryContentType(PostHogNetworkPayloadCleaner.contentType(from: rawHeaders))
                || PostHogNetworkPayloadCleaner.hasNonIdentityContentEncoding(rawHeaders)
        }

        // swiftlint:disable:next function_parameter_count
        static func prepareResponseBodyInput(
            data: Data?,
            url: URL?,
            httpMethod: String?,
            response: URLResponse?,
            error: Error?,
            isDownloadTask: Bool,
            captureBodies: Bool
        ) -> (input: PostHogNetworkBodyInput, sawBytes: Bool) {
            guard captureBodies, !isDownloadTask, let httpResponse = response as? HTTPURLResponse else {
                return (.none, false)
            }
            if httpMethod?.uppercased() == "HEAD"
                || PostHogNetworkPayloadCleaner.isResponseStatusBodyless(httpResponse.statusCode)
            {
                return (.none, false)
            }

            let rawHeaders = httpResponse.allHeaderFields
            let declaredLength = PostHogNetworkPayloadCleaner.declaredContentLength(from: rawHeaders)
            if declaredLength == 0 {
                return (.none, false)
            }

            let contentType = PostHogNetworkPayloadCleaner.contentType(from: rawHeaders)
            if PostHogNetworkPayloadCleaner.isBinaryContentType(contentType)
                || PostHogNetworkPayloadCleaner.isEventStreamContentType(contentType)
            {
                return (.none, false)
            }

            let hasBytes = data != nil && data?.isEmpty == false
            if error == nil && (declaredLength ?? 0) <= 0 && !hasBytes {
                return (.none, false)
            }

            if PostHogNetworkPayloadCleaner.deniedHostMarker(for: url ?? httpResponse.url) != nil {
                return (.deniedHost, hasBytes)
            }

            let maxBytes = Int64(PostHogNetworkPayloadCleaner.maxBodySizeBytes)
            if (declaredLength ?? -1) > maxBytes
                || (declaredLength == nil && httpResponse.expectedContentLength > maxBytes)
            {
                return (.declaredTooLarge, hasBytes)
            }

            if error != nil {
                return (.none, false)
            }

            guard let data, !data.isEmpty else {
                return (.none, false)
            }
            if Int64(data.count) > maxBytes {
                return (.streamedTooLarge, true)
            }
            return (.data(data), true)
        }

        // MARK: - Interception Flow

        /// Notifies the `URLSessionTask` creation.
        /// This method should be called as soon as the task was created.
        func taskCreated(
            task: URLSessionTask,
            session: URLSession? = nil,
            uploadBody: URLSessionUploadBodySource = .none,
            hasCompletionHandler: Bool = false,
            isDownloadTask: Bool = false
        ) {
            guard !(task is URLSessionWebSocketTask) else {
                return
            }

            guard let startState = getStartState() else {
                return
            }

            guard let request = task.originalRequest, shouldCaptureRequest(request) else {
                return
            }

            guard let url = request.url else {
                return
            }

            let date = now()

            guard let sessionId = getSessionId(date) else {
                return
            }

            let expectedGeneration = tasksLock.withLock { generation }
            let captureHeadersAtStart = startState.replayActive && shouldCaptureHeaders(startState)
            let captureBodiesAtStart = startState.replayActive && shouldCaptureBodies(startState)
            let rawRequestHeaders = captureHeadersAtStart ? request.allHTTPHeaderFields : nil
            let requestBodyLength = Self.knownRequestBodySize(request: request, uploadBody: uploadBody)
            let expectsDelegateCompletion = !hasCompletionHandler && (session?.delegate is PostHogURLSessionDelegate)
            let requestBodyInput = Self.prepareRequestBodyInput(
                request: request,
                uploadBody: uploadBody,
                url: url,
                captureBodies: captureBodiesAtStart
            )

            queue.async { [weak self] in
                guard let self else { return }

                self.finishAll()

                let sample = NetworkSample(
                    sessionId: sessionId,
                    timeOrigin: date,
                    url: url.absoluteString
                )
                let tracked = TrackedSample(
                    sample: sample,
                    startState: startState,
                    requestURL: url,
                    rawRequestHeaders: rawRequestHeaders,
                    requestBodyInput: requestBodyInput,
                    requestBodyLength: requestBodyLength,
                    hasCompletionHandler: hasCompletionHandler,
                    expectsDelegateCompletion: expectsDelegateCompletion,
                    isDownloadTask: isDownloadTask
                )

                self.tasksLock.withLock {
                    guard self.generation == expectedGeneration else { return }
                    self.samplesByTask[task] = tracked
                }
            }
        }

        /// Notifies completion of a completion-handler `URLSessionTask`.
        func taskCompleted(
            task: URLSessionTask,
            responseData: Data?,
            error: Error?,
            isDownloadTask: Bool
        ) {
            let completionDate = now()

            guard let currentState = getCurrentState(),
                  currentState.remoteNetworkTimingEnabled,
                  currentState.replayActive,
                  !currentState.explicitlyStopped
            else {
                tasksLock.withLock {
                    if let removed = samplesByTask.removeValue(forKey: task) {
                        removed.responseBodyBuffer = nil
                    }
                }
                return
            }

            let startedInactive = tasksLock.withLock {
                samplesByTask[task].map { !$0.startState.replayActive } ?? false
            }
            let effectiveURL = task.originalRequest?.url ?? task.response?.url
            let preparedResponse = Self.prepareResponseBodyInput(
                data: responseData,
                url: effectiveURL,
                httpMethod: task.originalRequest?.httpMethod,
                response: task.response,
                error: error,
                isDownloadTask: isDownloadTask,
                captureBodies: !startedInactive && shouldCaptureBodies(currentState)
            )

            queue.async { [weak self] in
                guard let self else { return }

                let tracked = self.tasksLock.withLock {
                    self.samplesByTask.removeValue(forKey: task)
                }

                if let tracked {
                    let responseInput = tracked.startState.replayActive ? preparedResponse.input : .none
                    let sawBytes = tracked.startState.replayActive ? preparedResponse.sawBytes : false
                    self.finalize(
                        task: task,
                        tracked: tracked,
                        completionDate: completionDate,
                        responseBodyInput: responseInput,
                        sawResponseBodyBytes: sawBytes,
                        error: error
                    )
                }

                self.finishAll()
            }
        }

        /// Appends a response chunk forwarded from a `URLSessionDataDelegate`.
        func didReceive(data: Data, for task: URLSessionTask) {
            guard !data.isEmpty else {
                return
            }

            guard let currentState = getCurrentState(),
                  currentState.remoteNetworkTimingEnabled,
                  !currentState.explicitlyStopped
            else {
                handleReplayStopped()
                return
            }

            let currentResponse = task.response
            guard currentState.replayActive else {
                queue.async { [weak self] in
                    self?.handleInactiveDelegateChunk(response: currentResponse, for: task)
                }
                return
            }

            guard shouldCaptureBodies(currentState) else {
                queue.async { [weak self] in
                    self?.disableResponseBodyBuffering(response: currentResponse, for: task)
                }
                return
            }

            let httpResponse = currentResponse as? HTTPURLResponse
            let rawHeaders = httpResponse?.allHeaderFields
            let declaredLength = PostHogNetworkPayloadCleaner.declaredContentLength(from: rawHeaders)
            let contentType = PostHogNetworkPayloadCleaner.contentType(from: rawHeaders)
            let isIneligible = task.originalRequest?.httpMethod?.uppercased() == "HEAD"
                || (httpResponse.map { PostHogNetworkPayloadCleaner.isResponseStatusBodyless($0.statusCode) } ?? false)
                || declaredLength == 0
                || PostHogNetworkPayloadCleaner.isBinaryContentType(contentType)
                || PostHogNetworkPayloadCleaner.isEventStreamContentType(contentType)
            if isIneligible {
                queue.async { [weak self] in
                    self?.recordDelegateResponseMetadata(currentResponse, for: task)
                }
                return
            }

            let effectiveURL = task.originalRequest?.url ?? currentResponse?.url
            let isDeniedHost = PostHogNetworkPayloadCleaner.deniedHostMarker(for: effectiveURL) != nil
            let maxBytes = Int64(PostHogNetworkPayloadCleaner.maxBodySizeBytes)
            let expectedLength = httpResponse?.expectedContentLength ?? -1
            let declaredTooLarge = !isDeniedHost
                && ((declaredLength ?? -1) > maxBytes || (declaredLength == nil && expectedLength > maxBytes))
            let streamedTooLarge = !isDeniedHost && !declaredTooLarge && Int64(data.count) > maxBytes
            let chunk: Data? = (isDeniedHost || declaredTooLarge || streamedTooLarge) ? nil : data

            queue.async { [weak self] in
                self?.appendResponseBodyChunk(
                    chunk,
                    response: currentResponse,
                    state: currentState,
                    deniedHost: isDeniedHost,
                    declaredTooLarge: declaredTooLarge,
                    streamedTooLarge: streamedTooLarge,
                    for: task
                )
            }
        }

        /// Finalizes a delegate-based `URLSessionTask` when `urlSession(_:task:didCompleteWithError:)` runs.
        func didComplete(task: URLSessionTask, error: Error?) {
            let completionDate = now()

            queue.async { [weak self] in
                guard let self else { return }

                let tracked: TrackedSample? = self.tasksLock.withLock {
                    guard let existing = self.samplesByTask[task], !existing.hasCompletionHandler else {
                        return nil
                    }
                    return self.samplesByTask.removeValue(forKey: task)
                }

                guard let tracked else {
                    return
                }

                let bufferedData = tracked.responseBodyBuffer
                let deniedHost = tracked.responseBodyDeniedHost
                let declaredTooLarge = tracked.responseBodyDeclaredTooLarge
                let overflowed = tracked.responseBodyOverflowed
                let captureDisabledMidStream = tracked.responseBodyCaptureDisabled
                let sawBytes = tracked.sawResponseBodyBytes
                tracked.responseBodyBuffer = nil

                guard let currentState = self.getCurrentState(),
                      currentState.remoteNetworkTimingEnabled,
                      currentState.replayActive,
                      !currentState.explicitlyStopped,
                      Self.isGenerationValid(start: tracked.startState, current: currentState)
                else {
                    return
                }

                let resolvedResponse = Self.resolveDelegateResponseBodyInput(
                    task: task,
                    tracked: tracked,
                    bufferedData: bufferedData,
                    deniedHost: deniedHost,
                    declaredTooLarge: declaredTooLarge,
                    overflowed: overflowed,
                    captureDisabledMidStream: captureDisabledMidStream,
                    sawBytes: sawBytes,
                    canCaptureBodies: self.shouldCaptureBodies(currentState),
                    error: error
                )

                self.finalize(
                    task: task,
                    tracked: tracked,
                    completionDate: completionDate,
                    responseBodyInput: resolvedResponse.input,
                    sawResponseBodyBytes: resolvedResponse.sawBytes,
                    error: error
                )

                self.finishAll()
            }
        }

        // MARK: - Private

        // swiftlint:disable:next function_parameter_count
        private static func resolveDelegateResponseBodyInput(
            task: URLSessionTask,
            tracked: TrackedSample,
            bufferedData: Data?,
            deniedHost: Bool,
            declaredTooLarge: Bool,
            overflowed: Bool,
            captureDisabledMidStream: Bool,
            sawBytes: Bool,
            canCaptureBodies: Bool,
            error: Error?
        ) -> (input: PostHogNetworkBodyInput, sawBytes: Bool) {
            guard tracked.startState.replayActive,
                  !tracked.isDownloadTask,
                  !captureDisabledMidStream,
                  canCaptureBodies
            else {
                return (.none, false)
            }
            if deniedHost {
                return (.deniedHost, sawBytes)
            }
            if declaredTooLarge {
                return (.declaredTooLarge, sawBytes)
            }
            if error != nil {
                return (.none, false)
            }
            if overflowed {
                return (.streamedTooLarge, true)
            }
            if let bufferedData, !bufferedData.isEmpty {
                return (.data(bufferedData), true)
            }
            if !sawBytes {
                let effectiveURL = tracked.requestURL ?? task.originalRequest?.url ?? task.response?.url ?? tracked.observedResponse?.url
                return prepareResponseBodyInput(
                    data: nil,
                    url: effectiveURL,
                    httpMethod: task.originalRequest?.httpMethod,
                    response: task.response ?? tracked.observedResponse,
                    error: error,
                    isDownloadTask: tracked.isDownloadTask,
                    captureBodies: true
                )
            }
            return (.none, sawBytes)
        }

        private static func isGenerationValid(
            start: PostHogSessionReplayNetworkCaptureState,
            current: PostHogSessionReplayNetworkCaptureState
        ) -> Bool {
            current.lifecycleGeneration == start.lifecycleGeneration
                && current.stopGeneration == start.stopGeneration
                && (!start.replayActive || current.replayActivationGeneration == start.replayActivationGeneration)
        }

        private func handleInactiveDelegateChunk(response: URLResponse?, for task: URLSessionTask) {
            tasksLock.withLock {
                guard let tracked = samplesByTask[task], !tracked.hasCompletionHandler else {
                    return
                }
                if tracked.startState.replayActive {
                    tracked.responseBodyBuffer = nil
                    samplesByTask.removeValue(forKey: task)
                    return
                }
                tracked.expectsDelegateCompletion = true
                if tracked.observedResponse == nil {
                    tracked.observedResponse = response
                }
            }
        }

        private func disableResponseBodyBuffering(response: URLResponse?, for task: URLSessionTask) {
            tasksLock.withLock {
                guard let tracked = samplesByTask[task], !tracked.hasCompletionHandler else {
                    return
                }
                tracked.expectsDelegateCompletion = true
                if tracked.observedResponse == nil {
                    tracked.observedResponse = response
                }
                guard !tracked.isDownloadTask else {
                    return
                }
                tracked.responseBodyBuffer = nil
                tracked.responseBodyDeniedHost = false
                tracked.responseBodyDeclaredTooLarge = false
                tracked.responseBodyOverflowed = false
                tracked.responseBodyCaptureDisabled = true
            }
        }

        private func recordDelegateResponseMetadata(_ response: URLResponse?, for task: URLSessionTask) {
            tasksLock.withLock {
                guard let tracked = samplesByTask[task], !tracked.hasCompletionHandler else {
                    return
                }
                tracked.expectsDelegateCompletion = true
                if tracked.observedResponse == nil {
                    tracked.observedResponse = response
                }
            }
        }

        // swiftlint:disable:next function_parameter_count
        private func appendResponseBodyChunk(
            _ chunk: Data?,
            response: URLResponse?,
            state: PostHogSessionReplayNetworkCaptureState,
            deniedHost: Bool,
            declaredTooLarge: Bool,
            streamedTooLarge: Bool,
            for task: URLSessionTask
        ) {
            tasksLock.withLock {
                guard let tracked = samplesByTask[task], !tracked.hasCompletionHandler else {
                    return
                }
                guard Self.isGenerationValid(start: tracked.startState, current: state) else {
                    tracked.responseBodyBuffer = nil
                    samplesByTask.removeValue(forKey: task)
                    return
                }
                tracked.expectsDelegateCompletion = true
                if tracked.observedResponse == nil {
                    tracked.observedResponse = response
                }
                guard tracked.startState.replayActive,
                      !tracked.isDownloadTask,
                      !tracked.responseBodyCaptureDisabled
                else {
                    return
                }

                tracked.sawResponseBodyBytes = true
                Self.recordChunkOnTracked(
                    tracked,
                    chunk: chunk,
                    deniedHost: deniedHost,
                    declaredTooLarge: declaredTooLarge,
                    streamedTooLarge: streamedTooLarge
                )
            }
        }

        private static func recordChunkOnTracked(
            _ tracked: TrackedSample,
            chunk: Data?,
            deniedHost: Bool,
            declaredTooLarge: Bool,
            streamedTooLarge: Bool
        ) {
            if deniedHost {
                tracked.responseBodyBuffer = nil
                tracked.responseBodyDeniedHost = true
                return
            }
            if tracked.responseBodyDeniedHost {
                return
            }
            if declaredTooLarge {
                tracked.responseBodyBuffer = nil
                tracked.responseBodyDeclaredTooLarge = true
                return
            }
            if tracked.responseBodyDeclaredTooLarge || tracked.responseBodyOverflowed {
                return
            }
            if streamedTooLarge {
                tracked.responseBodyBuffer = nil
                tracked.responseBodyOverflowed = true
                return
            }
            guard let chunk else { return }
            let existingCount = tracked.responseBodyBuffer?.count ?? 0
            if existingCount + chunk.count > PostHogNetworkPayloadCleaner.maxBodySizeBytes {
                tracked.responseBodyBuffer = nil
                tracked.responseBodyOverflowed = true
                return
            }
            if tracked.responseBodyBuffer == nil {
                tracked.responseBodyBuffer = Data()
            }
            tracked.responseBodyBuffer?.append(chunk)
        }

        // swiftlint:disable:next function_parameter_count
        private func finalize(
            task: URLSessionTask,
            tracked: TrackedSample,
            completionDate: Date?,
            responseBodyInput: PostHogNetworkBodyInput,
            sawResponseBodyBytes: Bool,
            error: Error?
        ) {
            guard let currentState = getCurrentState(),
                  currentState.remoteNetworkTimingEnabled,
                  currentState.replayActive,
                  !currentState.explicitlyStopped,
                  Self.isGenerationValid(start: tracked.startState, current: currentState),
                  let request = task.originalRequest
            else {
                return
            }

            var sample = tracked.sample
            let effectiveResponse = task.response ?? tracked.observedResponse
            let responseStatusCode = urlResponseStatusCode(response: effectiveResponse)
            if responseStatusCode != -1 {
                sample.responseStatus = responseStatusCode
            }

            sample.httpMethod = request.httpMethod
            sample.initiatorType = "fetch"
            // Instrumented requests without a completion handler or delegate callback omit duration.
            if let completionDate {
                sample.duration = max(0, completionDate.toMillis() - sample.timeOrigin.toMillis())
            }

            sample.decodedBodySize = Self.computeTransferSize(
                requestBodyLength: tracked.requestBodyLength,
                httpMethod: request.httpMethod,
                response: effectiveResponse,
                error: error
            )

            let effectiveURL = tracked.requestURL ?? request.url ?? effectiveResponse?.url
            enqueuePostCopy(
                PostHogPendingNetworkRecord(
                    sample: sample,
                    startState: tracked.startState,
                    requestURL: effectiveURL,
                    rawRequestHeaders: tracked.rawRequestHeaders,
                    requestBodyInput: tracked.requestBodyInput,
                    response: effectiveResponse,
                    responseBodyInput: responseBodyInput,
                    sawResponseBodyBytes: sawResponseBodyBytes,
                    error: error
                )
            )
        }

        private func urlResponseStatusCode(response: URLResponse?) -> Int {
            if let urlResponse = response as? HTTPURLResponse {
                return urlResponse.statusCode
            }
            return -1
        }

        private func finishAll() {
            let completedTasks: [(URLSessionTask, TrackedSample)] = tasksLock.withLock {
                let matches = samplesByTask.filter {
                    !$0.value.hasCompletionHandler
                        && !$0.value.expectsDelegateCompletion
                        && $0.key.state == .completed
                }
                for task in matches.keys {
                    samplesByTask.removeValue(forKey: task)
                }
                return Array(matches)
            }

            for (task, tracked) in completedTasks {
                tracked.responseBodyBuffer = nil
                finalize(
                    task: task,
                    tracked: tracked,
                    completionDate: nil,
                    responseBodyInput: .none,
                    sawResponseBodyBytes: false,
                    error: nil
                )
            }
        }

        func handleReplayStopped() {
            tasksLock.withLock {
                generation &+= 1
                for tracked in samplesByTask.values {
                    tracked.responseBodyBuffer = nil
                }
                samplesByTask.removeAll()
            }
        }

        func stop() {
            handleReplayStopped()
        }

        #if TESTING
            func drainForTesting() async {
                await withCheckedContinuation { continuation in
                    queue.async { continuation.resume() }
                }
            }
        #endif
    }
#endif
