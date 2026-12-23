/*
 * Unless explicitly stated otherwise all files in this repository are licensed under the Apache License Version 2.0.
 * This product includes software developed at Datadog (https://www.datadoghq.com/).
 * Copyright 2019-Present Datadog, Inc.
 */

#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)

    import Foundation

    class URLSessionInterceptor {
        private enum DelegateResponseBodyState {
            case buffering(Data?)
            case disabled
            case deniedHost
            case declaredTooLarge
            case overflowed

            mutating func clearBuffer() {
                if case .buffering = self {
                    self = .buffering(nil)
                }
            }

            mutating func recordChunk(
                _ chunk: Data?,
                deniedHost: Bool,
                declaredTooLarge: Bool,
                streamedTooLarge: Bool
            ) {
                switch self {
                case .disabled, .deniedHost:
                    return
                case .declaredTooLarge, .overflowed:
                    if deniedHost {
                        self = .deniedHost
                    }
                case var .buffering(buffer):
                    if deniedHost {
                        self = .deniedHost
                    } else if declaredTooLarge {
                        self = .declaredTooLarge
                    } else if streamedTooLarge {
                        self = .overflowed
                    } else if let chunk {
                        let existingCount = buffer?.count ?? 0
                        if existingCount + chunk.count > PostHogNetworkPayloadCleaner.maxBodySizeBytes {
                            self = .overflowed
                        } else {
                            self = .buffering(nil)
                            if buffer == nil {
                                buffer = chunk
                            } else {
                                buffer?.append(chunk)
                            }
                            self = .buffering(buffer)
                        }
                    }
                }
            }
        }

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
            var responseBodyState: DelegateResponseBodyState = .buffering(nil)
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
            let contentType = PostHogNetworkPayloadCleaner.contentType(from: rawHeaders)
            if PostHogNetworkPayloadCleaner.isExcludedRequestContent(contentType: contentType, rawHeaders: rawHeaders) {
                return .none
            }
            if url?.host.map(PostHogNetworkPayloadCleaner.isHostDenied) == true {
                return .deniedHost
            }
            if PostHogNetworkPayloadCleaner.isRequestBodyTooLarge(declaredLength: declaredLength, input: .none) {
                return .declaredTooLarge
            }
            guard !data.isEmpty else {
                return .none
            }
            return data.count > PostHogNetworkPayloadCleaner.maxBodySizeBytes ? .streamedTooLarge : .data(data)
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

            let rawHeaders = httpResponse.allHeaderFields
            let declaredLength = PostHogNetworkPayloadCleaner.declaredContentLength(from: rawHeaders)
            if PostHogNetworkPayloadCleaner.isBodylessResponse(
                httpMethod: httpMethod,
                statusCode: httpResponse.statusCode,
                declaredLength: declaredLength
            ) {
                return (.none, false)
            }

            let contentType = PostHogNetworkPayloadCleaner.contentType(from: rawHeaders)
            if PostHogNetworkPayloadCleaner.isExcludedResponseContentType(contentType) {
                return (.none, false)
            }

            let hasBytes = data != nil && data?.isEmpty == false
            if PostHogNetworkPayloadCleaner.isEmptyCompletedResponse(
                error: error,
                declaredLength: declaredLength,
                input: .none,
                sawBodyBytes: hasBytes
            ) {
                return (.none, false)
            }

            if (url ?? httpResponse.url)?.host.map(PostHogNetworkPayloadCleaner.isHostDenied) == true {
                return (.deniedHost, hasBytes)
            }

            if PostHogNetworkPayloadCleaner.isResponseBodyTooLarge(
                declaredLength: declaredLength,
                expectedLength: httpResponse.expectedContentLength,
                input: .none
            ) {
                return (.declaredTooLarge, hasBytes)
            }

            if error != nil {
                return (.none, false)
            }

            guard let data, !data.isEmpty else {
                return (.none, false)
            }
            if data.count > PostHogNetworkPayloadCleaner.maxBodySizeBytes {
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
                        removed.responseBodyState.clearBuffer()
                    }
                }
                return
            }

            queue.async { [weak self] in
                guard let self else { return }

                let tracked = self.tasksLock.withLock {
                    self.samplesByTask.removeValue(forKey: task)
                }

                if let tracked {
                    let preparedResponse: (input: PostHogNetworkBodyInput, sawBytes: Bool)
                    if tracked.startState.replayActive {
                        let effectiveURL = task.originalRequest?.url ?? task.response?.url
                        preparedResponse = Self.prepareResponseBodyInput(
                            data: responseData,
                            url: effectiveURL,
                            httpMethod: task.originalRequest?.httpMethod,
                            response: task.response,
                            error: error,
                            isDownloadTask: isDownloadTask,
                            captureBodies: self.shouldCaptureBodies(currentState)
                        )
                    } else {
                        preparedResponse = (.none, false)
                    }
                    self.finalize(
                        task: task,
                        tracked: tracked,
                        completionDate: completionDate,
                        responseBodyInput: preparedResponse.input,
                        sawResponseBodyBytes: preparedResponse.sawBytes,
                        error: error
                    )
                }

                self.finishAll()
            }
        }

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
            let isBodyless = httpResponse.map {
                PostHogNetworkPayloadCleaner.isBodylessResponse(
                    httpMethod: task.originalRequest?.httpMethod,
                    statusCode: $0.statusCode,
                    declaredLength: declaredLength
                )
            } ?? (task.originalRequest?.httpMethod?.uppercased() == "HEAD" || declaredLength == 0)
            if isBodyless || PostHogNetworkPayloadCleaner.isExcludedResponseContentType(contentType) {
                queue.async { [weak self] in
                    self?.recordDelegateResponseMetadata(currentResponse, for: task)
                }
                return
            }

            let effectiveURL = task.originalRequest?.url ?? currentResponse?.url
            let isDeniedHost = effectiveURL?.host.map(PostHogNetworkPayloadCleaner.isHostDenied) == true
            let declaredTooLarge = !isDeniedHost
                && PostHogNetworkPayloadCleaner.isResponseBodyTooLarge(
                    declaredLength: declaredLength,
                    expectedLength: httpResponse?.expectedContentLength ?? -1,
                    input: .none
                )
            let streamedTooLarge = !isDeniedHost && !declaredTooLarge && data.count > PostHogNetworkPayloadCleaner.maxBodySizeBytes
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

                let bodyState = tracked.responseBodyState
                tracked.responseBodyState.clearBuffer()

                guard let currentState = self.getCurrentState(),
                      currentState.remoteNetworkTimingEnabled,
                      currentState.replayActive,
                      !currentState.explicitlyStopped,
                      currentState.matchesGeneration(of: tracked.startState)
                else {
                    return
                }

                let resolvedResponse = Self.resolveDelegateResponseBodyInput(
                    task: task,
                    tracked: tracked,
                    bodyState: bodyState,
                    canCaptureBodies: self.shouldCaptureBodies(currentState),
                    error: error
                )

                self.finalize(
                    task: task,
                    tracked: tracked,
                    completionDate: completionDate,
                    responseBodyInput: resolvedResponse.input,
                    sawResponseBodyBytes: resolvedResponse.sawBytes,
                    error: error,
                    currentState: currentState
                )

                self.finishAll()
            }
        }

        // MARK: - Private

        private static func resolveDelegateResponseBodyInput(
            task: URLSessionTask,
            tracked: TrackedSample,
            bodyState: DelegateResponseBodyState,
            canCaptureBodies: Bool,
            error: Error?
        ) -> (input: PostHogNetworkBodyInput, sawBytes: Bool) {
            guard tracked.startState.replayActive,
                  !tracked.isDownloadTask,
                  canCaptureBodies
            else {
                return (.none, false)
            }
            let sawBytes = tracked.sawResponseBodyBytes
            switch bodyState {
            case .disabled:
                return (.none, false)
            case .deniedHost:
                return (.deniedHost, sawBytes)
            case .declaredTooLarge:
                return (.declaredTooLarge, sawBytes)
            case .overflowed:
                return error != nil ? (.none, false) : (.streamedTooLarge, true)
            case let .buffering(bufferedData):
                if error != nil {
                    return (.none, false)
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
        }

        private func withDelegateTracked(
            for task: URLSessionTask,
            response: URLResponse?,
            shouldEvict: (TrackedSample) -> Bool = { _ in false },
            body: (TrackedSample) -> Void = { _ in }
        ) {
            tasksLock.withLock {
                guard let tracked = samplesByTask[task], !tracked.hasCompletionHandler else {
                    return
                }
                if shouldEvict(tracked) {
                    tracked.responseBodyState.clearBuffer()
                    samplesByTask.removeValue(forKey: task)
                    return
                }
                tracked.expectsDelegateCompletion = true
                if tracked.observedResponse == nil {
                    tracked.observedResponse = response
                }
                body(tracked)
            }
        }

        private func handleInactiveDelegateChunk(response: URLResponse?, for task: URLSessionTask) {
            withDelegateTracked(for: task, response: response, shouldEvict: { $0.startState.replayActive })
        }

        private func disableResponseBodyBuffering(response: URLResponse?, for task: URLSessionTask) {
            withDelegateTracked(for: task, response: response) { tracked in
                guard !tracked.isDownloadTask else {
                    return
                }
                tracked.responseBodyState = .disabled
            }
        }

        private func recordDelegateResponseMetadata(_ response: URLResponse?, for task: URLSessionTask) {
            withDelegateTracked(for: task, response: response)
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
            withDelegateTracked(
                for: task,
                response: response,
                shouldEvict: { !state.matchesGeneration(of: $0.startState) },
                body: { tracked in
                    guard tracked.startState.replayActive, !tracked.isDownloadTask else {
                        return
                    }
                    if case .disabled = tracked.responseBodyState {
                        return
                    }
                    tracked.sawResponseBodyBytes = true
                    tracked.responseBodyState.recordChunk(
                        chunk,
                        deniedHost: deniedHost,
                        declaredTooLarge: declaredTooLarge,
                        streamedTooLarge: streamedTooLarge
                    )
                }
            )
        }

        // swiftlint:disable:next function_parameter_count
        private func finalize(
            task: URLSessionTask,
            tracked: TrackedSample,
            completionDate: Date?,
            responseBodyInput: PostHogNetworkBodyInput,
            sawResponseBodyBytes: Bool,
            error: Error?,
            currentState: PostHogSessionReplayNetworkCaptureState? = nil
        ) {
            guard let resolvedState = currentState ?? getCurrentState(),
                  resolvedState.remoteNetworkTimingEnabled,
                  resolvedState.replayActive,
                  !resolvedState.explicitlyStopped,
                  resolvedState.matchesGeneration(of: tracked.startState),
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
                tracked.responseBodyState.clearBuffer()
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
                    tracked.responseBodyState.clearBuffer()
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
