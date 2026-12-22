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
            let requestURL: URL?
            let rawRequestHeaders: [AnyHashable: Any]?
            let requestBodyInput: PostHogNetworkBodyInput
            let requestBodyLength: Int
            let hasCompletionHandler: Bool
            var expectsDelegateCompletion: Bool
            let isDownloadTask: Bool
            var observedResponse: URLResponse?
            var responseBodyBuffer: Data?
            var responseBodyOverflowed = false
            var responseBodyCaptureDisabled = false
            var sawResponseBodyBytes = false

            init(
                sample: NetworkSample,
                requestURL: URL?,
                rawRequestHeaders: [AnyHashable: Any]?,
                requestBodyInput: PostHogNetworkBodyInput,
                requestBodyLength: Int,
                hasCompletionHandler: Bool,
                expectsDelegateCompletion: Bool,
                isDownloadTask: Bool
            ) {
                self.sample = sample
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
        private let shouldCapture: () -> Bool
        private let shouldCaptureHeaders: () -> Bool
        private let shouldCaptureBodies: () -> Bool
        private let shouldCaptureRequest: (URLRequest) -> Bool
        private let getMaskCallback: () -> (@Sendable (PostHogCapturedNetworkRequest) -> PostHogCapturedNetworkRequest?)?
        private let onMaskException: (NSException) -> Void
        private let onCapture: (NetworkSample) -> Void
        private let getSessionId: (Date) -> String?

        /// An internal queue for synchronising the access to `samplesByTask`.
        private let queue = DispatchQueue(label: "com.posthog.URLSessionInterceptor", target: .global(qos: .utility))
        private var samplesByTask: [URLSessionTask: TrackedSample] = [:]
        private var generation: UInt64 = 0

        init(
            shouldCapture: @escaping () -> Bool,
            shouldCaptureHeaders: @escaping () -> Bool,
            shouldCaptureBodies: @escaping () -> Bool,
            shouldCaptureRequest: @escaping (URLRequest) -> Bool,
            getMaskCallback: @escaping () -> (@Sendable (PostHogCapturedNetworkRequest) -> PostHogCapturedNetworkRequest?)?,
            onMaskException: @escaping (NSException) -> Void,
            onCapture: @escaping (NetworkSample) -> Void,
            getSessionId: @escaping (Date) -> String?
        ) {
            self.shouldCapture = shouldCapture
            self.shouldCaptureHeaders = shouldCaptureHeaders
            self.shouldCaptureBodies = shouldCaptureBodies
            self.shouldCaptureRequest = shouldCaptureRequest
            self.getMaskCallback = getMaskCallback
            self.onMaskException = onMaskException
            self.onCapture = onCapture
            self.getSessionId = getSessionId
        }

        // MARK: - Body Input Helpers

        static func prepareRequestBodyInput(
            request: URLRequest?,
            uploadBody: URLSessionUploadBodySource,
            url: URL?,
            captureBodies: Bool
        ) -> PostHogNetworkBodyInput {
            guard captureBodies else {
                return .none
            }

            switch uploadBody {
            case .uncapturable:
                return .uncapturable
            case let .data(data):
                return prepareBodyInput(
                    data: data,
                    url: url,
                    rawHeaders: request?.allHTTPHeaderFields,
                    expectedContentLength: -1,
                    isResponse: false
                )
            case .none:
                if request?.httpBodyStream != nil {
                    return .uncapturable
                }
                return prepareBodyInput(
                    data: request?.httpBody,
                    url: url,
                    rawHeaders: request?.allHTTPHeaderFields,
                    expectedContentLength: -1,
                    isResponse: false
                )
            }
        }

        // swiftlint:disable:next function_parameter_count
        static func prepareResponseBodyInput(
            data: Data?,
            url: URL?,
            response: URLResponse?,
            error: Error?,
            isDownloadTask: Bool,
            captureBodies: Bool
        ) -> (input: PostHogNetworkBodyInput, sawBytes: Bool) {
            guard captureBodies, !isDownloadTask, error == nil, let data, !data.isEmpty else {
                return (.none, false)
            }

            let httpResponse = response as? HTTPURLResponse
            let rawHeaders = httpResponse?.allHeaderFields
            let expectedLength = httpResponse?.expectedContentLength ?? -1
            let input = prepareBodyInput(
                data: data,
                url: url,
                rawHeaders: rawHeaders,
                expectedContentLength: expectedLength,
                mimeType: httpResponse?.mimeType,
                isResponse: true
            )
            return (input, true)
        }

        private static func prepareBodyInput(
            data: Data?,
            url: URL?,
            rawHeaders: [AnyHashable: Any]?,
            expectedContentLength: Int64,
            mimeType: String? = nil,
            isResponse: Bool
        ) -> PostHogNetworkBodyInput {
            guard let data, !data.isEmpty else {
                return .none
            }

            let contentType = PostHogNetworkPayloadCleaner.contentType(from: rawHeaders) ?? mimeType
            if PostHogNetworkPayloadCleaner.isBinaryContentType(contentType) {
                return .none
            }
            if isResponse, PostHogNetworkPayloadCleaner.isEventStreamContentType(contentType) {
                return .none
            }
            // `.tooLarge` carries no bytes; the cleaner checks denied hosts before emitting the size marker.
            if PostHogNetworkPayloadCleaner.deniedHostMarker(for: url) != nil {
                return .tooLarge
            }

            let maxBytes = PostHogNetworkPayloadCleaner.maxBodySizeBytes
            let declaredLength = PostHogNetworkPayloadCleaner.declaredContentLength(from: rawHeaders)
            if (declaredLength ?? -1) > Int64(maxBytes)
                || expectedContentLength > Int64(maxBytes)
                || data.count > maxBytes
            {
                return .tooLarge
            }

            return .data(data)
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
            guard shouldCapture() else {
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
            let captureHeaders = shouldCaptureHeaders()
            let captureBodies = shouldCaptureBodies()
            let rawRequestHeaders = captureHeaders ? request.allHTTPHeaderFields : nil
            let requestBodyLength: Int
            switch uploadBody {
            case let .data(data):
                requestBodyLength = data.count
            case .none:
                requestBodyLength = request.httpBody?.count ?? 0
            case .uncapturable:
                requestBodyLength = 0
            }
            let expectsDelegateCompletion = !hasCompletionHandler && (session?.delegate is PostHogURLSessionDelegate)
            let requestBodyInput = Self.prepareRequestBodyInput(
                request: request,
                uploadBody: uploadBody,
                url: url,
                captureBodies: captureBodies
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

            guard shouldCapture() else {
                tasksLock.withLock {
                    _ = samplesByTask.removeValue(forKey: task)
                }
                return
            }

            let effectiveURL = task.originalRequest?.url ?? task.response?.url
            let preparedResponse = Self.prepareResponseBodyInput(
                data: responseData,
                url: effectiveURL,
                response: task.response,
                error: error,
                isDownloadTask: isDownloadTask,
                captureBodies: shouldCaptureBodies()
            )

            queue.async { [weak self] in
                guard let self else { return }

                let tracked = self.tasksLock.withLock {
                    self.samplesByTask.removeValue(forKey: task)
                }

                if let tracked {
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

        /// Appends a response chunk forwarded from a `URLSessionDataDelegate`.
        func didReceive(data: Data, for task: URLSessionTask) {
            guard !data.isEmpty, shouldCapture() else {
                return
            }

            guard shouldCaptureBodies() else {
                queue.async { [weak self] in
                    self?.disableResponseBodyBuffering(for: task)
                }
                return
            }

            let currentResponse = task.response
            let httpResponse = currentResponse as? HTTPURLResponse
            let rawHeaders = httpResponse?.allHeaderFields
            let contentType = PostHogNetworkPayloadCleaner.contentType(from: rawHeaders) ?? httpResponse?.mimeType
            if PostHogNetworkPayloadCleaner.isBinaryContentType(contentType)
                || PostHogNetworkPayloadCleaner.isEventStreamContentType(contentType)
            {
                queue.async { [weak self] in
                    self?.recordDelegateResponseMetadata(currentResponse, for: task)
                }
                return
            }

            let effectiveURL = task.originalRequest?.url ?? currentResponse?.url
            let isDeniedHost = PostHogNetworkPayloadCleaner.deniedHostMarker(for: effectiveURL) != nil
            let declaredLength = PostHogNetworkPayloadCleaner.declaredContentLength(from: rawHeaders)
            let expectedLength = httpResponse?.expectedContentLength ?? -1
            let maxBytes = Int64(PostHogNetworkPayloadCleaner.maxBodySizeBytes)
            let isTooLarge = (declaredLength ?? -1) > maxBytes
                || expectedLength > maxBytes
                || Int64(data.count) > maxBytes

            let chunk: Data? = (isDeniedHost || isTooLarge) ? nil : data

            queue.async { [weak self] in
                self?.appendResponseBodyChunk(chunk, response: currentResponse, overflow: isTooLarge, for: task)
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
                let overflowed = tracked.responseBodyOverflowed
                let captureDisabledMidStream = tracked.responseBodyCaptureDisabled
                let sawBytes = tracked.sawResponseBodyBytes
                tracked.responseBodyBuffer = nil

                let canCaptureResponseBody = error == nil
                    && !tracked.isDownloadTask
                    && !captureDisabledMidStream
                    && self.shouldCaptureBodies()

                let responseBodyInput: PostHogNetworkBodyInput
                let effectiveSawBytes: Bool
                if !canCaptureResponseBody {
                    responseBodyInput = .none
                    effectiveSawBytes = false
                } else if overflowed {
                    responseBodyInput = .tooLarge
                    effectiveSawBytes = true
                } else if let bufferedData, !bufferedData.isEmpty {
                    responseBodyInput = .data(bufferedData)
                    effectiveSawBytes = true
                } else {
                    responseBodyInput = .none
                    effectiveSawBytes = sawBytes
                }

                self.finalize(
                    task: task,
                    tracked: tracked,
                    completionDate: completionDate,
                    responseBodyInput: responseBodyInput,
                    sawResponseBodyBytes: effectiveSawBytes,
                    error: error
                )

                self.finishAll()
            }
        }

        // MARK: - Private

        private func disableResponseBodyBuffering(for task: URLSessionTask) {
            tasksLock.withLock {
                guard let tracked = samplesByTask[task], !tracked.hasCompletionHandler else {
                    return
                }
                tracked.expectsDelegateCompletion = true
                if tracked.observedResponse == nil {
                    tracked.observedResponse = task.response
                }
                guard !tracked.isDownloadTask else {
                    return
                }
                tracked.responseBodyBuffer = nil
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

        private func appendResponseBodyChunk(_ chunk: Data?, response: URLResponse?, overflow: Bool, for task: URLSessionTask) {
            tasksLock.withLock {
                guard let tracked = samplesByTask[task], !tracked.hasCompletionHandler else {
                    return
                }
                tracked.expectsDelegateCompletion = true
                if tracked.observedResponse == nil {
                    tracked.observedResponse = response
                }
                guard !tracked.isDownloadTask,
                      !tracked.responseBodyOverflowed,
                      !tracked.responseBodyCaptureDisabled
                else {
                    return
                }

                tracked.sawResponseBodyBytes = true

                if overflow {
                    tracked.responseBodyBuffer = nil
                    tracked.responseBodyOverflowed = true
                    return
                }

                guard let chunk else {
                    return
                }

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
            guard shouldCapture() else {
                return
            }

            guard let request = task.originalRequest else {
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
                sample.duration = completionDate.toMillis() - sample.timeOrigin.toMillis()
            }

            // The UI treats transferSize 0 as coming from cache; omit it on errors.
            if error == nil {
                let transferSize = Int64(tracked.requestBodyLength) + max(0, effectiveResponse?.expectedContentLength ?? 0)
                if transferSize > 0 {
                    sample.decodedBodySize = transferSize
                }
            }

            let effectiveURL = tracked.requestURL ?? request.url ?? effectiveResponse?.url
            let cleanedSample = PostHogNetworkPayloadCleaner.apply(
                to: sample,
                requestURL: effectiveURL,
                rawRequestHeaders: tracked.rawRequestHeaders,
                requestBodyInput: tracked.requestBodyInput,
                response: effectiveResponse,
                responseBodyInput: responseBodyInput,
                sawResponseBodyBytes: sawResponseBodyBytes,
                error: error,
                captureHeaders: shouldCaptureHeaders(),
                captureBodies: shouldCaptureBodies(),
                maskCallback: getMaskCallback(),
                onMaskException: onMaskException
            )

            if let cleanedSample {
                onCapture(cleanedSample)
            }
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

        func stop() {
            tasksLock.withLock {
                generation &+= 1
                samplesByTask.removeAll()
            }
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
