#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Darwin
    import Foundation
    import OHHTTPStubs
    import OHHTTPStubsSwift
    @_spi(PostHogInternal) @testable import PostHog
    import Testing

    @Suite("Session Replay Network Payload Capture Integration Tests", .serialized)
    final class PostHogNetworkPayloadCaptureIntegrationTests {
        private let fullRemoteConfig: [String: Any] = [
            "sessionRecording": [
                "endpoint": "/s/",
                "networkPayloadCapture": [
                    "recordHeaders": true,
                    "recordBody": true,
                ],
            ],
            "capturePerformance": [
                "network_timing": true,
            ],
        ]

        init() {
            HTTPStubs.removeAllStubs()
        }

        deinit {
            HTTPStubs.removeAllStubs()
        }

        // MARK: - Loopback HTTP Server

        private struct CapturedServerRequest {
            let method: String
            let target: String
            let headers: [String: String]
            let body: Data
        }

        private struct ServerResponsePlan {
            var statusCode: Int = 200
            var reason: String = "OK"
            var headers: [String: String] = ["Content-Type": "application/json"]
            var chunks: [Data] = [Data("{\"ok\":true}".utf8)]
            var chunked: Bool = false
            var declaredContentLength: Int?
            var disconnectAfterFirstChunk: Bool = false
            var waitBeforeSecondChunk: DispatchSemaphore?
        }

        private final class LoopbackHTTPServer {
            private let listenFD: Int32
            let port: UInt16
            private let lock = NSLock()
            private var capturedRequests: [CapturedServerRequest] = []
            private var handler: (CapturedServerRequest) -> ServerResponsePlan
            private let group = DispatchGroup()
            private var isStopped = false

            init(handler: @escaping (CapturedServerRequest) -> ServerResponsePlan = { _ in ServerResponsePlan() }) throws {
                self.handler = handler
                let fd = socket(AF_INET, SOCK_STREAM, 0)
                guard fd >= 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }

                var yes: Int32 = 1
                setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

                var addr = sockaddr_in()
                addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = 0
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")

                let bindResult = withUnsafePointer(to: &addr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard bindResult == 0 else {
                    let code = errno
                    Darwin.close(fd)
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }

                guard listen(fd, 16) == 0 else {
                    let code = errno
                    Darwin.close(fd)
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }

                var boundAddr = sockaddr_in()
                var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let nameResult = withUnsafeMutablePointer(to: &boundAddr) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        getsockname(fd, $0, &addrLen)
                    }
                }
                guard nameResult == 0 else {
                    let code = errno
                    Darwin.close(fd)
                    throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
                }

                listenFD = fd
                port = UInt16(bigEndian: boundAddr.sin_port)
                startAcceptLoop()
            }

            deinit {
                stop()
            }

            func url(_ path: String) -> URL {
                URL(string: "http://127.0.0.1:\(port)\(path)")!
            }

            func setHandler(_ handler: @escaping (CapturedServerRequest) -> ServerResponsePlan) {
                lock.withLock {
                    self.handler = handler
                }
            }

            var requests: [CapturedServerRequest] {
                lock.withLock { capturedRequests }
            }

            func stop() {
                let shouldClose = lock.withLock { () -> Bool in
                    guard !isStopped else { return false }
                    isStopped = true
                    return true
                }
                guard shouldClose else { return }
                Darwin.shutdown(listenFD, SHUT_RDWR)
                Darwin.close(listenFD)
                group.wait()
            }

            private func startAcceptLoop() {
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    defer { self?.group.leave() }
                    while let self {
                        let clientFD = Darwin.accept(self.listenFD, nil, nil)
                        if clientFD < 0 {
                            if self.lock.withLock({ self.isStopped }) {
                                return
                            }
                            continue
                        }
                        self.handleClient(clientFD)
                    }
                }
            }

            private func handleClient(_ clientFD: Int32) {
                var noSigPipe: Int32 = 1
                setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                group.enter()
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    defer {
                        Darwin.close(clientFD)
                        self?.group.leave()
                    }
                    guard let self, let request = Self.readRequest(from: clientFD) else {
                        return
                    }
                    let responseHandler = self.lock.withLock { () -> (CapturedServerRequest) -> ServerResponsePlan in
                        self.capturedRequests.append(request)
                        return self.handler
                    }
                    let plan = responseHandler(request)
                    Self.writeResponse(plan, to: clientFD)
                }
            }

            private static func readRequest(from fd: Int32) -> CapturedServerRequest? {
                var buffer = Data()
                var temp = [UInt8](repeating: 0, count: 8192)
                let headerEnd = Data("\r\n\r\n".utf8)
                var headerRange: Range<Data.Index>?

                while headerRange == nil {
                    let count = Darwin.recv(fd, &temp, temp.count, 0)
                    if count <= 0 {
                        return nil
                    }
                    buffer.append(temp, count: count)
                    headerRange = buffer.range(of: headerEnd)
                }

                guard let headerRange else { return nil }
                let headerData = buffer[..<headerRange.lowerBound]
                var body = Data(buffer[headerRange.upperBound...])
                guard let headerText = String(data: headerData, encoding: .utf8) else {
                    return nil
                }

                let lines = headerText.components(separatedBy: "\r\n")
                guard let requestLine = lines.first else { return nil }
                let parts = requestLine.split(separator: " ", maxSplits: 2)
                guard parts.count >= 2 else { return nil }

                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { continue }
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = value
                }

                if let transferEncoding = headers["transfer-encoding"]?.lowercased(),
                   transferEncoding.contains("chunked")
                {
                    body = readChunkedBody(initial: body, fd: fd)
                } else if let contentLengthString = headers["content-length"],
                          let contentLength = Int(contentLengthString)
                {
                    while body.count < contentLength {
                        let count = Darwin.recv(fd, &temp, temp.count, 0)
                        if count <= 0 { break }
                        body.append(temp, count: count)
                    }
                    if body.count > contentLength {
                        body = Data(body.prefix(contentLength))
                    }
                }

                return CapturedServerRequest(
                    method: String(parts[0]),
                    target: String(parts[1]),
                    headers: headers,
                    body: body
                )
            }

            private static func readChunkedBody(initial: Data, fd: Int32) -> Data {
                var raw = initial
                var decoded = Data()
                var temp = [UInt8](repeating: 0, count: 8192)
                let crlf = Data("\r\n".utf8)

                while true {
                    guard let lineEnd = raw.range(of: crlf) else {
                        let count = Darwin.recv(fd, &temp, temp.count, 0)
                        if count <= 0 { break }
                        raw.append(temp, count: count)
                        continue
                    }

                    let sizeLine = String(data: raw[..<lineEnd.lowerBound], encoding: .ascii) ?? ""
                    let sizeToken = sizeLine.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
                    guard let chunkSize = Int(sizeToken.trimmingCharacters(in: .whitespaces), radix: 16) else {
                        break
                    }
                    raw.removeSubrange(raw.startIndex ..< lineEnd.upperBound)
                    if chunkSize == 0 {
                        break
                    }

                    while raw.count < chunkSize + 2 {
                        let count = Darwin.recv(fd, &temp, temp.count, 0)
                        if count <= 0 { break }
                        raw.append(temp, count: count)
                    }
                    guard raw.count >= chunkSize else { break }
                    decoded.append(raw.prefix(chunkSize))
                    let removeEnd = min(raw.count, chunkSize + 2)
                    raw.removeSubrange(raw.startIndex ..< raw.index(raw.startIndex, offsetBy: removeEnd))
                }
                return decoded
            }

            private static func writeResponse(_ plan: ServerResponsePlan, to fd: Int32) {
                var headerLines = ["HTTP/1.1 \(plan.statusCode) \(plan.reason)"]
                var headers = plan.headers
                headers["Connection"] = "close"

                if plan.chunked {
                    headers["Transfer-Encoding"] = "chunked"
                    headers.removeValue(forKey: "Content-Length")
                } else {
                    let length = plan.declaredContentLength ?? plan.chunks.reduce(0) { $0 + $1.count }
                    headers["Content-Length"] = String(length)
                }

                for (key, value) in headers {
                    headerLines.append("\(key): \(value)")
                }
                let headerBlock = headerLines.joined(separator: "\r\n") + "\r\n\r\n"
                writeAll(Data(headerBlock.utf8), to: fd)

                for (index, chunk) in plan.chunks.enumerated() {
                    if index == 1, let semaphore = plan.waitBeforeSecondChunk {
                        _ = semaphore.wait(timeout: .now() + 2)
                    }
                    if plan.chunked {
                        let framed = Data("\(String(chunk.count, radix: 16))\r\n".utf8) + chunk + Data("\r\n".utf8)
                        writeAll(framed, to: fd)
                    } else {
                        writeAll(chunk, to: fd)
                    }
                    if index == 0, plan.disconnectAfterFirstChunk {
                        if let semaphore = plan.waitBeforeSecondChunk {
                            _ = semaphore.wait(timeout: .now() + 2)
                        }
                        return
                    }
                }

                if plan.chunked {
                    writeAll(Data("0\r\n\r\n".utf8), to: fd)
                }
            }

            private static func writeAll(_ data: Data, to fd: Int32) {
                data.withUnsafeBytes { rawBuffer in
                    guard let base = rawBuffer.baseAddress else { return }
                    var offset = 0
                    while offset < rawBuffer.count {
                        let sent = Darwin.send(fd, base.advanced(by: offset), rawBuffer.count - offset, 0)
                        if sent <= 0 { return }
                        offset += sent
                    }
                }
            }
        }

        // MARK: - Delegate & Helpers

        private final class CapturingSessionDelegate: PostHogURLSessionDelegate {
            private let lock = NSLock()
            var receivedData = Data()
            var completionError: Error?
            var onFirstChunk: (() -> Void)?
            private var firedFirstChunk = false
            private var isCompleted = false

            override func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                super.urlSession(session, dataTask: dataTask, didReceive: data)
                let callback = lock.withLock { () -> (() -> Void)? in
                    receivedData.append(data)
                    guard !firedFirstChunk else { return nil }
                    firedFirstChunk = true
                    return onFirstChunk
                }
                callback?()
            }

            override func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                super.urlSession(session, task: task, didCompleteWithError: error)
                lock.withLock {
                    completionError = error
                    isCompleted = true
                }
            }

            func waitForCompletion(timeout: TimeInterval = 5) async -> Bool {
                await waitUntil(timeout: timeout) {
                    self.lock.withLock { self.isCompleted }
                }
                return lock.withLock { isCompleted }
            }
        }

        private final class ManualForwardingDelegate: NSObject, URLSessionDataDelegate {
            private let postHog: PostHogSDK?
            private let lock = NSLock()
            var receivedData = Data()
            private var isCompleted = false

            init(postHog: PostHogSDK?) {
                self.postHog = postHog
            }

            func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                if let postHog {
                    PostHogURLSessionDelegate.didReceive(data: data, for: dataTask, postHog: postHog)
                } else {
                    PostHogURLSessionDelegate.didReceive(data: data, for: dataTask)
                }
                lock.withLock {
                    receivedData.append(data)
                }
            }

            func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                if let postHog {
                    PostHogURLSessionDelegate.didComplete(task: task, error: error, postHog: postHog)
                } else {
                    PostHogURLSessionDelegate.didComplete(task: task, error: error)
                }
                lock.withLock {
                    isCompleted = true
                }
            }

            func waitForCompletion(timeout: TimeInterval = 5) async -> Bool {
                await waitUntil(timeout: timeout) {
                    self.lock.withLock { self.isCompleted }
                }
                return lock.withLock { isCompleted }
            }
        }

        private final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = 0

            func increment() {
                lock.withLock { storage += 1 }
            }

            var value: Int {
                lock.withLock { storage }
            }
        }

        private final class ValueBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: T

            init(_ initial: T) {
                storage = initial
            }

            var value: T {
                get { lock.withLock { storage } }
                set { lock.withLock { storage = newValue } }
            }
        }

        private func makeSut(
            host: String = "https://us.i.posthog.com",
            remoteConfig: [String: Any]? = nil,
            captureNetworkTelemetry: Bool = true,
            captureNetworkHeaders: Bool = false,
            captureNetworkBodies: Bool = false,
            maskCallback: (@Sendable (PostHogCapturedNetworkRequest) -> PostHogCapturedNetworkRequest?)? = nil
        ) throws -> (PostHogSDK, ReplaySnapshots) {
            let config = PostHogConfig(projectToken: UUID().uuidString, host: host)
            config.sessionReplay = true
            config.sessionReplayConfig.captureNetworkTelemetry = captureNetworkTelemetry
            config.sessionReplayConfig.captureNetworkHeaders = captureNetworkHeaders
            config.sessionReplayConfig.captureNetworkBodies = captureNetworkBodies
            config.sessionReplayConfig.maskCapturedNetworkRequest = maskCallback
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.disableRemoteConfigForTesting = true
            config.preloadFeatureFlags = false
            config.captureApplicationLifecycleEvents = false
            config.captureScreenViews = false
            let snapshots = ReplaySnapshots()
            config.setBeforeSend { event in
                snapshots.record(event)
                return nil
            }
            PostHogStorage(config).setDictionary(
                forKey: .remoteConfig,
                contents: remoteConfig ?? fullRemoteConfig
            )
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            #expect(sut.isSessionReplayActive())
            return (sut, snapshots)
        }

        private func networkRequests(from snapshots: ReplaySnapshots) -> [[String: Any]] {
            snapshots.posts
                .flatMap(\.data)
                .filter { $0["type"] as? Int == 6 }
                .compactMap { $0["data"] as? [String: Any] }
                .filter { $0["plugin"] as? String == "rrweb/network@1" }
                .compactMap { $0["payload"] as? [String: Any] }
                .flatMap { $0["requests"] as? [[String: Any]] ?? [] }
        }

        private func performDataTask(_ request: URLRequest, session: URLSession = .shared) async throws -> (Data?, URLResponse?) {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (data, response))
                    }
                }
                task.resume()
            }
        }

        private func performDataTask(_ url: URL, session: URLSession = .shared) async throws -> (Data?, URLResponse?) {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: url) { data, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (data, response))
                    }
                }
                task.resume()
            }
        }

        private func performUploadTask(
            _ request: URLRequest,
            from data: Data,
            session: URLSession = .shared
        ) async throws -> (Data?, URLResponse?) {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, from: data) { responseData, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (responseData, response))
                    }
                }
                task.resume()
            }
        }

        private func performUploadTask(
            _ request: URLRequest,
            fromFile fileURL: URL,
            session: URLSession = .shared
        ) async throws -> (Data?, URLResponse?) {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: fileURL) { responseData, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (responseData, response))
                    }
                }
                task.resume()
            }
        }

        private func performDownloadTask(
            _ request: URLRequest,
            session: URLSession = .shared
        ) async throws -> (URL?, URLResponse?) {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request) { fileURL, response, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: (fileURL, response))
                    }
                }
                task.resume()
            }
        }

        private func settleAsyncCapture(_ sut: PostHogSDK? = nil) async {
            if let sut {
                await sut.sessionReplayNetworkPlugin()?.drainForTesting()
            }
            await drainReplayQueue()
        }

        // MARK: - 1. Opt-in Gating

        @Test("Payload capture defaults off even when remote config enables headers and bodies")
        func defaultsOffDespiteRemoteConfig() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let (sut, snapshots) = try makeSut()
            defer { sut.close() }

            var request = URLRequest(url: server.url("/default-off"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer top-secret", forHTTPHeaderField: "Authorization")
            request.httpBody = Data("{\"hello\":\"world\"}".utf8)

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["name"] as? String == server.url("/default-off").absoluteString)
            #expect(recorded["requestHeaders"] == nil)
            #expect(recorded["responseHeaders"] == nil)
            #expect(recorded["requestBody"] == nil)
            #expect(recorded["responseBody"] == nil)
        }

        @Test("Local opt-in with remote false or missing records timing only")
        func localOnRemoteOffRecordsTimingOnly() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let remoteWithoutPayload: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "networkPayloadCapture": [
                        "recordHeaders": false,
                    ],
                ],
                "capturePerformance": true,
            ]
            let (sut, snapshots) = try makeSut(
                remoteConfig: remoteWithoutPayload,
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            var request = URLRequest(url: server.url("/timing-only"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{\"hello\":\"world\"}".utf8)

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["duration"] != nil)
            #expect(recorded["requestHeaders"] == nil)
            #expect(recorded["responseHeaders"] == nil)
            #expect(recorded["requestBody"] == nil)
            #expect(recorded["responseBody"] == nil)
        }

        @Test("Headers and bodies are gated independently")
        func headersAndBodiesIndependentGates() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let headersOnlyRemote: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "networkPayloadCapture": [
                        "recordHeaders": true,
                        "recordBody": false,
                    ],
                ],
                "capturePerformance": true,
            ]
            let (sut, snapshots) = try makeSut(
                remoteConfig: headersOnlyRemote,
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            var request = URLRequest(url: server.url("/headers-only"))
            request.httpMethod = "POST"
            request.setValue("value-1", forHTTPHeaderField: "X-Custom")
            request.httpBody = Data("{\"hello\":\"world\"}".utf8)

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect((recorded["requestHeaders"] as? [String: String])?["x-custom"] == "value-1")
            #expect(recorded["requestBody"] == nil)
            #expect(recorded["responseBody"] == nil)
        }

        @Test("Remote network_timing false disables swizzled capture completely")
        func remoteNetworkTimingFalseRecordsNothing() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let remoteDisabled: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "networkPayloadCapture": [
                        "recordHeaders": true,
                        "recordBody": true,
                    ],
                ],
                "capturePerformance": [
                    "network_timing": false,
                ],
            ]
            let (sut, snapshots) = try makeSut(
                remoteConfig: remoteDisabled,
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            _ = try await performDataTask(URLRequest(url: server.url("/disabled")))
            await settleAsyncCapture(sut)
            #expect(networkRequests(from: snapshots).isEmpty)
        }

        // MARK: - 2. Completion-Handler Tasks

        @Test("Completion-handler dataTask captures lowercased redacted headers and JSON bodies")
        func completionDataTaskWithRequest() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    statusCode: 201,
                    reason: "Created",
                    headers: [
                        "Content-Type": "application/json",
                        "Set-Cookie": "session=abc",
                        "X-Response-Id": "resp-42",
                    ],
                    chunks: [Data("{\"created\":true}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            var request = URLRequest(url: server.url("/items"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer super-secret", forHTTPHeaderField: "Authorization")
            request.setValue("ios-test", forHTTPHeaderField: "X-App-Client")
            request.httpBody = Data("{\"name\":\"widget\"}".utf8)

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["responseStatus"] as? Int == 201)
            let reqHeaders = try #require(recorded["requestHeaders"] as? [String: String])
            let respHeaders = try #require(recorded["responseHeaders"] as? [String: String])
            #expect(reqHeaders["authorization"] == "redacted")
            #expect(reqHeaders["x-app-client"] == "ios-test")
            #expect(respHeaders["set-cookie"] == "redacted")
            #expect(respHeaders["x-response-id"] == "resp-42")
            #expect(recorded["requestBody"] as? String == "{\"name\":\"widget\"}")
            #expect(recorded["responseBody"] as? String == "{\"created\":true}")
        }

        @Test("Completion-handler dataTask(with: URL) records response once without double recording")
        func completionDataTaskWithURLNoDoubleRecord() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain", "X-Reply": "once"],
                    chunks: [Data("hello-url".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            _ = try await performDataTask(server.url("/url-only"))
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            await settleAsyncCapture(sut)

            let records = networkRequests(from: snapshots)
            #expect(records.count == 1)
            #expect((records[0]["responseHeaders"] as? [String: String])?["x-reply"] == "once")
            #expect(records[0]["responseBody"] as? String == "hello-url")
        }

        @Test("Completion-handler uploadTask(from: Data) captures upload and response bodies")
        func completionUploadTaskFromData() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"uploaded\":true}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            var request = URLRequest(url: server.url("/upload-data"))
            request.httpMethod = "PUT"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let uploadPayload = Data("{\"field\":\"from-data\"}".utf8)

            _ = try await performUploadTask(request, from: uploadPayload)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["requestBody"] as? String == "{\"field\":\"from-data\"}")
            #expect(recorded["responseBody"] as? String == "{\"uploaded\":true}")
        }

        @Test("Completion-handler uploadTask(fromFile:) omits requestBody and captures responseBody")
        func completionUploadTaskFromFile() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"fileAccepted\":true}".utf8)]
                )
            }
            defer { server.stop() }
            let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("ph-upload-\(UUID().uuidString).json")
            try Data("{\"fromFile\":true}".utf8).write(to: tempFile)
            defer { try? FileManager.default.removeItem(at: tempFile) }

            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            var request = URLRequest(url: server.url("/upload-file"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            _ = try await performUploadTask(request, fromFile: tempFile)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["requestBody"] == nil)
            #expect(recorded["responseBody"] as? String == "{\"fileAccepted\":true}")
        }

        @Test("Completion-handler downloadTask records headers and timing while omitting file body")
        func completionDownloadTaskOmitsBody() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-File": "yes"],
                    chunks: [Data("{\"download\":\"payload\"}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let (fileURL, _) = try await performDownloadTask(URLRequest(url: server.url("/download")))
            defer {
                if let fileURL {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["duration"] != nil)
            #expect((recorded["responseHeaders"] as? [String: String])?["x-file"] == "yes")
            #expect(recorded["responseBody"] == nil)
        }

        @Test("Request with httpBodyStream omits requestBody while server receives streamed payload")
        func httpBodyStreamOmitsRequestBody() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"streamAck\":true}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let streamedPayload = Data("{\"streamed\":true}".utf8)
            var request = URLRequest(url: server.url("/stream-upload"))
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBodyStream = InputStream(data: streamedPayload)

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            #expect(server.requests.first?.body == streamedPayload)
            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["requestBody"] == nil)
            #expect(recorded["responseBody"] as? String == "{\"streamAck\":true}")
        }

        // MARK: - 3. URLSessionExtension Async Helpers

        @Test("URLSessionExtension async helpers capture payloads and respect download/file rules")
        func urlSessionExtensionAsyncHelpers() async throws {
            let server = try LoopbackHTTPServer { req in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Path": req.target],
                    chunks: [Data("{\"path\":\"\(req.target)\"}".utf8)]
                )
            }
            defer { server.stop() }
            let tempFile = FileManager.default.temporaryDirectory.appendingPathComponent("ph-async-upload-\(UUID().uuidString).json")
            try Data("{\"asyncFile\":true}".utf8).write(to: tempFile)
            defer { try? FileManager.default.removeItem(at: tempFile) }

            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            var dataReq = URLRequest(url: server.url("/ext-data-req"))
            dataReq.httpMethod = "POST"
            dataReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            dataReq.httpBody = Data("{\"req\":\"data\"}".utf8)
            _ = try await URLSession.shared.postHogData(for: dataReq, postHog: sut)

            _ = try await URLSession.shared.postHogData(from: server.url("/ext-data-url"), postHog: sut)

            var uploadReq = URLRequest(url: server.url("/ext-upload-data"))
            uploadReq.httpMethod = "PUT"
            uploadReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            _ = try await URLSession.shared.postHogUpload(for: uploadReq, from: Data("{\"req\":\"upload\"}".utf8), postHog: sut)

            var fileReq = URLRequest(url: server.url("/ext-upload-file"))
            fileReq.httpMethod = "POST"
            fileReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            _ = try await URLSession.shared.postHogUpload(for: fileReq, fromFile: tempFile, postHog: sut)

            let (downloadedURL, _) = try await URLSession.shared.postHogDownload(for: URLRequest(url: server.url("/ext-download")), postHog: sut)
            try? FileManager.default.removeItem(at: downloadedURL)

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 5 }
            let records = networkRequests(from: snapshots)

            let byPath = Dictionary(uniqueKeysWithValues: records.compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            #expect(byPath["/ext-data-req"]?["requestBody"] as? String == "{\"req\":\"data\"}")
            #expect(byPath["/ext-data-req"]?["responseBody"] as? String == "{\"path\":\"/ext-data-req\"}")
            #expect(byPath["/ext-data-url"]?["responseBody"] as? String == "{\"path\":\"/ext-data-url\"}")
            #expect(byPath["/ext-upload-data"]?["requestBody"] as? String == "{\"req\":\"upload\"}")
            #expect(byPath["/ext-upload-data"]?["responseBody"] as? String == "{\"path\":\"/ext-upload-data\"}")
            #expect(byPath["/ext-upload-file"]?["requestBody"] == nil)
            #expect(byPath["/ext-upload-file"]?["responseBody"] as? String == "{\"path\":\"/ext-upload-file\"}")
            #expect(byPath["/ext-download"]?["responseBody"] == nil)
            #expect((byPath["/ext-download"]?["responseHeaders"] as? [String: String])?["x-path"] == "/ext-download")
        }

        @Test("Own-ingestion requests are dropped and never invoke maskCapturedNetworkRequest")
        func ownIngestionDroppedWithoutMaskCallback() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let callbackCalls = Counter()
            let (sut, snapshots) = try makeSut(
                host: "http://127.0.0.1:\(server.port)",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    callbackCalls.increment()
                    return request
                }
            )
            defer { sut.close() }

            var ingestReq = URLRequest(url: server.url("/s/"))
            ingestReq.httpMethod = "POST"
            ingestReq.httpBody = Data("{\"$snapshot\":true}".utf8)

            _ = try await URLSession.shared.postHogData(for: ingestReq, postHog: sut)
            _ = try await performDataTask(ingestReq)
            await settleAsyncCapture(sut)

            #expect(networkRequests(from: snapshots).isEmpty)
            #expect(callbackCalls.value == 0)
        }

        @Test("postHogData records nothing when captureNetworkTelemetry or remote network_timing is false")
        func postHogDataRespectsTelemetryGates() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }

            let (localOffSut, localOffSnapshots) = try makeSut(
                captureNetworkTelemetry: false,
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/local-off")), postHog: localOffSut)
            await settleAsyncCapture(localOffSut)
            #expect(networkRequests(from: localOffSnapshots).isEmpty)
            localOffSut.close()

            let remoteOff: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "networkPayloadCapture": ["recordHeaders": true, "recordBody": true],
                ],
                "capturePerformance": ["network_timing": false],
            ]
            let (remoteOffSut, remoteOffSnapshots) = try makeSut(
                remoteConfig: remoteOff,
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { remoteOffSut.close() }
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/remote-off")), postHog: remoteOffSut)
            await settleAsyncCapture(remoteOffSut)
            #expect(networkRequests(from: remoteOffSnapshots).isEmpty)
        }

        // MARK: - 4. Delegate & Static Forwarding Hooks

        @Test("PostHogURLSessionDelegate reassembles chunked response without double recording")
        func delegateSubclassReassemblesChunkedResponse() async throws {
            let releaseSecondChunk = DispatchSemaphore(value: 0)
            let server = try LoopbackHTTPServer { req in
                if req.target == "/chunked" {
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("{\"part\":1,".utf8), Data("\"part\":2}".utf8)],
                        chunked: true,
                        waitBeforeSecondChunk: releaseSecondChunk
                    )
                }
                return ServerResponsePlan()
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let delegate = CapturingSessionDelegate(postHog: sut)
            delegate.onFirstChunk = {
                releaseSecondChunk.signal()
            }
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let task = session.dataTask(with: URLRequest(url: server.url("/chunked")))
            task.resume()
            #expect(await delegate.waitForCompletion())

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            // Trigger a subsequent task so `finishAll()` runs; the chunked task must not be emitted twice.
            _ = try await performDataTask(URLRequest(url: server.url("/followup")))
            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 2 }
            await settleAsyncCapture(sut)

            let records = networkRequests(from: snapshots)
            let chunkedRecords = records.filter { ($0["name"] as? String)?.hasSuffix("/chunked") == true }
            #expect(chunkedRecords.count == 1)
            #expect(chunkedRecords[0]["responseBody"] as? String == "{\"part\":1,\"part\":2}")
            #expect(chunkedRecords[0]["duration"] != nil)
        }

        @Test("Static PostHogURLSessionDelegate forwarding captures headers, body, and duration")
        func staticForwardingHooksCaptureOnce() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Monitor": "active"],
                    chunks: [Data("{\"via\":\"static\"}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let delegate = ManualForwardingDelegate(postHog: nil)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let task = session.dataTask(with: URLRequest(url: server.url("/manual-delegate")))
            task.resume()
            #expect(await delegate.waitForCompletion())

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            await settleAsyncCapture(sut)

            let records = networkRequests(from: snapshots)
            #expect(records.count == 1)
            #expect(records[0]["duration"] != nil)
            #expect((records[0]["responseHeaders"] as? [String: String])?["x-monitor"] == "active")
            #expect(records[0]["responseBody"] as? String == "{\"via\":\"static\"}")
        }

        @Test("Early cancel after first chunk discards partial chunks and omits transferSize")
        func midBodyDisconnectDiscardsPartialChunks() async throws {
            let releaseServer = DispatchSemaphore(value: 0)
            defer { releaseServer.signal() }
            let firstChunk = Data(repeating: 0x78, count: 16_384)
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [firstChunk, Data("second-chunk".utf8)],
                    chunked: true,
                    waitBeforeSecondChunk: releaseServer
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let delegate = CapturingSessionDelegate(postHog: sut)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let task = session.dataTask(with: URLRequest(url: server.url("/disconnect")))
            delegate.onFirstChunk = {
                task.cancel()
                releaseServer.signal()
            }
            task.resume()
            #expect(await delegate.waitForCompletion())
            #expect(delegate.completionError != nil)
            #expect(!delegate.receivedData.isEmpty)

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            await settleAsyncCapture(sut)

            let records = networkRequests(from: snapshots)
            #expect(records.count == 1)
            #expect(records[0]["responseStatus"] as? Int == 200)
            #expect(records[0]["duration"] != nil)
            #expect(records[0]["responseBody"] == nil)
            #expect(records[0]["transferSize"] == nil)
        }

        @Test("Calling static forwarding hooks on completion-handler task is a safe no-op")
        func forwardingHooksNoOpForCompletionTask() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"source\":\"completion\"}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let didFinish = ValueBox(false)
            let task = URLSession.shared.dataTask(with: URLRequest(url: server.url("/completion-noop"))) { _, _, _ in
                didFinish.value = true
            }
            PostHogURLSessionDelegate.didReceive(data: Data("{\"source\":\"bogus\"}".utf8), for: task, postHog: sut)
            PostHogURLSessionDelegate.didComplete(task: task, error: nil, postHog: sut)
            task.resume()
            await waitUntil(timeout: 5) { didFinish.value }
            #expect(didFinish.value)

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            await settleAsyncCapture(sut)

            let records = networkRequests(from: snapshots)
            #expect(records.count == 1)
            #expect(records[0]["responseBody"] as? String == "{\"source\":\"completion\"}")
        }

        // MARK: - 5. Size Limits, Eligibility, Deny List, Scrubber, Callback, Credentials

        @Test("Response bodies enforce exact 1,000,000-byte limit for completion and chunked delegate tasks")
        func responseBodySizeLimits() async throws {
            let exactLimit = PostHogNetworkPayloadCleaner.maxBodySizeBytes
            let exactBody = Data(repeating: 0x61, count: exactLimit)
            let overLimitFirst = Data(repeating: 0x62, count: 500_000)
            let overLimitSecond = Data(repeating: 0x63, count: 500_001)
            let overLimitFull = overLimitFirst + overLimitSecond

            let server = try LoopbackHTTPServer { req in
                switch req.target {
                case "/exact":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "text/plain"],
                        chunks: [exactBody]
                    )
                case "/over-completion":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "text/plain"],
                        chunks: [overLimitFull]
                    )
                case "/over-chunked":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "text/plain"],
                        chunks: [overLimitFirst, overLimitSecond],
                        chunked: true
                    )
                default:
                    return ServerResponsePlan()
                }
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let (exactData, _) = try await performDataTask(URLRequest(url: server.url("/exact")))
            #expect(exactData?.count == exactLimit)

            let (overData, _) = try await performDataTask(URLRequest(url: server.url("/over-completion")))
            #expect(overData?.count == exactLimit + 1)

            let delegate = CapturingSessionDelegate(postHog: sut)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            session.dataTask(with: URLRequest(url: server.url("/over-chunked"))).resume()
            #expect(await delegate.waitForCompletion())
            #expect(delegate.receivedData.count == exactLimit + 1)

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 3 }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            #expect((byPath["/exact"]?["responseBody"] as? String)?.utf8.count == exactLimit)
            #expect(byPath["/over-completion"]?["responseBody"] as? String == PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            #expect(byPath["/over-chunked"]?["responseBody"] as? String == PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
        }

        @Test("Declared Content-Length above limit records too-large marker without copying body")
        func declaredContentLengthOverLimit() async throws {
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            stub(condition: isHost("declared-large.example.test")) { _ in
                HTTPStubsResponse(
                    data: Data("{\"small\":true}".utf8),
                    statusCode: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Content-Length": "5000000",
                    ]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            _ = try await performDataTask(URLRequest(url: URL(string: "https://declared-large.example.test/data")!))
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["responseBody"] as? String == PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
        }

        @Test("Binary and event-stream responses omit responseBody while keeping timing and headers")
        func binaryAndEventStreamOmitBody() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/image" {
                    return ServerResponsePlan(
                        headers: ["Content-Type": "image/png", "X-Kind": "binary"],
                        chunks: [Data([0x89, 0x50, 0x4E, 0x47])]
                    )
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "text/event-stream", "X-Kind": "sse"],
                    chunks: [Data("data: hello\n\n".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            _ = try await performDataTask(URLRequest(url: server.url("/image")))
            _ = try await performDataTask(URLRequest(url: server.url("/events")))
            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 2 }

            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            #expect((byPath["/image"]?["responseHeaders"] as? [String: String])?["x-kind"] == "binary")
            #expect(byPath["/image"]?["responseBody"] == nil)
            #expect((byPath["/events"]?["responseHeaders"] as? [String: String])?["x-kind"] == "sse")
            #expect(byPath["/events"]?["responseBody"] == nil)
        }

        @Test("Denied host records deny-list marker for request and response bodies")
        func deniedHostRecordsDenyMarker() async throws {
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            stub(condition: isHost("api.segment.io")) { _ in
                HTTPStubsResponse(
                    data: Data("{\"success\":true}".utf8),
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            var request = URLRequest(url: URL(string: "https://api.segment.io/v1/batch")!)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data("{\"batch\":[]}".utf8)

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["requestBody"] as? String == "api.segment.io is in deny list")
            #expect(recorded["responseBody"] as? String == "api.segment.io is in deny list")
        }

        @Test("Default scrubber redacts sensitive keywords, credit cards, and SSNs")
        func defaultScrubberRedactsSensitiveContent() async throws {
            let server = try LoopbackHTTPServer { req in
                switch req.target {
                case "/keyword":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("{\"accessToken\":\"abc123\"}".utf8)]
                    )
                case "/card":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "text/plain"],
                        chunks: [Data("card=4111111111111111".utf8)]
                    )
                case "/ssn":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "text/plain"],
                        chunks: [Data("ssn=123-45-6789".utf8)]
                    )
                default:
                    return ServerResponsePlan()
                }
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            _ = try await performDataTask(URLRequest(url: server.url("/keyword")))
            _ = try await performDataTask(URLRequest(url: server.url("/card")))
            _ = try await performDataTask(URLRequest(url: server.url("/ssn")))

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 3 }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            let keywordBody = try #require(byPath["/keyword"]?["responseBody"] as? String)
            #expect(keywordBody == "[SessionRecording] Response body redacted as might contain: token")

            let cardBody = try #require(byPath["/card"]?["responseBody"] as? String)
            #expect(cardBody == "[SessionRecording] Response body redacted")

            let ssnBody = try #require(byPath["/ssn"]?["responseBody"] as? String)
            #expect(ssnBody == "[SessionRecording] Response body redacted")
        }

        @Test("Custom maskCapturedNetworkRequest replaces scrubber, receives cleaned input, and nil drops record")
        func customMaskCallbackOverridesScrubberAndDropsNil() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/drop" {
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("{\"drop\":true}".utf8)]
                    )
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "Set-Cookie": "sid=1"],
                    chunks: [Data("{\"accessToken\":\"keep-for-callback\"}".utf8)]
                )
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    if request.url.hasSuffix("/drop") {
                        return nil
                    }
                    // Mandatory redaction already ran before the callback.
                    #expect(request.responseHeaders?["set-cookie"] == "redacted")
                    // Default scrubber did not run because a custom callback is set.
                    #expect(request.responseBody == "{\"accessToken\":\"keep-for-callback\"}")
                    request.responseBody = "{\"custom\":\"masked\"}"
                    return request
                }
            )
            defer { sut.close() }

            _ = try await performDataTask(URLRequest(url: server.url("/drop")))
            _ = try await performDataTask(URLRequest(url: server.url("/keep")))

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            await settleAsyncCapture(sut)

            let records = networkRequests(from: snapshots)
            #expect(records.count == 1)
            #expect(records[0]["name"] as? String == server.url("/keep").absoluteString)
            #expect(records[0]["responseBody"] as? String == "{\"custom\":\"masked\"}")
        }

        @Test("URL credentials are stripped on timing-only and callback paths while outgoing request keeps them")
        func urlCredentialsStrippedInTelemetryOnly() async throws {
            let targetURL = URL(string: "https://ada:pw123@api.example.com/v1/items?page=2")!
            let observedOutgoingURL = ValueBox<String?>(nil)
            stub(condition: isHost("api.example.com")) { req in
                observedOutgoingURL.value = req.url?.absoluteString
                return HTTPStubsResponse(
                    data: Data("{\"ok\":true}".utf8),
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            // Timing-only path
            let (timingSut, timingSnapshots) = try makeSut()
            _ = try await performDataTask(URLRequest(url: targetURL))
            await waitUntil(timeout: 5) { !self.networkRequests(from: timingSnapshots).isEmpty }
            #expect(observedOutgoingURL.value == targetURL.absoluteString)
            #expect(networkRequests(from: timingSnapshots).first?["name"] as? String == "https://api.example.com/v1/items?page=2")
            timingSut.close()

            // Callback path
            let observedCallbackURL = ValueBox<String?>(nil)
            let (callbackSut, callbackSnapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    observedCallbackURL.value = request.url
                    return request
                }
            )
            defer { callbackSut.close() }
            _ = try await performDataTask(URLRequest(url: targetURL))
            await waitUntil(timeout: 5) { !self.networkRequests(from: callbackSnapshots).isEmpty }
            #expect(observedCallbackURL.value == "https://api.example.com/v1/items?page=2")
            #expect(networkRequests(from: callbackSnapshots).first?["name"] as? String == "https://api.example.com/v1/items?page=2")
        }

        @Test("Raising NSException in maskCapturedNetworkRequest drops only that record and continues recording")
        func maskCallbackNSExceptionDropsOnlyFailingRecord() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    if request.url.hasSuffix("/broken") {
                        NSException(name: NSExceptionName("MaskBoom"), reason: "secret-reason", userInfo: nil).raise()
                    }
                    return request
                }
            )
            defer { sut.close() }

            _ = try await performDataTask(URLRequest(url: server.url("/before")))
            _ = try await performDataTask(URLRequest(url: server.url("/broken")))
            _ = try await performDataTask(URLRequest(url: server.url("/after")))

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 2 }
            await settleAsyncCapture(sut)

            let paths = networkRequests(from: snapshots).compactMap { ($0["name"] as? String).flatMap(URL.init(string:))?.path }
            #expect(paths == ["/before", "/after"])
        }

        @Test("In-flight requests spanning reset or optOut are dropped while post-reset requests record")
        func inFlightRequestsDroppedAcrossResetAndOptOut() async throws {
            stub(condition: isHost("us.i.posthog.com")) { _ in
                HTTPStubsResponse(
                    jsonObject: ["flags": [:], "errorsWhileComputingFlags": false],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            let arrivedCount = Counter()
            let releaseInFlight = DispatchSemaphore(value: 0)
            let server = try LoopbackHTTPServer { req in
                if req.target == "/in-flight-reset" || req.target == "/in-flight-optout" {
                    arrivedCount.increment()
                    _ = releaseInFlight.wait(timeout: .now() + 5)
                }
                return ServerResponsePlan()
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            // Start an in-flight request, reset() before it finishes, then reload flags and send a post-reset request.
            let inFlightResetTask = Task {
                try await self.performDataTask(URLRequest(url: server.url("/in-flight-reset")))
            }
            await waitUntil(timeout: 5) { arrivedCount.value == 1 }
            #expect(arrivedCount.value == 1)
            sut.reset()
            await withCheckedContinuation { continuation in
                sut.reloadFeatureFlags { _ in continuation.resume() }
            }
            #expect(sut.isSessionReplayActive())
            releaseInFlight.signal()
            _ = try await inFlightResetTask.value

            _ = try await performDataTask(URLRequest(url: server.url("/after-reset")))
            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/after-reset") == true }
            }
            await settleAsyncCapture(sut)

            // Start an in-flight postHogData request, optOut() + optIn() before it finishes, then send a post-optIn request.
            let inFlightOptOutTask = Task {
                try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/in-flight-optout")), postHog: sut)
            }
            await waitUntil(timeout: 5) { arrivedCount.value == 2 }
            #expect(arrivedCount.value == 2)
            sut.optOut()
            sut.optIn()
            #expect(sut.isSessionReplayActive())
            releaseInFlight.signal()
            _ = try await inFlightOptOutTask.value

            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/after-optin")), postHog: sut)
            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/after-optin") == true }
            }
            await settleAsyncCapture(sut)

            let appPaths = networkRequests(from: snapshots)
                .compactMap { ($0["name"] as? String).flatMap(URL.init(string:))?.path }
                .filter { $0 != "/flags" }
            #expect(appPaths == ["/after-reset", "/after-optin"])
        }
    }
#endif
