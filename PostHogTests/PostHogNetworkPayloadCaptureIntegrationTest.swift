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

        // No cleanup in `deinit`: a closure can keep a finished test's instance alive into the next test,
        // whose stubs it would then remove.
        init() {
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
            var dropConnectionBeforeResponse: Bool = false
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
                if plan.dropConnectionBeforeResponse {
                    return
                }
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

        private final class TaggedSessionDelegate: PostHogURLSessionDelegate {
            let tag: String
            private let lock = NSLock()
            private var isCompleted = false

            init(tag: String) {
                self.tag = tag
                super.init()
            }

            override func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                super.urlSession(session, task: task, didCompleteWithError: error)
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
            var onBeforeDidComplete: (() -> Void)?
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
                let hook = lock.withLock { onBeforeDidComplete }
                hook?()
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

        private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
            func urlSession(
                _: URLSession,
                task _: URLSessionTask,
                willPerformHTTPRedirection _: HTTPURLResponse,
                newRequest _: URLRequest,
                completionHandler: @escaping (URLRequest?) -> Void
            ) {
                completionHandler(nil)
            }
        }

        private final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var storage = 0

            func increment() {
                lock.withLock { storage += 1 }
            }

            func incrementAndGet() -> Int {
                lock.withLock {
                    storage += 1
                    return storage
                }
            }

            var value: Int {
                lock.withLock { storage }
            }
        }

        private final class CallbackGate: @unchecked Sendable {
            private let enteredBox = ValueBox(false)
            private let releaseSemaphore = DispatchSemaphore(value: 0)

            var didEnter: Bool {
                enteredBox.value
            }

            func waitWhileHeld() {
                enteredBox.value = true
                _ = releaseSemaphore.wait(timeout: .now() + 10)
            }

            func release() {
                releaseSemaphore.signal()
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
            disableRemoteConfigForTesting: Bool = true,
            expectActive: Bool = true,
            beforeSend: ((PostHogEvent) -> PostHogEvent?)? = nil,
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
            config.disableRemoteConfigForTesting = disableRemoteConfigForTesting
            config.preloadFeatureFlags = false
            config.captureApplicationLifecycleEvents = false
            config.captureScreenViews = false
            config.flushAt = 1000
            let snapshots = ReplaySnapshots()
            config.setBeforeSend { event in
                snapshots.record(event)
                if let beforeSend {
                    return beforeSend(event)
                }
                return nil
            }
            PostHogStorage(config).setDictionary(
                forKey: .remoteConfig,
                contents: remoteConfig ?? fullRemoteConfig
            )
            PostHogReplayIntegration.clearInstalls()
            let sut = PostHogSDK.with(config)
            #expect(sut.isSessionReplayActive() == expectActive)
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
                await sut.drainNetworkPostCopyQueueForTesting()
            }
            await drainReplayQueue()
        }

        private func reloadRemoteConfigAndSettle(_ sut: PostHogSDK) async {
            guard let remoteConfig = sut.remoteConfig else { return }
            await withCheckedContinuation { continuation in
                remoteConfig.reloadRemoteConfig { _ in
                    DispatchQueue.main.async {
                        continuation.resume()
                    }
                }
            }
        }

        private func serializedSnapshots(_ snapshots: ReplaySnapshots) -> String {
            snapshots.posts.map { String(describing: $0.data) }.joined(separator: "\n")
        }

        private func data(fromHex hex: String) -> Data {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(hex.count / 2)
            var index = hex.startIndex
            while index < hex.endIndex {
                let nextIndex = hex.index(index, offsetBy: 2)
                if let byte = UInt8(hex[index ..< nextIndex], radix: 16) {
                    bytes.append(byte)
                }
                index = nextIndex
            }
            return Data(bytes)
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

        @Test("Body-only capture preserves request Content-Type charset for dataTask and postHogData")
        func bodyOnlyPreservesRequestCharset() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: false,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            let latin1Bytes = Data([0x63, 0x61, 0x66, 0xE9]) // "café" in ISO-8859-1
            var dataTaskRequest = URLRequest(url: server.url("/charset-data-task"))
            dataTaskRequest.httpMethod = "POST"
            dataTaskRequest.setValue("text/plain; charset=iso-8859-1", forHTTPHeaderField: "Content-Type")
            dataTaskRequest.httpBody = latin1Bytes

            var postHogDataRequest = URLRequest(url: server.url("/charset-posthog-data"))
            postHogDataRequest.httpMethod = "POST"
            postHogDataRequest.setValue("text/plain; charset=iso-8859-1", forHTTPHeaderField: "Content-Type")
            postHogDataRequest.httpBody = latin1Bytes

            _ = try await performDataTask(dataTaskRequest)
            _ = try await URLSession.shared.postHogData(for: postHogDataRequest, postHog: sut)

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 2 }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            for path in ["/charset-data-task", "/charset-posthog-data"] {
                let record = try #require(byPath[path])
                #expect(record["requestHeaders"] == nil)
                #expect(record["requestBody"] as? String == "café")
            }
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

        @Test("postHogData emits timing-only and invokes maskCallback when captureNetworkTelemetry or remote network_timing is false")
        func postHogDataRespectsTelemetryGates() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }

            let localOffCallbacks = Counter()
            let (localOffSut, localOffSnapshots) = try makeSut(
                captureNetworkTelemetry: false,
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    localOffCallbacks.increment()
                    #expect(request.requestHeaders == nil)
                    #expect(request.responseHeaders == nil)
                    #expect(request.requestBody == nil)
                    #expect(request.responseBody == nil)
                    return request
                }
            )
            var localOffRequest = URLRequest(url: server.url("/local-off"))
            localOffRequest.httpMethod = "POST"
            localOffRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            localOffRequest.setValue("secret", forHTTPHeaderField: "X-Custom")
            localOffRequest.httpBody = Data("{\"hello\":\"world\"}".utf8)
            _ = try await URLSession.shared.postHogData(for: localOffRequest, postHog: localOffSut)
            await waitUntil(timeout: 5) { !self.networkRequests(from: localOffSnapshots).isEmpty }
            await settleAsyncCapture(localOffSut)
            let localOffRecord = try #require(networkRequests(from: localOffSnapshots).first)
            #expect(localOffCallbacks.value == 1)
            #expect(localOffRecord["duration"] != nil)
            #expect(localOffRecord["requestHeaders"] == nil)
            #expect(localOffRecord["responseHeaders"] == nil)
            #expect(localOffRecord["requestBody"] == nil)
            #expect(localOffRecord["responseBody"] == nil)
            localOffSut.close()

            let remoteOff: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "networkPayloadCapture": ["recordHeaders": true, "recordBody": true],
                ],
                "capturePerformance": ["network_timing": false],
            ]
            let remoteOffCallbacks = Counter()
            let (remoteOffSut, remoteOffSnapshots) = try makeSut(
                remoteConfig: remoteOff,
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    remoteOffCallbacks.increment()
                    #expect(request.requestHeaders == nil)
                    #expect(request.responseHeaders == nil)
                    #expect(request.requestBody == nil)
                    #expect(request.responseBody == nil)
                    return request
                }
            )
            defer { remoteOffSut.close() }
            var remoteOffRequest = URLRequest(url: server.url("/remote-off"))
            remoteOffRequest.httpMethod = "POST"
            remoteOffRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            remoteOffRequest.setValue("secret", forHTTPHeaderField: "X-Custom")
            remoteOffRequest.httpBody = Data("{\"hello\":\"world\"}".utf8)
            _ = try await URLSession.shared.postHogData(for: remoteOffRequest, postHog: remoteOffSut)
            await waitUntil(timeout: 5) { !self.networkRequests(from: remoteOffSnapshots).isEmpty }
            await settleAsyncCapture(remoteOffSut)
            let remoteOffRecord = try #require(networkRequests(from: remoteOffSnapshots).first)
            #expect(remoteOffCallbacks.value == 1)
            #expect(remoteOffRecord["duration"] != nil)
            #expect(remoteOffRecord["requestHeaders"] == nil)
            #expect(remoteOffRecord["responseHeaders"] == nil)
            #expect(remoteOffRecord["requestBody"] == nil)
            #expect(remoteOffRecord["responseBody"] == nil)
        }

        @Test("downloadTask and postHogDownload omit responseBody for denied host and over-limit Content-Length")
        func downloadTasksOmitBodiesForDeniedHostAndOverLimit() async throws {
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            stub(condition: isHost("api.segment.io")) { _ in
                HTTPStubsResponse(
                    data: Data(repeating: 0x61, count: 64),
                    statusCode: 200,
                    headers: [
                        "Content-Type": "application/json",
                        "Content-Length": "64",
                    ]
                )
            }
            stub(condition: isHost("download-large.example.test")) { _ in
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

            let deniedURL = URL(string: "https://api.segment.io/export.json")!
            let largeURL = URL(string: "https://download-large.example.test/export.json")!

            let (taskDeniedFile, _) = try await performDownloadTask(URLRequest(url: deniedURL))
            try? taskDeniedFile.map { try FileManager.default.removeItem(at: $0) }
            let (taskLargeFile, _) = try await performDownloadTask(URLRequest(url: largeURL))
            try? taskLargeFile.map { try FileManager.default.removeItem(at: $0) }
            let (extDeniedFile, _) = try await URLSession.shared.postHogDownload(for: URLRequest(url: deniedURL), postHog: sut)
            try? FileManager.default.removeItem(at: extDeniedFile)
            let (extLargeFile, _) = try await URLSession.shared.postHogDownload(for: URLRequest(url: largeURL), postHog: sut)
            try? FileManager.default.removeItem(at: extLargeFile)

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 4 }
            let records = networkRequests(from: snapshots)
            for record in records {
                #expect(record["responseBody"] == nil)
            }
        }

        @Test("Background plugin pause during delegate chunk does not drop in-flight completion or streaming requests")
        func pluginPauseDuringDelegateChunkKeepsInFlightRequests() async throws {
            let completionArrived = ValueBox(false)
            let releaseCompletion = DispatchSemaphore(value: 0)
            let releaseSecondChunk = DispatchSemaphore(value: 0)
            let pausedAfterFirstChunk = ValueBox(false)
            defer {
                releaseCompletion.signal()
                releaseSecondChunk.signal()
            }

            let server = try LoopbackHTTPServer { req in
                if req.target == "/inflight-completion" {
                    completionArrived.value = true
                    _ = releaseCompletion.wait(timeout: .now() + 5)
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("{\"completion\":true}".utf8)]
                    )
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"part\":1,".utf8), Data("\"part\":2}".utf8)],
                    chunked: true,
                    waitBeforeSecondChunk: releaseSecondChunk
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }
            let plugin = try #require(sut.sessionReplayNetworkPlugin())

            let completionTask = Task {
                try await self.performDataTask(URLRequest(url: server.url("/inflight-completion")))
            }
            await waitUntil(timeout: 5) { completionArrived.value }

            let delegate = CapturingSessionDelegate(postHog: sut)
            delegate.onFirstChunk = {
                plugin.pause()
                pausedAfterFirstChunk.value = true
            }
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            session.dataTask(with: URLRequest(url: server.url("/inflight-delegate"))).resume()
            await waitUntil(timeout: 5) { pausedAfterFirstChunk.value }
            #expect(pausedAfterFirstChunk.value)

            releaseCompletion.signal()
            _ = try await completionTask.value
            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/inflight-completion") == true }
            }

            plugin.resume()
            releaseSecondChunk.signal()
            #expect(await delegate.waitForCompletion())

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 2 }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            #expect(byPath["/inflight-completion"]?["responseBody"] as? String == "{\"completion\":true}")
            #expect(byPath["/inflight-delegate"]?["responseBody"] as? String == "{\"part\":1,\"part\":2}")
        }

        @Test("Followed 302 redirect records requestHeaders and final 200 response without leaking intermediate Location")
        func followedRedirectRecordsFinalResponseWithoutLeakingLocation() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/redirect-start" {
                    return ServerResponsePlan(
                        statusCode: 302,
                        reason: "Found",
                        headers: ["Location": "/redirect-final?secret=redirect-tok"],
                        chunks: []
                    )
                }
                return ServerResponsePlan(
                    statusCode: 200,
                    reason: "OK",
                    headers: ["Content-Type": "application/json", "X-Final": "yes"],
                    chunks: [Data("{\"redirected\":true}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            var request = URLRequest(url: server.url("/redirect-start"))
            request.setValue("keep-me", forHTTPHeaderField: "X-Client-Header")
            request.setValue("Bearer top-secret", forHTTPHeaderField: "Authorization")

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            let reqHeaders = try #require(recorded["requestHeaders"] as? [String: String])
            let respHeaders = try #require(recorded["responseHeaders"] as? [String: String])
            #expect(recorded["responseStatus"] as? Int == 200)
            #expect(reqHeaders["x-client-header"] == "keep-me")
            #expect(reqHeaders["authorization"] == "redacted")
            #expect(respHeaders["x-final"] == "yes")
            #expect(respHeaders["location"] == nil)
            #expect(recorded["responseBody"] as? String == "{\"redirected\":true}")
            #expect(!serializedSnapshots(snapshots).contains("redirect-tok"))
        }

        @Test("Static forwarding on empty 204 response with concurrent tasks preserves duration")
        func staticForwardingEmpty204WithConcurrentTasksPreservesDuration() async throws {
            let enteredBeforeDidComplete = ValueBox(false)
            let releaseDidComplete = DispatchSemaphore(value: 0)
            defer { releaseDidComplete.signal() }

            let server = try LoopbackHTTPServer { req in
                if req.target == "/empty-204" {
                    return ServerResponsePlan(statusCode: 204, reason: "No Content", headers: [:], chunks: [])
                }
                return ServerResponsePlan(chunks: [Data("{\"ok\":true}".utf8)])
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let delegate = ManualForwardingDelegate(postHog: nil)
            delegate.onBeforeDidComplete = {
                enteredBeforeDidComplete.value = true
                _ = releaseDidComplete.wait(timeout: .now() + 5)
            }
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            session.dataTask(with: URLRequest(url: server.url("/empty-204"))).resume()
            await waitUntil(timeout: 5) { enteredBeforeDidComplete.value }
            #expect(enteredBeforeDidComplete.value)

            _ = try await performDataTask(URLRequest(url: server.url("/concurrent")))
            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/concurrent") == true }
            }
            releaseDidComplete.signal()
            #expect(await delegate.waitForCompletion())

            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/empty-204") == true }
            }
            await settleAsyncCapture(sut)

            let empty204Records = networkRequests(from: snapshots).filter { ($0["name"] as? String)?.hasSuffix("/empty-204") == true }
            #expect(empty204Records.count == 1)
            #expect(empty204Records[0]["responseStatus"] as? Int == 204)
            #expect(empty204Records[0]["responseBody"] == nil)
            #expect(empty204Records[0]["duration"] != nil)
        }

        // MARK: - 4. Delegate & Static Forwarding Hooks

        @Test("PostHogURLSessionDelegate subclass with custom designated init calls super.init() cleanly")
        func delegateSubclassCustomDesignatedInitForwardsCallbacks() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Tagged": "yes"],
                    chunks: [Data("{\"tagged\":true}".utf8)]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let delegate = TaggedSessionDelegate(tag: "custom-tag")
            #expect(delegate.tag == "custom-tag")
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let task = session.dataTask(with: URLRequest(url: server.url("/tagged-init")))
            task.resume()
            #expect(await delegate.waitForCompletion())

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            await settleAsyncCapture(sut)

            let recorded = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/tagged-init") == true })
            #expect((recorded["responseHeaders"] as? [String: String])?["x-tagged"] == "yes")
            #expect(recorded["responseBody"] as? String == "{\"tagged\":true}")
            #expect(recorded["duration"] != nil)
        }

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

        @Test("URL credentials and fragments are stripped on timing-only and callback paths while outgoing request keeps them")
        func urlCredentialsStrippedInTelemetryOnly() async throws {
            let targetURL = URL(string: "https://ada:pw123@api.example.com/v1/items?page=2#frag-secret")!
            let expectedCleanURL = "https://api.example.com/v1/items?page=2"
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

            let (timingSut, timingSnapshots) = try makeSut()
            _ = try await performDataTask(URLRequest(url: targetURL))
            await waitUntil(timeout: 5) { !self.networkRequests(from: timingSnapshots).isEmpty }
            #expect(observedOutgoingURL.value == targetURL.absoluteString)
            #expect(networkRequests(from: timingSnapshots).first?["name"] as? String == expectedCleanURL)
            #expect(!serializedSnapshots(timingSnapshots).contains("pw123"))
            #expect(!serializedSnapshots(timingSnapshots).contains("frag-secret"))
            timingSut.close()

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
            #expect(observedCallbackURL.value == expectedCleanURL)
            #expect(networkRequests(from: callbackSnapshots).first?["name"] as? String == expectedCleanURL)
            #expect(!serializedSnapshots(callbackSnapshots).contains("pw123"))
            #expect(!serializedSnapshots(callbackSnapshots).contains("frag-secret"))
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

        // MARK: - 6. Scheme, WebSocket, Extended Header & Body Rules

        @Test("Non-http(s) and WebSocket upgrade requests are excluded without invoking mask callback")
        func nonHTTPAndWebSocketExcluded() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let callbackCalls = Counter()
            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    callbackCalls.increment()
                    return request
                }
            )
            defer { sut.close() }

            let dataURL = try #require(URL(string: "data:text/plain;base64,c2VjcmV0"))
            _ = try await performDataTask(dataURL)
            _ = try await URLSession.shared.postHogData(from: dataURL, postHog: sut)

            var wsRequest = URLRequest(url: server.url("/ws"))
            wsRequest.setValue("websocket", forHTTPHeaderField: "Upgrade")
            wsRequest.setValue("Upgrade", forHTTPHeaderField: "Connection")
            _ = try await performDataTask(wsRequest)
            _ = try await URLSession.shared.postHogData(for: wsRequest, postHog: sut)

            await settleAsyncCapture(sut)
            #expect(networkRequests(from: snapshots).isEmpty)
            #expect(callbackCalls.value == 0)
        }

        @Test("Extended mobile sensitive headers are redacted while non-sensitive location variants remain")
        func extendedMobileSensitiveHeaders() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    statusCode: 302,
                    reason: "Found",
                    headers: [
                        "Location": "myapp://callback?code=abc#access_token=xyz",
                        "Content-Location": "/v1/item",
                        "X-Geo-Location": "EU",
                    ],
                    chunks: []
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let noRedirectDelegate = NoRedirectDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: noRedirectDelegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            var request = URLRequest(url: server.url("/oauth"))
            request.setValue("appcheck-tok", forHTTPHeaderField: "X-Firebase-AppCheck")
            request.setValue("jwt-tok", forHTTPHeaderField: "X-JWT")
            request.setValue("jwt-assert", forHTTPHeaderField: "X-JWT-Assertion")
            request.setValue("home", forHTTPHeaderField: "X-User-Location")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")

            _ = try await performDataTask(request, session: session)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            let reqHeaders = try #require(recorded["requestHeaders"] as? [String: String])
            let respHeaders = try #require(recorded["responseHeaders"] as? [String: String])
            #expect(reqHeaders["x-firebase-appcheck"] == "redacted")
            #expect(reqHeaders["x-jwt"] == "redacted")
            #expect(reqHeaders["x-jwt-assertion"] == "redacted")
            #expect(reqHeaders["x-user-location"] == "home")
            #expect(reqHeaders["content-type"] == "application/json")
            #expect(respHeaders["location"] == "redacted")
            #expect(respHeaders["content-location"] == "/v1/item")
            #expect(respHeaders["x-geo-location"] == "EU")
        }

        @Test("Step 1-4 precedence: binary before deny list, deny list before size limit, empty omitted")
        func bodyStepPrecedenceAndEmptyOmission() async throws {
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            stub(condition: isHost("www.google-analytics.com")) { _ in
                HTTPStubsResponse(
                    data: Data([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]),
                    statusCode: 200,
                    headers: ["Content-Type": "image/gif"]
                )
            }
            stub(condition: isHost("api.segment.io")) { _ in
                HTTPStubsResponse(
                    data: Data("{\"ok\":true}".utf8),
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            _ = try await performDataTask(URLRequest(url: URL(string: "https://www.google-analytics.com/g/collect")!))

            var largeDenied = URLRequest(url: URL(string: "https://API.SEGMENT.IO/v1/batch")!)
            largeDenied.httpMethod = "POST"
            largeDenied.setValue("application/json", forHTTPHeaderField: "Content-Type")
            largeDenied.setValue("5000000", forHTTPHeaderField: "Content-Length")
            largeDenied.httpBody = Data("{\"a\":1}".utf8)
            _ = try await performDataTask(largeDenied)

            var emptyDenied = URLRequest(url: URL(string: "https://api.segment.io/v1/batch-empty")!)
            emptyDenied.httpMethod = "POST"
            emptyDenied.setValue("application/json", forHTTPHeaderField: "Content-Type")
            emptyDenied.setValue("0", forHTTPHeaderField: "Content-Length")
            _ = try await performDataTask(emptyDenied)

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 3 }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            #expect(byPath["/g/collect"]?["requestBody"] == nil)
            #expect(byPath["/g/collect"]?["responseBody"] == nil)
            #expect(byPath["/v1/batch"]?["requestBody"] as? String == "api.segment.io is in deny list")
            #expect(byPath["/v1/batch"]?["responseBody"] as? String == "api.segment.io is in deny list")
            #expect(byPath["/v1/batch-empty"]?["requestBody"] == nil)
            #expect(byPath["/v1/batch-empty"]?["responseBody"] as? String == "api.segment.io is in deny list")
        }

        @Test("Compressed request bodies and invalid UTF-8 response bodies are omitted")
        func compressedRequestAndInvalidUTF8ResponseOmitted() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [Data([0xFF, 0xFE, 0x80])]
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            var request = URLRequest(url: server.url("/raw"))
            request.httpMethod = "POST"
            request.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Data("{\"password\":\"secret\"}".utf8).gzipped()

            _ = try await performDataTask(request)
            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }

            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["requestBody"] == nil)
            #expect(recorded["responseBody"] == nil)
            #expect(!serializedSnapshots(snapshots).contains("\u{FFFD}"))
        }

        @Test("Protobuf, ConnectRPC, gRPC, and control-char bodies are omitted while normal UTF-8 JSON is kept verbatim")
        func protobufAndControlCharacterBodies() async throws {
            let validJSON = "{\r\n\t\"note\": \"café\"\n}"
            let connectBytes = Data("\n+dGhpc2lzYXJlZnJlc2h0b2tlbnZhbHVlZm9yYWRh-_Q".utf8)
            let server = try LoopbackHTTPServer { req in
                switch req.target {
                case "/proto":
                    return ServerResponsePlan(headers: ["Content-Type": "application/grpc+proto"], chunks: [Data("hello-proto".utf8)])
                case "/grpc-web":
                    return ServerResponsePlan(headers: ["Content-Type": "application/grpc-web"], chunks: [Data("hello-proto".utf8)])
                case "/vnd-proto":
                    return ServerResponsePlan(headers: ["Content-Type": "application/grpc"], chunks: [Data("hello-proto".utf8)])
                case "/connect-proto":
                    return ServerResponsePlan(headers: ["Content-Type": "application/connect+proto"], chunks: [connectBytes])
                case "/legacy-proto":
                    return ServerResponsePlan(headers: ["Content-Type": "application/x-google-protobuf"], chunks: [Data("hello-proto".utf8)])
                case "/login-proto":
                    return ServerResponsePlan(headers: ["Content-Type": "application/json"], chunks: [Data(validJSON.utf8)])
                default:
                    return ServerResponsePlan()
                }
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let cases: [(String, String?, Data)] = [
                ("/proto", "application/x-protobuf", Data("hello-proto".utf8)),
                ("/grpc-web", "application/protobuf", Data("hello-proto".utf8)),
                ("/vnd-proto", "application/vnd.google.protobuf", Data("hello-proto".utf8)),
                ("/connect-proto", "application/proto", connectBytes),
                ("/legacy-proto", "application/x-google-protobuf", Data("hello-proto".utf8)),
                ("/login-proto", nil, data(fromHex: "0a0f616461406578616d706c652e636f6d121568756e746572322d636f72726563742d686f727365")),
            ]

            for (path, contentType, body) in cases {
                var request = URLRequest(url: server.url(path))
                request.httpMethod = "POST"
                if let contentType {
                    request.setValue(contentType, forHTTPHeaderField: "Content-Type")
                }
                request.httpBody = body
                _ = try await performDataTask(request)
            }

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == cases.count }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            for (path, _, _) in cases {
                #expect(byPath[path]?["requestBody"] == nil)
                if path != "/login-proto" {
                    #expect(byPath[path]?["responseBody"] == nil)
                }
            }
            #expect(byPath["/login-proto"]?["responseBody"] as? String == validJSON)
            let serialized = serializedSnapshots(snapshots)
            #expect(!serialized.contains("hello-proto"))
            #expect(!serialized.contains("dGhpc2lzYXJlZnJlc2h0b2tlbnZhbHVlZm9yYWRh-_Q"))
        }

        @Test("Transparently decompressed gzip response reads past compressed Content-Length and scrubs body")
        func transparentlyDecompressedResponseWaitsForEOF() async throws {
            let chunk1 = "{\"items\":[\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"],"
            let chunk2 = "\"password\":\"secret\"}"
            let decompressed = Data((chunk1 + chunk2).utf8)
            let compressed = try decompressed.gzipped()
            #expect(compressed.count < chunk1.utf8.count)

            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: [
                        "Content-Type": "application/json",
                        "Content-Encoding": "gzip",
                    ],
                    chunks: [compressed],
                    declaredContentLength: compressed.count
                )
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let delegate = CapturingSessionDelegate(postHog: sut)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            session.dataTask(with: URLRequest(url: server.url("/gzip-json"))).resume()
            #expect(await delegate.waitForCompletion())
            #expect(delegate.receivedData == decompressed)

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["responseBody"] as? String == "[SessionRecording] Response body redacted as might contain: password")
        }

        @Test("postHogData rethrows transport error unchanged and records timing without status, transferSize, or body")
        func postHogDataRethrowsTransportErrorUnchanged() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(dropConnectionBeforeResponse: true)
            }
            defer { server.stop() }
            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            var caughtError: URLError?
            do {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/drop")), postHog: sut)
            } catch let error as URLError {
                caughtError = error
            }
            #expect(caughtError != nil)

            await waitUntil(timeout: 5) { !self.networkRequests(from: snapshots).isEmpty }
            let recorded = try #require(networkRequests(from: snapshots).first)
            #expect(recorded["duration"] != nil)
            #expect(recorded["responseStatus"] == nil)
            #expect(recorded["transferSize"] == nil)
            #expect(recorded["responseBody"] == nil)
        }

        @Test("Default scrubber redacts Mastercard 2-series and preserves deny-list and size markers without callback")
        func mastercardTwoSeriesAndMarkersWithoutCallback() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/mc2" {
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("{\"pan\":\"2223 0031 2200 3222\"}".utf8)]
                    )
                }
                return ServerResponsePlan()
            }
            defer { server.stop() }
            stub(condition: isHost("auth.segment.io")) { _ in
                HTTPStubsResponse(
                    data: Data("{\"ok\":true}".utf8),
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("large-no-cb.example.test")) { _ in
                HTTPStubsResponse(
                    data: Data("{\"small\":true}".utf8),
                    statusCode: 200,
                    headers: ["Content-Type": "application/json", "Content-Length": "5000000"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true, maskCallback: nil)
            defer { sut.close() }

            var mc2Request = URLRequest(url: server.url("/mc2"))
            mc2Request.httpMethod = "POST"
            mc2Request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            mc2Request.httpBody = Data("{\"pan\":\"2223003122003222\"}".utf8)
            _ = try await performDataTask(mc2Request)

            var denyRequest = URLRequest(url: URL(string: "https://auth.segment.io/v1/batch")!)
            denyRequest.httpMethod = "POST"
            denyRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            denyRequest.httpBody = Data("{\"event\":\"track\"}".utf8)
            _ = try await performDataTask(denyRequest)

            _ = try await performDataTask(URLRequest(url: URL(string: "https://large-no-cb.example.test/ssn")!))

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 3 }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            #expect(byPath["/mc2"]?["requestBody"] as? String == "[SessionRecording] Request body redacted")
            #expect(byPath["/mc2"]?["responseBody"] as? String == "[SessionRecording] Response body redacted")
            #expect(byPath["/v1/batch"]?["requestBody"] as? String == "auth.segment.io is in deny list")
            #expect(byPath["/v1/batch"]?["responseBody"] as? String == "auth.segment.io is in deny list")
            #expect(byPath["/ssn"]?["responseBody"] as? String == PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
        }

        // MARK: - 7. Continuous Replay-Active Gating & Mid-Stream Transitions

        @Test("Mid-stream /flags payload flags are ignored while /config disabling recordBody drops responseBody")
        func midStreamFlagsIgnoredAndConfigDisablesBody() async throws {
            let releaseSecondChunk = DispatchSemaphore(value: 0)
            defer { releaseSecondChunk.signal() }
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"part\":1,".utf8), Data("\"done\":true}".utf8)],
                    chunked: true,
                    waitBeforeSecondChunk: releaseSecondChunk
                )
            }
            defer { server.stop() }

            stub(condition: isHost("ph.example.test") && pathStartsWith("/flags")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "flags": [:],
                        "errorsWhileComputingFlags": false,
                        "sessionRecording": [
                            "networkPayloadCapture": [
                                "recordHeaders": false,
                                "recordBody": false,
                            ],
                        ],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("ph.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": true,
                                "recordBody": false,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            let (sut, snapshots) = try makeSut(
                host: "https://ph.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            await withCheckedContinuation { continuation in
                sut.reloadFeatureFlags { _ in continuation.resume() }
            }
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordHeaders == true)
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordBody == true)

            let delegate = CapturingSessionDelegate(postHog: sut)
            delegate.onFirstChunk = {
                sut.remoteConfig?.reloadRemoteConfig { _ in
                    DispatchQueue.main.async {
                        releaseSecondChunk.signal()
                    }
                }
            }
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            var request = URLRequest(url: server.url("/stream"))
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            session.dataTask(with: request).resume()
            #expect(await delegate.waitForCompletion())

            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/stream") == true }
            }
            let streamRecord = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/stream") == true })
            #expect((streamRecord["requestHeaders"] as? [String: String])?["accept"] == "application/json")
            #expect(streamRecord["responseBody"] == nil)
        }

        @Test("Mid-flight /config enabling recordHeaders and recordBody leaves in-flight requests without payloads")
        func midFlightConfigEnableDoesNotFabricatePayloads() async throws {
            let arrived = Counter()
            let releaseDataTask = DispatchSemaphore(value: 0)
            let releasePostHogData = DispatchSemaphore(value: 0)
            defer {
                releaseDataTask.signal()
                releasePostHogData.signal()
            }
            let server = try LoopbackHTTPServer { req in
                arrived.increment()
                if req.target == "/mid-enable-data-task" {
                    _ = releaseDataTask.wait(timeout: .now() + 5)
                } else if req.target == "/mid-enable-posthog-data" {
                    _ = releasePostHogData.wait(timeout: .now() + 5)
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Response": "1"],
                    chunks: [Data("{\"ok\":true}".utf8)]
                )
            }
            defer { server.stop() }

            let disabledRemoteConfig: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "networkPayloadCapture": [
                        "recordHeaders": false,
                        "recordBody": false,
                    ],
                ],
                "capturePerformance": ["network_timing": true],
            ]
            stub(condition: isHost("ph.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: self.fullRemoteConfig,
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            let (sut, snapshots) = try makeSut(
                host: "https://ph.example.test",
                remoteConfig: disabledRemoteConfig,
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordHeaders == false)
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordBody == false)

            var dataTaskReq = URLRequest(url: server.url("/mid-enable-data-task"))
            dataTaskReq.httpMethod = "POST"
            dataTaskReq.setValue("1", forHTTPHeaderField: "X-Custom")
            dataTaskReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            dataTaskReq.httpBody = Data("{\"mid\":true}".utf8)

            var postHogDataReq = URLRequest(url: server.url("/mid-enable-posthog-data"))
            postHogDataReq.httpMethod = "POST"
            postHogDataReq.setValue("1", forHTTPHeaderField: "X-Custom")
            postHogDataReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            postHogDataReq.httpBody = Data("{\"mid\":true}".utf8)

            let dataTask = Task { try await self.performDataTask(dataTaskReq) }
            let postHogTask = Task { try await URLSession.shared.postHogData(for: postHogDataReq, postHog: sut) }

            await waitUntil(timeout: 5) { arrived.value == 2 }
            await reloadRemoteConfigAndSettle(sut)
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordHeaders == true)
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordBody == true)
            releaseDataTask.signal()
            releasePostHogData.signal()
            _ = try await dataTask.value
            _ = try await postHogTask.value

            await waitUntil(timeout: 5) {
                let names = self.networkRequests(from: snapshots).compactMap { $0["name"] as? String }
                return names.contains { $0.hasSuffix("/mid-enable-data-task") }
                    && names.contains { $0.hasSuffix("/mid-enable-posthog-data") }
            }
            let byPath = Dictionary(uniqueKeysWithValues: networkRequests(from: snapshots).compactMap { record -> (String, [String: Any])? in
                guard let name = record["name"] as? String, let path = URL(string: name)?.path else { return nil }
                return (path, record)
            })

            for path in ["/mid-enable-data-task", "/mid-enable-posthog-data"] {
                let record = try #require(byPath[path])
                #expect(record["requestHeaders"] == nil)
                #expect(record["responseHeaders"] == nil)
                #expect(record["requestBody"] == nil)
                #expect(record["responseBody"] == nil)
            }
        }

        @Test("Pre-activation request emits timing-only when linked flag activates before completion")
        func preActivationRequestOmitsHeadersAndBodies() async throws {
            let arrived = ValueBox(false)
            let releasePreActivation = DispatchSemaphore(value: 0)
            defer { releasePreActivation.signal() }
            let server = try LoopbackHTTPServer { req in
                if req.target == "/pre-activation" {
                    arrived.value = true
                    _ = releasePreActivation.wait(timeout: .now() + 5)
                    return ServerResponsePlan(chunks: [Data("{\"ready\":true}".utf8)])
                }
                return ServerResponsePlan(chunks: [Data("{\"ok\":true}".utf8)])
            }
            defer { server.stop() }

            let linkedFlagRemoteConfig: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "linkedFlag": "replay-gate",
                    "networkPayloadCapture": [
                        "recordHeaders": true,
                        "recordBody": true,
                    ],
                ],
                "capturePerformance": ["network_timing": true],
            ]
            let (sut, snapshots) = try makeSut(
                remoteConfig: linkedFlagRemoteConfig,
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                expectActive: false
            )
            defer { sut.close() }
            #expect(!sut.sessionReplayNetworkCaptureState().explicitlyStopped)

            var preReq = URLRequest(url: server.url("/pre-activation"))
            preReq.httpMethod = "POST"
            preReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            preReq.httpBody = Data("{\"pre\":true}".utf8)
            let preTask = Task {
                try await URLSession.shared.postHogData(for: preReq, postHog: sut)
            }

            await waitUntil(timeout: 5) { arrived.value }
            sut.remoteConfig?.setSessionReplayFlagActiveForTesting(true)
            sut.getReplayIntegration()?.applyRemoteConfig(remoteConfig: sut.remoteConfig?.getRemoteConfig())
            await waitUntil(timeout: 5) { sut.isSessionReplayActive() }
            releasePreActivation.signal()
            _ = try await preTask.value

            var afterReq = URLRequest(url: server.url("/after-activation"))
            afterReq.setValue("application/json", forHTTPHeaderField: "Accept")
            _ = try await URLSession.shared.postHogData(for: afterReq, postHog: sut)

            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/after-activation") == true }
            }
            await settleAsyncCapture(sut)

            let records = networkRequests(from: snapshots)
            if let preRecord = records.first(where: { ($0["name"] as? String)?.hasSuffix("/pre-activation") == true }) {
                #expect(preRecord["requestHeaders"] == nil)
                #expect(preRecord["responseHeaders"] == nil)
                #expect(preRecord["requestBody"] == nil)
                #expect(preRecord["responseBody"] == nil)
            }
            let afterRecord = try #require(records.first { ($0["name"] as? String)?.hasSuffix("/after-activation") == true })
            #expect((afterRecord["requestHeaders"] as? [String: String])?["accept"] == "application/json")
            #expect(afterRecord["responseBody"] as? String == "{\"ok\":true}")
        }

        @Test("Explicit stop before start, mid-stream explicit stop, and mid-stream remote disable drop requests")
        func stopAndRemoteDisableTransitionsDropRequests() async throws {
            let arrivedDuringStop = Counter()
            let releaseDuringStop = DispatchSemaphore(value: 0)
            let releaseDuringStopAsync = DispatchSemaphore(value: 0)
            let releaseMidStopChunk = DispatchSemaphore(value: 0)
            let releaseRemoteStopChunk = DispatchSemaphore(value: 0)
            defer {
                releaseDuringStop.signal()
                releaseDuringStopAsync.signal()
                releaseMidStopChunk.signal()
                releaseRemoteStopChunk.signal()
            }

            let server = try LoopbackHTTPServer { req in
                switch req.target {
                case "/during-stop":
                    arrivedDuringStop.increment()
                    _ = releaseDuringStop.wait(timeout: .now() + 5)
                    return ServerResponsePlan(chunks: [Data("{\"session\":\"tok\"}".utf8)])
                case "/during-stop-async":
                    arrivedDuringStop.increment()
                    _ = releaseDuringStopAsync.wait(timeout: .now() + 5)
                    return ServerResponsePlan(chunks: [Data("{\"session\":\"tok\"}".utf8)])
                case "/mid-stop":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("{\"part\":1,".utf8), Data("\"secret\":2}".utf8)],
                        chunked: true,
                        waitBeforeSecondChunk: releaseMidStopChunk
                    )
                case "/remote-stop":
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("{\"r\":1,".utf8), Data("\"secret\":3}".utf8)],
                        chunked: true,
                        waitBeforeSecondChunk: releaseRemoteStopChunk
                    )
                default:
                    return ServerResponsePlan(chunks: [Data("{\"ok\":true}".utf8)])
                }
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(
                host: "https://ph.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            // 1. Started during explicit stop (dataTask + postHogData).
            sut.stopSessionRecording()
            var stopReq = URLRequest(url: server.url("/during-stop"))
            stopReq.httpMethod = "POST"
            stopReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            stopReq.httpBody = Data("{\"pw\":\"secret\"}".utf8)
            var stopAsyncReq = URLRequest(url: server.url("/during-stop-async"))
            stopAsyncReq.httpMethod = "POST"
            stopAsyncReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
            stopAsyncReq.httpBody = Data("{\"pw\":\"secret\"}".utf8)
            let stopDataTask = Task { try await self.performDataTask(stopReq) }
            let stopAsyncTask = Task { try await URLSession.shared.postHogData(for: stopAsyncReq, postHog: sut) }
            await waitUntil(timeout: 5) { arrivedDuringStop.value == 2 }
            sut.startSessionRecording()
            await waitUntil(timeout: 5) { sut.isSessionReplayActive() }
            releaseDuringStop.signal()
            releaseDuringStopAsync.signal()
            _ = try await stopDataTask.value
            _ = try await stopAsyncTask.value

            // 2. Mid-stream explicit stop + restart.
            let midDelegate = CapturingSessionDelegate(postHog: sut)
            midDelegate.onFirstChunk = {
                sut.stopSessionRecording()
                sut.startSessionRecording()
                releaseMidStopChunk.signal()
            }
            let midSession = URLSession(configuration: .ephemeral, delegate: midDelegate, delegateQueue: nil)
            defer { midSession.finishTasksAndInvalidate() }
            var midReq = URLRequest(url: server.url("/mid-stop"))
            midReq.setValue("application/json", forHTTPHeaderField: "Accept")
            midSession.dataTask(with: midReq).resume()
            #expect(await midDelegate.waitForCompletion())

            // 3. Mid-stream remote sessionRecording: false -> true.
            let remoteDisableBox = ValueBox<Bool>(true)
            stub(condition: isHost("ph.example.test") && pathStartsWith("/array/")) { _ in
                if remoteDisableBox.value {
                    return HTTPStubsResponse(
                        jsonObject: [
                            "sessionRecording": false,
                            "capturePerformance": ["network_timing": true],
                        ],
                        statusCode: 200,
                        headers: ["Content-Type": "application/json"]
                    )
                }
                return HTTPStubsResponse(
                    jsonObject: self.fullRemoteConfig,
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            let remoteDelegate = CapturingSessionDelegate(postHog: sut)
            remoteDelegate.onFirstChunk = {
                Task {
                    remoteDisableBox.value = true
                    await self.reloadRemoteConfigAndSettle(sut)
                    await waitUntil(timeout: 5) { !sut.isSessionReplayActive() }
                    remoteDisableBox.value = false
                    await self.reloadRemoteConfigAndSettle(sut)
                    await waitUntil(timeout: 5) { sut.isSessionReplayActive() }
                    releaseRemoteStopChunk.signal()
                }
            }
            let remoteSession = URLSession(configuration: .ephemeral, delegate: remoteDelegate, delegateQueue: nil)
            defer { remoteSession.finishTasksAndInvalidate() }
            var remoteReq = URLRequest(url: server.url("/remote-stop"))
            remoteReq.setValue("application/json", forHTTPHeaderField: "Accept")
            remoteSession.dataTask(with: remoteReq).resume()
            #expect(await remoteDelegate.waitForCompletion())

            // 4. Subsequent request after restart records headers & body.
            var afterReq = URLRequest(url: server.url("/after-restart"))
            afterReq.setValue("application/json", forHTTPHeaderField: "Accept")
            _ = try await performDataTask(afterReq)

            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/after-restart") == true }
            }
            await settleAsyncCapture(sut)

            let serialized = serializedSnapshots(snapshots)
            #expect(!serialized.contains("/during-stop"))
            #expect(!serialized.contains("/during-stop-async"))
            #expect(!serialized.contains("/mid-stop"))
            #expect(!serialized.contains("/remote-stop"))
            let afterRecord = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/after-restart") == true })
            #expect((afterRecord["requestHeaders"] as? [String: String])?["accept"] == "application/json")
            #expect(afterRecord["responseBody"] as? String == "{\"ok\":true}")
        }

        // MARK: - 8. Off-Path Background Queue & Bounded Caps

        @Test("Slow maskCapturedNetworkRequest does not block app calls and re-checks gates on return")
        func slowMaskCallbackOffPathAndRechecksGates() async throws {
            let oneMBBody = Data("{\"pad\":\"".utf8) + Data(repeating: 0x61, count: 999_990) + Data("\"}".utf8)
            #expect(oneMBBody.count == PostHogNetworkPayloadCleaner.maxBodySizeBytes)

            let server = try LoopbackHTTPServer { req in
                if req.target == "/slow-ok" {
                    return ServerResponsePlan(headers: ["Content-Type": "application/json"], chunks: [oneMBBody])
                }
                return ServerResponsePlan()
            }
            defer { server.stop() }

            let recordBodyFlag = ValueBox(true)
            stub(condition: isHost("ph.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": true,
                                "recordBody": recordBodyFlag.value,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            defer { HTTPStubs.removeAllStubs() }

            let gates: [String: CallbackGate] = [
                "/slow-ok": CallbackGate(),
                "/slow-payload-off": CallbackGate(),
                "/slow-stopped": CallbackGate(),
                "/slow-restarted": CallbackGate(),
            ]
            defer { gates.values.forEach { $0.release() } }

            let (sut, snapshots) = try makeSut(
                host: "https://ph.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    if let path = URL(string: request.url)?.path, let gate = gates[path] {
                        gate.waitWhileHeld()
                    }
                    return request
                }
            )
            defer { sut.close() }

            // Gate 1: app request returns immediately while callback blocks; delivered after release.
            let gate1 = try #require(gates["/slow-ok"])
            let (slowOkData, _) = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/slow-ok")), postHog: sut)
            #expect(slowOkData.count == PostHogNetworkPayloadCleaner.maxBodySizeBytes)
            await waitUntil(timeout: 5) { gate1.didEnter }
            await drainReplayQueue()
            #expect(!networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/slow-ok") == true })
            gate1.release()
            await settleAsyncCapture(sut)
            let slowOkRecord = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/slow-ok") == true })
            #expect((slowOkRecord["responseBody"] as? String)?.utf8.count == PostHogNetworkPayloadCleaner.maxBodySizeBytes)

            // Gate 2: remote recordBody flips false while blocked inside callback.
            let gate2 = try #require(gates["/slow-payload-off"])
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/slow-payload-off")), postHog: sut)
            await waitUntil(timeout: 5) { gate2.didEnter }
            recordBodyFlag.value = false
            await reloadRemoteConfigAndSettle(sut)
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordBody == false)
            gate2.release()
            await settleAsyncCapture(sut)
            let slowPayloadOffRecord = try #require(
                networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/slow-payload-off") == true }
            )
            #expect(slowPayloadOffRecord["responseBody"] == nil)

            // Gate 3: stopSessionRecording() while blocked inside callback drops record.
            recordBodyFlag.value = true
            await reloadRemoteConfigAndSettle(sut)
            #expect(sut.sessionReplayNetworkCaptureState().remoteRecordBody == true)
            let gate3 = try #require(gates["/slow-stopped"])
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/slow-stopped")), postHog: sut)
            await waitUntil(timeout: 5) { gate3.didEnter }
            sut.stopSessionRecording()
            gate3.release()
            await settleAsyncCapture(sut)
            #expect(!serializedSnapshots(snapshots).contains("/slow-stopped"))

            // Gate 4: stopSessionRecording() + startSessionRecording() while blocked drops record.
            sut.startSessionRecording()
            await waitUntil(timeout: 5) { sut.isSessionReplayActive() }
            let gate4 = try #require(gates["/slow-restarted"])
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/slow-restarted")), postHog: sut)
            await waitUntil(timeout: 5) { gate4.didEnter }
            sut.stopSessionRecording()
            sut.startSessionRecording()
            gate4.release()
            await settleAsyncCapture(sut)
            #expect(!serializedSnapshots(snapshots).contains("/slow-restarted"))
        }

        @Test("Concurrent burst of 100 timing-only delegate requests records all 100 without hitting 32-record cap")
        func concurrentTimingOnlyDelegateBurstRecordsAll100() async throws {
            stub(condition: isHost("burst.example.test")) { _ in
                HTTPStubsResponse(data: Data("{\"ok\":true}".utf8), statusCode: 200, headers: ["Content-Type": "application/json"])
            }
            let timingOnlyRemote: [String: Any] = [
                "sessionRecording": [
                    "endpoint": "/s/",
                    "networkPayloadCapture": [
                        "recordHeaders": false,
                        "recordBody": false,
                    ],
                ],
                "capturePerformance": [
                    "network_timing": true,
                ],
            ]
            let (sut, snapshots) = try makeSut(
                remoteConfig: timingOnlyRemote,
                captureNetworkHeaders: false,
                captureNetworkBodies: false,
                maskCallback: nil
            )
            defer { sut.close() }

            let taskCount = 100
            let lock = NSLock()
            var heldCompletions: [(URLSessionTask, Error?)] = []

            final class BurstDelegate: NSObject, URLSessionDataDelegate {
                let onComplete: (URLSessionTask, Error?) -> Void

                init(onComplete: @escaping (URLSessionTask, Error?) -> Void) {
                    self.onComplete = onComplete
                }

                func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
                    PostHogURLSessionDelegate.didReceive(data: data, for: dataTask)
                }

                func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                    onComplete(task, error)
                }
            }

            let delegate = BurstDelegate { task, error in
                lock.withLock {
                    heldCompletions.append((task, error))
                }
            }
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            for index in 1 ... taskCount {
                let url = try #require(URL(string: "https://burst.example.test/req-\(index)"))
                session.dataTask(with: URLRequest(url: url)).resume()
            }

            await waitUntil(timeout: 10) { lock.withLock { heldCompletions.count == taskCount } }

            let completions = lock.withLock { heldCompletions }
            #expect(completions.count == taskCount)

            DispatchQueue.concurrentPerform(iterations: completions.count) { index in
                let item = completions[index]
                PostHogURLSessionDelegate.didComplete(task: item.0, error: item.1, postHog: sut)
            }

            await waitUntil(timeout: 10) { self.networkRequests(from: snapshots).count == taskCount }
            await settleAsyncCapture(sut)

            let recorded = networkRequests(from: snapshots)
            #expect(recorded.count == taskCount)
            #expect(recorded.allSatisfy { $0["requestHeaders"] == nil && $0["responseHeaders"] == nil && $0["requestBody"] == nil && $0["responseBody"] == nil })
        }

        @Test("Timing-only records bypass 32-record cap while cap is saturated by in-flight body records")
        func timingOnlyRecordsBypass32RecordCapWhileCapSaturated() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target.hasPrefix("/timing-") {
                    return ServerResponsePlan(statusCode: 204, reason: "No Content", headers: [:], chunks: [])
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"ok":true}"#.utf8)]
                )
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: false,
                captureNetworkBodies: true,
                maskCallback: nil
            )
            defer { sut.close() }

            let replayQueue = PostHogReplayIntegration.dispatchQueue
            var isSuspended = true
            replayQueue.suspend()
            defer {
                if isSuspended {
                    replayQueue.resume()
                }
            }

            for index in 1 ... 32 {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/body-\(index)")), postHog: sut)
                await sut.drainNetworkPostCopyQueueForTesting()
            }

            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/body-overflow")), postHog: sut)
            await sut.drainNetworkPostCopyQueueForTesting()

            for index in 1 ... 40 {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/timing-\(index)")), postHog: sut)
                await sut.drainNetworkPostCopyQueueForTesting()
            }

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            let recorded = networkRequests(from: snapshots)
            let bodyRecords = recorded.filter { ($0["name"] as? String)?.contains("/body-") == true }
            let timingRecords = recorded.filter { ($0["name"] as? String)?.contains("/timing-") == true }
            #expect(bodyRecords.count == 32)
            #expect(!recorded.contains { ($0["name"] as? String)?.hasSuffix("/body-overflow") == true })
            #expect(timingRecords.count == 40)
            #expect(timingRecords.allSatisfy { $0["requestHeaders"] == nil && $0["responseHeaders"] == nil && $0["requestBody"] == nil && $0["responseBody"] == nil })
        }

        @Test("Timing-only queue is bounded by high-water cap and headers-only records count toward 32-record cap")
        func timingOnlyQueueBoundedByHighWaterCapAndHeadersCountToward32Cap() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }

            let gate1 = CallbackGate()
            defer { gate1.release() }
            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: false,
                maskCallback: { request in
                    if request.url.hasSuffix("/timing-gate") {
                        gate1.waitWhileHeld()
                    }
                    return request
                }
            )
            defer { sut.close() }

            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/timing-gate")), postHog: sut)
            await waitUntil(timeout: 5) { gate1.didEnter }

            sut.config.sessionReplayConfig.maskCapturedNetworkRequest = nil
            sut.config.sessionReplayConfig.captureNetworkHeaders = false
            sut.config.sessionReplayConfig.captureNetworkBodies = false

            let startState = sut.sessionReplayNetworkCaptureState()
            let sessionId = try #require(sut.sessionManager.getSessionId(readOnly: true))
            let totalTiming = PostHogReplayNetworkLifecycle.maxPendingTimingRecords + 5
            var acceptedTiming = 0
            var rejectedTiming = 0
            for index in 1 ... totalTiming {
                let url = try #require(URL(string: "https://cap.example.test/timing-\(index)"))
                let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: nil)
                let record = PostHogPendingNetworkRecord(
                    sample: NetworkSample(sessionId: sessionId, timeOrigin: Date(), url: url.absoluteString),
                    startState: startState,
                    requestURL: url,
                    rawRequestHeaders: nil,
                    requestContentType: nil,
                    requestBodyInput: .none,
                    response: response,
                    responseBodyInput: .none,
                    sawResponseBodyBytes: false,
                    error: nil
                )
                if sut.enqueueNetworkPostCopyRecord(record) {
                    acceptedTiming += 1
                } else {
                    rejectedTiming += 1
                }
            }
            #expect(acceptedTiming == PostHogReplayNetworkLifecycle.maxPendingTimingRecords)
            #expect(rejectedTiming == 5)

            gate1.release()
            await settleAsyncCapture(sut)

            let timingPaths = networkRequests(from: snapshots)
                .compactMap { ($0["name"] as? String).flatMap { URL(string: $0)?.path } }
                .filter { $0.hasPrefix("/timing-") && $0 != "/timing-gate" }
            #expect(timingPaths == (1 ... PostHogReplayNetworkLifecycle.maxPendingTimingRecords).map { "/timing-\($0)" })

            let gate2 = CallbackGate()
            defer { gate2.release() }
            sut.config.sessionReplayConfig.maskCapturedNetworkRequest = { request in
                if request.url.hasSuffix("/hdr-gate") {
                    gate2.waitWhileHeld()
                }
                return request
            }
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/hdr-gate")), postHog: sut)
            await waitUntil(timeout: 5) { gate2.didEnter }

            sut.config.sessionReplayConfig.maskCapturedNetworkRequest = nil
            sut.config.sessionReplayConfig.captureNetworkHeaders = true
            sut.config.sessionReplayConfig.captureNetworkBodies = false

            var acceptedHeaders = 0
            var rejectedHeaders = 0
            for index in 1 ... 35 {
                let url = try #require(URL(string: "https://cap.example.test/hdr-\(index)"))
                let response = HTTPURLResponse(url: url, statusCode: 204, httpVersion: "HTTP/1.1", headerFields: ["X-Test": "1"])
                let record = PostHogPendingNetworkRecord(
                    sample: NetworkSample(sessionId: sessionId, timeOrigin: Date(), url: url.absoluteString),
                    startState: startState,
                    requestURL: url,
                    rawRequestHeaders: ["Accept": "application/json"],
                    requestContentType: nil,
                    requestBodyInput: .none,
                    response: response,
                    responseBodyInput: .none,
                    sawResponseBodyBytes: false,
                    error: nil
                )
                if sut.enqueueNetworkPostCopyRecord(record) {
                    acceptedHeaders += 1
                } else {
                    rejectedHeaders += 1
                }
            }
            #expect(acceptedHeaders == PostHogReplayNetworkLifecycle.maxPendingRecords - 1)
            #expect(rejectedHeaders == 4)

            gate2.release()
            await settleAsyncCapture(sut)

            let headerPaths = networkRequests(from: snapshots)
                .compactMap { ($0["name"] as? String).flatMap { URL(string: $0)?.path } }
                .filter { $0.hasPrefix("/hdr-") && $0 != "/hdr-gate" }
            #expect(headerPaths == (1 ... (PostHogReplayNetworkLifecycle.maxPendingRecords - 1)).map { "/hdr-\($0)" })
        }

        @Test("Pending post-copy queue enforces 32-record cap without blocking app requests")
        func postCopyQueueRecordCountCap() async throws {
            let server = try LoopbackHTTPServer()
            defer { server.stop() }
            let firstGate = CallbackGate()
            defer { firstGate.release() }
            let entered = Counter()

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    if entered.incrementAndGet() == 1 {
                        firstGate.waitWhileHeld()
                    }
                    return request
                }
            )
            defer { sut.close() }

            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/cap-1")), postHog: sut)
            await waitUntil(timeout: 5) { firstGate.didEnter }

            for index in 2 ... 33 {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/cap-\(index)")), postHog: sut)
            }

            firstGate.release()
            await settleAsyncCapture(sut)
            #expect(networkRequests(from: snapshots).count == 32)
        }

        @Test("Pending post-copy queue enforces 16,000,000-byte cap without blocking app requests")
        func postCopyQueueByteCap() async throws {
            let oneMBBody = Data("{\"a\":\"".utf8) + Data(repeating: 0x61, count: 999_992) + Data("\"}".utf8)
            #expect(oneMBBody.count == PostHogNetworkPayloadCleaner.maxBodySizeBytes)

            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(headers: ["Content-Type": "application/json"], chunks: [oneMBBody])
            }
            defer { server.stop() }
            let firstGate = CallbackGate()
            defer { firstGate.release() }
            let entered = Counter()

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { request in
                    if entered.incrementAndGet() == 1 {
                        firstGate.waitWhileHeld()
                    }
                    return request
                }
            )
            defer { sut.close() }

            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/bytes-1")), postHog: sut)
            await waitUntil(timeout: 5) { firstGate.didEnter }

            for index in 2 ... 17 {
                let (data, _) = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/bytes-\(index)")), postHog: sut)
                #expect(data.count == PostHogNetworkPayloadCleaner.maxBodySizeBytes)
            }

            firstGate.release()
            await settleAsyncCapture(sut)
            #expect(networkRequests(from: snapshots).count == 16)
        }

        // MARK: - Review Fixes Group 1

        @Test("recordBody toggled off and back on while maskCallback blocks omits body")
        func recordBodyToggleWhileMaskBlockedOmitsBody() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Resp-1": "kept"],
                    chunks: [Data(#"{"hello":"value_1"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let remoteBodyFlag = ValueBox(true)
            stub(condition: isHost("ph1.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": true,
                                "recordBody": remoteBodyFlag.value,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }

            let gate = CallbackGate()
            defer { gate.release() }
            let maskSawBodyForP1 = ValueBox<String?>(nil)
            let p1MaskCount = Counter()
            let (sut, snapshots) = try makeSut(
                host: "https://ph1.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { req in
                    if req.url.hasSuffix("/p1"), p1MaskCount.incrementAndGet() == 1 {
                        maskSawBodyForP1.value = req.responseBody
                        gate.waitWhileHeld()
                    }
                    return req
                }
            )
            defer { sut.close() }

            let initialState = sut.sessionReplayNetworkCaptureState()
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/p1")), postHog: sut)
            await waitUntil(timeout: 5) { gate.didEnter }

            remoteBodyFlag.value = false
            await reloadRemoteConfigAndSettle(sut)
            let stateDuringOff = sut.sessionReplayNetworkCaptureState()

            remoteBodyFlag.value = true
            await reloadRemoteConfigAndSettle(sut)
            let stateAfterOn = sut.sessionReplayNetworkCaptureState()

            gate.release()
            await settleAsyncCapture(sut)

            let p1Req = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/p1") == true })
            #expect(maskSawBodyForP1.value != nil)
            #expect(stateDuringOff.remoteRecordBody == false)
            #expect(stateAfterOn.remoteRecordBody == true)
            #expect(stateAfterOn.bodyDisableGeneration == initialState.bodyDisableGeneration + 1)
            #expect(stateAfterOn.headersDisableGeneration == initialState.headersDisableGeneration)
            #expect(p1Req["responseBody"] == nil)
            #expect(p1Req["requestBody"] == nil)
            #expect(p1Req["responseHeaders"] != nil)
        }

        @Test("recordHeaders toggled off and back on while maskCallback blocks strips headers only")
        func recordHeadersToggleWhileMaskBlocked() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Resp-Hdr": "drop-me"],
                    chunks: [Data(#"{"hello":"keep_body"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let remoteHeadersFlag = ValueBox(true)
            stub(condition: isHost("ph1h.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": remoteHeadersFlag.value,
                                "recordBody": true,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }

            let gate = CallbackGate()
            defer { gate.release() }
            let entered = Counter()
            let (sut, snapshots) = try makeSut(
                host: "https://ph1h.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { req in
                    if req.url.hasSuffix("/p1h"), entered.incrementAndGet() == 1 {
                        gate.waitWhileHeld()
                    }
                    return req
                }
            )
            defer { sut.close() }

            let initialState = sut.sessionReplayNetworkCaptureState()
            var req = URLRequest(url: server.url("/p1h"))
            req.setValue("drop-me", forHTTPHeaderField: "X-Req-Hdr")
            _ = try await URLSession.shared.postHogData(for: req, postHog: sut)
            await waitUntil(timeout: 5) { gate.didEnter }

            remoteHeadersFlag.value = false
            await reloadRemoteConfigAndSettle(sut)
            remoteHeadersFlag.value = true
            await reloadRemoteConfigAndSettle(sut)
            let stateAfterOn = sut.sessionReplayNetworkCaptureState()

            gate.release()
            await settleAsyncCapture(sut)

            let p1hReq = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/p1h") == true })
            #expect(stateAfterOn.headersDisableGeneration == initialState.headersDisableGeneration + 1)
            #expect(stateAfterOn.bodyDisableGeneration == initialState.bodyDisableGeneration)
            #expect(p1hReq["requestHeaders"] == nil)
            #expect(p1hReq["responseHeaders"] == nil)
            #expect((p1hReq["responseBody"] as? String)?.contains("keep_body") == true)
        }

        @Test("URLSessionInterceptor drops retained headers and bodies after disable generation advances")
        func interceptorDropsPayloadsAfterDisableGenerationChanges() async throws {
            let startState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true,
                headersDisableGeneration: 0,
                bodyDisableGeneration: 0
            )
            let toggledBackOnState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true,
                headersDisableGeneration: 1,
                bodyDisableGeneration: 1
            )
            let currentBox = ValueBox(startState)
            let captured = ValueBox<[PostHogPendingNetworkRecord]>([])
            let interceptor = URLSessionInterceptor(
                getStartState: { startState },
                getCurrentState: { currentBox.value },
                shouldCaptureHeaders: { $0.remoteRecordHeaders },
                shouldCaptureBodies: { $0.remoteRecordBody },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { record in
                    var items = captured.value
                    items.append(record)
                    captured.value = items
                },
                getSessionId: { _ in "session-gen" }
            )

            let url = try #require(URL(string: "https://example.test/gen"))
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("secret", forHTTPHeaderField: "X-Custom")
            request.httpBody = Data(#"{"req":"secret"}"#.utf8)

            // Completion path
            let completionTask = URLSession.shared.dataTask(with: request)
            interceptor.taskCreated(task: completionTask, hasCompletionHandler: true)
            await interceptor.drainForTesting()
            currentBox.value = toggledBackOnState
            interceptor.taskCompleted(
                task: completionTask,
                responseData: Data(#"{"resp":"secret"}"#.utf8),
                error: nil,
                isDownloadTask: false
            )
            await interceptor.drainForTesting()

            // Delegate path
            let delegateTask = URLSession.shared.dataTask(with: request)
            interceptor.taskCreated(task: delegateTask, hasCompletionHandler: false)
            await interceptor.drainForTesting()
            interceptor.didReceive(data: Data(#"{"chunk":"secret"}"#.utf8), for: delegateTask)
            await interceptor.drainForTesting()
            interceptor.didComplete(task: delegateTask, error: nil)
            await interceptor.drainForTesting()

            #expect(captured.value.count == 2)
            for record in captured.value {
                #expect(record.rawRequestHeaders == nil)
                #expect(record.requestContentType == nil)
                #expect(record.requestBodyInput == .none)
                #expect(record.responseBodyInput == .none)
                #expect(record.sawResponseBodyBytes == false)
            }
        }

        @Test("Remote headers and bodies disabled while replay dispatchQueue is suspended strips payloads")
        func remoteDisableWhileReplayDispatchQueueSuspendedStripsPayloads() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Resp-Custom": "resp-val-3"],
                    chunks: [Data(#"{"body_payload_3":"leaked"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let remoteEnabled = ValueBox(true)
            stub(condition: isHost("ph3.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": remoteEnabled.value,
                                "recordBody": remoteEnabled.value,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }

            let (sut, snapshots) = try makeSut(
                host: "https://ph3.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            // Resolve the opening remote config first so this verifies mid-session stripping independently of opening-buffer eviction.
            await reloadRemoteConfigAndSettle(sut)

            let replayQueue = PostHogReplayIntegration.dispatchQueue
            var isSuspended = true
            replayQueue.suspend()
            defer {
                if isSuspended {
                    replayQueue.resume()
                }
            }

            var req = URLRequest(url: server.url("/p3"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("req-val-3", forHTTPHeaderField: "X-Req-Custom")
            req.httpBody = Data(#"{"req_payload_3":"leaked"}"#.utf8)
            _ = try await URLSession.shared.postHogData(for: req, postHog: sut)

            // Wait for postCopyQueue to finish processItem and enqueue captureReplayNetworkEvents onto suspended replayQueue.
            await sut.drainNetworkPostCopyQueueForTesting()

            remoteEnabled.value = false
            await reloadRemoteConfigAndSettle(sut)
            let stateAfterDisable = sut.sessionReplayNetworkCaptureState()

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            let emitted = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/p3") == true })
            #expect(stateAfterDisable.remoteRecordHeaders == false)
            #expect(stateAfterDisable.remoteRecordBody == false)
            #expect(emitted["requestHeaders"] == nil)
            #expect(emitted["responseHeaders"] == nil)
            #expect(emitted["requestBody"] == nil)
            #expect(emitted["responseBody"] == nil)
        }

        @Test("Wrapper network record revalidates disable generations and stop on replay dispatchQueue")
        func wrapperRecordRevalidatedOnReplayDispatchQueue() async throws {
            let remoteEnabled = ValueBox(true)
            stub(condition: isHost("ph3w.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": remoteEnabled.value,
                                "recordBody": remoteEnabled.value,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }

            let (sut, snapshots) = try makeSut(
                host: "https://ph3w.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            await reloadRemoteConfigAndSettle(sut)
            let startState = sut.sessionReplayNetworkCaptureState()
            let replayQueue = PostHogReplayIntegration.dispatchQueue

            // Case A: toggle true -> false -> true while queued on suspended replay dispatchQueue.
            var isSuspended = true
            replayQueue.suspend()
            defer {
                if isSuspended {
                    replayQueue.resume()
                }
            }

            let queuedItem: [String: Any] = [
                "name": "https://api.example.test/wrapper-toggle",
                "requestHeaders": ["x-test": "drop"],
                "responseHeaders": ["x-resp": "drop"],
                "requestBody": #"{"req":"drop"}"#,
                "responseBody": #"{"resp":"drop"}"#,
            ]
            #expect(sut.captureWrapperReplayNetworkRecord(
                queuedItem,
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration
            ))

            remoteEnabled.value = false
            await reloadRemoteConfigAndSettle(sut)
            remoteEnabled.value = true
            await reloadRemoteConfigAndSettle(sut)

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            let toggleRecord = try #require(
                networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/wrapper-toggle") == true }
            )
            #expect(toggleRecord["requestHeaders"] == nil)
            #expect(toggleRecord["responseHeaders"] == nil)
            #expect(toggleRecord["requestBody"] == nil)
            #expect(toggleRecord["responseBody"] == nil)

            // Case B: stopSessionRecording() while queued on suspended replay dispatchQueue drops the record.
            let stopState = sut.sessionReplayNetworkCaptureState()
            isSuspended = true
            replayQueue.suspend()
            let droppedItem: [String: Any] = [
                "name": "https://api.example.test/wrapper-stopped",
                "responseBody": #"{"resp":"drop"}"#,
            ]
            #expect(sut.captureWrapperReplayNetworkRecord(
                droppedItem,
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: stopState.replayActivationGeneration,
                startStopGeneration: stopState.stopGeneration,
                startLifecycleGeneration: stopState.lifecycleGeneration
            ))
            sut.stopSessionRecording()

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            #expect(!networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/wrapper-stopped") == true })
        }

        @Test("Concurrent reconcileReplayNetworkLifecycle vs stopSessionRecording preserves explicitlyStopped")
        func reconcileConcurrentWithExplicitStopPreservesExplicitlyStopped() async throws {
            let (sut, _) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            let iterations = 400
            var staleExplicitlyStoppedFalse = 0
            var staleReplayActiveTrue = 0
            let workerQueue = DispatchQueue(label: "test.replay.reconcile-stop.worker", attributes: .concurrent)

            for _ in 0 ..< iterations {
                sut.startSessionRecording()
                #expect(sut.isSessionReplayActive())

                let startGate = DispatchSemaphore(value: 0)
                let group = DispatchGroup()

                group.enter()
                workerQueue.async {
                    startGate.wait()
                    for _ in 0 ..< 5 {
                        sut.reconcileReplayNetworkLifecycle()
                    }
                    group.leave()
                }

                group.enter()
                workerQueue.async {
                    startGate.wait()
                    sut.stopSessionRecording()
                    group.leave()
                }

                startGate.signal()
                startGate.signal()
                group.wait()

                let stateImmediate = sut.sessionReplayNetworkCaptureState()
                if !stateImmediate.explicitlyStopped {
                    staleExplicitlyStoppedFalse += 1
                }
                if stateImmediate.replayActive {
                    staleReplayActiveTrue += 1
                }
            }

            #expect(staleExplicitlyStoppedFalse == 0)
            #expect(staleReplayActiveTrue == 0)
        }

        @Test("34 x 950KB requests respect 32-record / 16MB cap while replay dispatchQueue is stalled")
        func postCopyCapsHoldWhileReplayQueueStalled() async throws {
            let bodyPayload = String(repeating: "a", count: 950_000)
            let bodyData = Data(bodyPayload.utf8)
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [bodyData]
                )
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            let replayQueue = PostHogReplayIntegration.dispatchQueue
            var isSuspended = true
            replayQueue.suspend()
            defer {
                if isSuspended {
                    replayQueue.resume()
                }
            }

            for index in 1 ... 34 {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/big-\(index)")), postHog: sut)
                await sut.drainNetworkPostCopyQueueForTesting()
            }

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            let reqs = networkRequests(from: snapshots)
            let totalBodyBytes = reqs.reduce(0) { acc, item in
                acc + ((item["responseBody"] as? String)?.utf8.count ?? 0)
            }
            #expect(reqs.count == 16)
            #expect(reqs.count <= PostHogReplayNetworkLifecycle.maxPendingRecords)
            #expect(totalBodyBytes <= PostHogReplayNetworkLifecycle.maxPendingBodyBytes)
        }

        @Test("clearPendingQueue drops stalled pre-clear reservations without underflowing post-clear cap")
        func clearPendingQueuePreventsReservationUnderflow() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [Data("ok".utf8)]
                )
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            let replayQueue = PostHogReplayIntegration.dispatchQueue
            var isSuspended = true
            replayQueue.suspend()
            defer {
                if isSuspended {
                    replayQueue.resume()
                }
            }

            // Fill the full 32-record downstream cap with body-carrying records while replayQueue is stalled.
            for index in 1 ... PostHogReplayNetworkLifecycle.maxPendingRecords {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/pre-clear-\(index)")), postHog: sut)
            }
            await sut.drainNetworkPostCopyQueueForTesting()

            sut.stopSessionRecording()
            sut.startSessionRecording()

            // All 32 post-clear body-carrying records must fit, proving clearPendingQueue reset the stalled slots.
            for index in 1 ... PostHogReplayNetworkLifecycle.maxPendingRecords {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/post-clear-\(index)")), postHog: sut)
            }
            await sut.drainNetworkPostCopyQueueForTesting()

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            // A full subsequent 32-record burst proves stale pre-clear token releases did not underflow or corrupt counters.
            isSuspended = true
            replayQueue.suspend()
            for index in 1 ... PostHogReplayNetworkLifecycle.maxPendingRecords {
                _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/post-drain-\(index)")), postHog: sut)
            }
            await sut.drainNetworkPostCopyQueueForTesting()
            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            let names = networkRequests(from: snapshots).compactMap { $0["name"] as? String }
            let postClearCount = names.filter { $0.contains("/post-clear-") }.count
            let postDrainCount = names.filter { $0.contains("/post-drain-") }.count
            #expect(!names.contains { $0.contains("/pre-clear-") })
            #expect(postClearCount == PostHogReplayNetworkLifecycle.maxPendingRecords)
            #expect(postDrainCount == PostHogReplayNetworkLifecycle.maxPendingRecords)
        }

        @Test("Opening buffered payloads are discarded when live /config disables recordHeaders and recordBody")
        func openingBufferDiscardedWhenLiveConfigDisablesPayloads() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Resp-15": "resp-val-15"],
                    chunks: [Data(#"{"cached_window_body":"abc15"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let configGate = CallbackGate()
            defer { configGate.release() }
            let uploadedSnapshots = ValueBox<[String]>([])

            stub(condition: isHost("ph15.example.test") && pathStartsWith("/array/")) { _ in
                configGate.waitWhileHeld()
                return HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": false,
                                "recordBody": false,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("ph15.example.test") && pathStartsWith("/s")) { request in
                let rawBody = request.body() ?? request.ohhttpStubs_httpBody ?? Data()
                let decoded = (try? rawBody.gunzipped()) ?? rawBody
                let text = String(data: decoded, encoding: .utf8) ?? "<binary \(rawBody.count) bytes>"
                var list = uploadedSnapshots.value
                list.append(text)
                uploadedSnapshots.value = list
                return HTTPStubsResponse(jsonObject: ["status": "Ok"], statusCode: 200, headers: ["Content-Type": "application/json"])
            }

            let (sut, snapshots) = try makeSut(
                host: "https://ph15.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                disableRemoteConfigForTesting: false,
                beforeSend: { event in event }
            )
            defer { sut.close() }

            let integration = try #require(sut.getReplayIntegration())
            let replayQueue = try #require(sut.replayQueue)
            await waitUntil(timeout: 5) { configGate.didEnter }

            #expect(integration.isBuffering)
            var req = URLRequest(url: server.url("/p15"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("val15", forHTTPHeaderField: "X-Custom-15")
            req.httpBody = Data(#"{"req_window_15":"val15"}"#.utf8)
            _ = try await URLSession.shared.postHogData(for: req, postHog: sut)
            await settleAsyncCapture(sut)

            let bufferDepthBeforeConfig = replayQueue.bufferDepth
            #expect(bufferDepthBeforeConfig >= 1)

            configGate.release()
            await waitUntil(timeout: 5) { sut.remoteConfig?.hasFetchedRemoteConfig == true && !integration.isBuffering }
            await drainReplayQueue()

            let stateAfterConfig = sut.sessionReplayNetworkCaptureState()
            replayQueue.flush()
            await waitUntil(timeout: 0.5) { !uploadedSnapshots.value.isEmpty }
            let uploadedContainsPayload = uploadedSnapshots.value.contains { $0.contains("cached_window_body") || $0.contains("val15") || $0.contains("/p15") }

            // `snapshots` (captured in beforeSend) fires before `replayQueue.add` routes the event into the opening buffer,
            // so verify the opening buffer itself was discarded and nothing leaked to upload.
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(stateAfterConfig.remoteRecordHeaders == false)
            #expect(stateAfterConfig.remoteRecordBody == false)
            #expect(!uploadedContainsPayload)
        }

        @Test("Opening buffered payloads are discarded when live /config omits networkPayloadCapture")
        func openingBufferDroppedWhenLiveConfigOmitsNetworkPayloadCapture() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"cached_window_body":"omit15"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let configGate = CallbackGate()
            defer { configGate.release() }
            let uploadedSnapshots = ValueBox<[String]>([])

            stub(condition: isHost("ph15o.example.test") && pathStartsWith("/array/")) { _ in
                configGate.waitWhileHeld()
                return HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("ph15o.example.test") && pathStartsWith("/s")) { request in
                let rawBody = request.body() ?? request.ohhttpStubs_httpBody ?? Data()
                let decoded = (try? rawBody.gunzipped()) ?? rawBody
                let text = String(data: decoded, encoding: .utf8) ?? "<binary \(rawBody.count) bytes>"
                var list = uploadedSnapshots.value
                list.append(text)
                uploadedSnapshots.value = list
                return HTTPStubsResponse(jsonObject: ["status": "Ok"], statusCode: 200, headers: ["Content-Type": "application/json"])
            }

            let (sut, snapshots) = try makeSut(
                host: "https://ph15o.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                disableRemoteConfigForTesting: false,
                beforeSend: { event in event }
            )
            defer { sut.close() }

            let integration = try #require(sut.getReplayIntegration())
            let replayQueue = try #require(sut.replayQueue)
            await waitUntil(timeout: 5) { configGate.didEnter }

            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/p15o")), postHog: sut)
            await settleAsyncCapture(sut)
            #expect(replayQueue.bufferDepth >= 1)

            configGate.release()
            await waitUntil(timeout: 5) { sut.remoteConfig?.hasFetchedRemoteConfig == true && !integration.isBuffering }
            await settleAsyncCapture(sut)

            replayQueue.flush()
            await waitUntil(timeout: 2) { replayQueue.depth == 0 }
            await waitUntil(timeout: 0.5) { !uploadedSnapshots.value.isEmpty }
            let uploadedContainsPayload = uploadedSnapshots.value.contains { $0.contains("omit15") || $0.contains("/p15o") }
            // Only the timing-only /config response itself may enter the queue after the opening buffer is discarded.
            let nonConfigRequests = networkRequests(from: snapshots).filter {
                !($0["name"] as? String ?? "").contains("/config")
            }
            let configRequest = networkRequests(from: snapshots).first {
                ($0["name"] as? String ?? "").contains("/config")
            }

            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(!uploadedContainsPayload)
            #expect(nonConfigRequests.allSatisfy { ($0["name"] as? String)?.hasSuffix("/p15o") == true })
            #expect(configRequest?["requestHeaders"] == nil)
            #expect(configRequest?["responseHeaders"] == nil)
            #expect(configRequest?["requestBody"] == nil)
            #expect(configRequest?["responseBody"] == nil)
        }

        @Test("Opening buffered wrapper payloads are discarded when live /config disables recordHeaders and recordBody")
        func openingBufferDropsWrapperPayloadsOnRemoteDisable() async throws {
            let configGate = CallbackGate()
            defer { configGate.release() }
            let uploadedSnapshots = ValueBox<[String]>([])

            stub(condition: isHost("ph15w.example.test") && pathStartsWith("/array/")) { _ in
                configGate.waitWhileHeld()
                return HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": false,
                                "recordBody": false,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("ph15w.example.test") && pathStartsWith("/s")) { request in
                let rawBody = request.body() ?? request.ohhttpStubs_httpBody ?? Data()
                let decoded = (try? rawBody.gunzipped()) ?? rawBody
                let text = String(data: decoded, encoding: .utf8) ?? "<binary \(rawBody.count) bytes>"
                var list = uploadedSnapshots.value
                list.append(text)
                uploadedSnapshots.value = list
                return HTTPStubsResponse(jsonObject: ["status": "Ok"], statusCode: 200, headers: ["Content-Type": "application/json"])
            }

            let (sut, _) = try makeSut(
                host: "https://ph15w.example.test",
                captureNetworkTelemetry: false,
                captureNetworkHeaders: false,
                captureNetworkBodies: false,
                disableRemoteConfigForTesting: false,
                beforeSend: { event in event }
            )
            defer { sut.close() }

            let integration = try #require(sut.getReplayIntegration())
            let replayQueue = try #require(sut.replayQueue)
            await waitUntil(timeout: 5) { configGate.didEnter }

            #expect(integration.isBuffering)
            let startState = sut.sessionReplayNetworkCaptureState()
            let wrapperItem: [String: Any] = [
                "name": "https://api.example.test/wrapper-opening",
                "requestHeaders": ["x-wrap-req": "hdr-leak-wrap"],
                "responseHeaders": ["x-wrap-resp": "hdr-leak-resp"],
                "requestBody": #"{"req":"body-leak-req"}"#,
                "responseBody": #"{"resp":"body-leak-resp"}"#,
            ]
            #expect(sut.captureWrapperReplayNetworkRecord(
                wrapperItem,
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration,
                startHeadersDisableGeneration: startState.headersDisableGeneration,
                startBodyDisableGeneration: startState.bodyDisableGeneration
            ))
            await drainReplayQueue()
            #expect(replayQueue.bufferDepth >= 1)

            configGate.release()
            await waitUntil(timeout: 5) { sut.remoteConfig?.hasFetchedRemoteConfig == true && !integration.isBuffering }
            await settleAsyncCapture(sut)

            replayQueue.flush()
            await waitUntil(timeout: 2) { replayQueue.depth == 0 }
            await waitUntil(timeout: 0.5) { !uploadedSnapshots.value.isEmpty }
            let uploadedContainsPayload = uploadedSnapshots.value.contains {
                $0.contains("hdr-leak-wrap")
                    || $0.contains("hdr-leak-resp")
                    || $0.contains("body-leak-req")
                    || $0.contains("body-leak-resp")
                    || $0.contains("/wrapper-opening")
            }

            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(!uploadedContainsPayload)
        }

        @Test("Concurrent reconcile during remote disable reload never bounces listeners back to true or double-bumps disable generations")
        func reconcileRemoteDisableRaceDoesNotBounceOrDoubleBump() async throws {
            let remoteEnabled = ValueBox(true)
            stub(condition: isHost("ph-race.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": remoteEnabled.value,
                                "recordBody": remoteEnabled.value,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }

            let (sut, _) = try makeSut(
                host: "https://ph-race.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            let trackerLock = NSLock()
            var inDisableWindow = false
            var sawFalseHeaders = false
            var sawFalseBody = false
            var staleTrueOverwriteCount = 0
            let unsubscribe = sut.onSessionReplayNetworkCaptureStateChanged { state in
                trackerLock.withLock {
                    guard inDisableWindow else { return }
                    if !state.remoteRecordHeaders {
                        sawFalseHeaders = true
                    } else if sawFalseHeaders {
                        staleTrueOverwriteCount += 1
                    }
                    if !state.remoteRecordBody {
                        sawFalseBody = true
                    } else if sawFalseBody {
                        staleTrueOverwriteCount += 1
                    }
                }
            }
            defer { unsubscribe() }

            let workerQueue = DispatchQueue(label: "test.replay.remote-disable.worker", attributes: .concurrent)
            var doubleBumpCount = 0

            for _ in 0 ..< 150 {
                remoteEnabled.value = true
                await reloadRemoteConfigAndSettle(sut)
                let before = sut.sessionReplayNetworkCaptureState()
                #expect(before.remoteRecordHeaders == true)
                #expect(before.remoteRecordBody == true)

                trackerLock.withLock {
                    sawFalseHeaders = false
                    sawFalseBody = false
                    inDisableWindow = true
                }

                let startGate = DispatchSemaphore(value: 0)
                let group = DispatchGroup()
                for _ in 0 ..< 4 {
                    group.enter()
                    workerQueue.async {
                        startGate.wait()
                        for _ in 0 ..< 10 {
                            sut.reconcileReplayNetworkLifecycle()
                        }
                        group.leave()
                    }
                }

                remoteEnabled.value = false
                for _ in 0 ..< 4 {
                    startGate.signal()
                }
                await reloadRemoteConfigAndSettle(sut)
                group.wait()

                let after = sut.sessionReplayNetworkCaptureState()
                trackerLock.withLock {
                    inDisableWindow = false
                }
                if after.headersDisableGeneration != before.headersDisableGeneration + 1
                    || after.bodyDisableGeneration != before.bodyDisableGeneration + 1
                {
                    doubleBumpCount += 1
                }
            }

            let overwrites = trackerLock.withLock { staleTrueOverwriteCount }
            #expect(overwrites == 0)
            #expect(doubleBumpCount == 0)
        }

        @Test("processItem releases raw Data body copies before replay dispatchQueue runs")
        func processItemReleasesRawBodyDataBeforeReplayDispatchQueueRuns() async throws {
            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            let replayQueue = PostHogReplayIntegration.dispatchQueue
            var isSuspended = true
            replayQueue.suspend()
            defer {
                if isSuspended {
                    replayQueue.resume()
                }
            }

            let reqFreed = Counter()
            let respFreed = Counter()
            let size = 100_000
            let startState = sut.sessionReplayNetworkCaptureState()
            let sessionId = try #require(sut.getSessionId())
            let url = try #require(URL(string: "https://api.example.test/raw-release"))
            let response = try #require(
                HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "text/plain"]
                )
            )

            let enqueued: Bool = {
                let reqRaw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1)
                reqRaw.initializeMemory(as: UInt8.self, repeating: 0x41, count: size)
                let reqData = Data(bytesNoCopy: reqRaw, count: size, deallocator: .custom { ptr, _ in
                    ptr.deallocate()
                    reqFreed.increment()
                })

                let respRaw = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1)
                respRaw.initializeMemory(as: UInt8.self, repeating: 0x42, count: size)
                let respData = Data(bytesNoCopy: respRaw, count: size, deallocator: .custom { ptr, _ in
                    ptr.deallocate()
                    respFreed.increment()
                })

                let record = PostHogPendingNetworkRecord(
                    sample: NetworkSample(sessionId: sessionId, timeOrigin: Date(), url: url.absoluteString),
                    startState: startState,
                    requestURL: url,
                    rawRequestHeaders: ["Content-Type": "text/plain"],
                    requestContentType: "text/plain",
                    requestBodyInput: .data(reqData),
                    response: response,
                    responseBodyInput: .data(respData),
                    sawResponseBodyBytes: true,
                    error: nil
                )
                return sut.enqueueNetworkPostCopyRecord(record)
            }()
            #expect(enqueued)

            await sut.drainNetworkPostCopyQueueForTesting()
            let reqFreedWhileSuspended = reqFreed.value
            let respFreedWhileSuspended = respFreed.value

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            #expect(reqFreedWhileSuspended == 1)
            #expect(respFreedWhileSuspended == 1)
            let emitted = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/raw-release") == true })
            #expect((emitted["requestBody"] as? String)?.utf8.count == size)
            #expect((emitted["responseBody"] as? String)?.utf8.count == size)
        }

        @Test("Default-config timing-only burst is not dropped while replay dispatchQueue is busy")
        func timingOnlyBurstNotDroppedWhileReplayDispatchQueueBusy() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"ok":true}"#.utf8)]
                )
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: false,
                captureNetworkBodies: false
            )
            defer { sut.close() }

            let replayQueue = PostHogReplayIntegration.dispatchQueue
            var isSuspended = true
            replayQueue.suspend()
            defer {
                if isSuspended {
                    replayQueue.resume()
                }
            }

            for index in 1 ... 40 {
                _ = try await performDataTask(URLRequest(url: server.url("/burst-\(index)")))
                await sut.sessionReplayNetworkPlugin()?.drainForTesting()
                await sut.drainNetworkPostCopyQueueForTesting()
            }

            isSuspended = false
            replayQueue.resume()
            await drainReplayQueue()

            let burstRequests = networkRequests(from: snapshots).filter { ($0["name"] as? String)?.contains("/burst-") == true }
            #expect(burstRequests.count == 40)
        }

        @Test("Wrapper capture enforces optional start disable generations across true -> false -> true toggle")
        func wrapperCaptureEnforcesStartDisableGenerationsAcrossToggle() async throws {
            let headersEnabled = ValueBox(true)
            let bodyEnabled = ValueBox(true)
            stub(condition: isHost("ph-wrap-gen.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": headersEnabled.value,
                                "recordBody": bodyEnabled.value,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }

            let (sut, snapshots) = try makeSut(
                host: "https://ph-wrap-gen.example.test",
                captureNetworkTelemetry: false,
                captureNetworkHeaders: false,
                captureNetworkBodies: false
            )
            defer { sut.close() }

            await reloadRemoteConfigAndSettle(sut)

            // Case A: toggle recordHeaders true -> false -> true; headers stripped, body kept.
            let headersStart = sut.sessionReplayNetworkCaptureState()
            headersEnabled.value = false
            await reloadRemoteConfigAndSettle(sut)
            headersEnabled.value = true
            await reloadRemoteConfigAndSettle(sut)

            #expect(sut.captureWrapperReplayNetworkRecord(
                [
                    "name": "https://api.example.test/wrap-hdr-toggle",
                    "requestHeaders": ["x-h": "drop"],
                    "responseHeaders": ["x-r": "drop"],
                    "requestBody": #"{"req":"keep"}"#,
                    "responseBody": #"{"resp":"keep"}"#,
                ],
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: headersStart.replayActivationGeneration,
                startStopGeneration: headersStart.stopGeneration,
                startLifecycleGeneration: headersStart.lifecycleGeneration,
                startHeadersDisableGeneration: headersStart.headersDisableGeneration,
                startBodyDisableGeneration: headersStart.bodyDisableGeneration
            ))
            await drainReplayQueue()

            // Case B: toggle recordBody true -> false -> true; body stripped, headers kept.
            let bodyStart = sut.sessionReplayNetworkCaptureState()
            bodyEnabled.value = false
            await reloadRemoteConfigAndSettle(sut)
            bodyEnabled.value = true
            await reloadRemoteConfigAndSettle(sut)

            #expect(sut.captureWrapperReplayNetworkRecord(
                [
                    "name": "https://api.example.test/wrap-body-toggle",
                    "requestHeaders": ["x-h": "keep"],
                    "responseHeaders": ["x-r": "keep"],
                    "requestBody": #"{"req":"drop"}"#,
                    "responseBody": #"{"resp":"drop"}"#,
                ],
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: bodyStart.replayActivationGeneration,
                startStopGeneration: bodyStart.stopGeneration,
                startLifecycleGeneration: bodyStart.lifecycleGeneration,
                startHeadersDisableGeneration: bodyStart.headersDisableGeneration,
                startBodyDisableGeneration: bodyStart.bodyDisableGeneration
            ))
            await drainReplayQueue()

            // Case C: omitting disable generations preserves backward compatibility when current flags are true.
            #expect(sut.captureWrapperReplayNetworkRecord(
                [
                    "name": "https://api.example.test/wrap-nil-gens",
                    "requestHeaders": ["x-h": "keep"],
                    "responseBody": #"{"resp":"keep"}"#,
                ],
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: bodyStart.replayActivationGeneration,
                startStopGeneration: bodyStart.stopGeneration,
                startLifecycleGeneration: bodyStart.lifecycleGeneration
            ))

            await drainReplayQueue()

            let hdrRecord = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/wrap-hdr-toggle") == true })
            #expect(hdrRecord["requestHeaders"] == nil)
            #expect(hdrRecord["responseHeaders"] == nil)
            #expect(hdrRecord["requestBody"] as? String == #"{"req":"keep"}"#)
            #expect(hdrRecord["responseBody"] as? String == #"{"resp":"keep"}"#)

            let bodyRecord = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/wrap-body-toggle") == true })
            #expect(bodyRecord["requestHeaders"] != nil)
            #expect(bodyRecord["responseHeaders"] != nil)
            #expect(bodyRecord["requestBody"] == nil)
            #expect(bodyRecord["responseBody"] == nil)

            let nilGenRecord = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/wrap-nil-gens") == true })
            #expect(nilGenRecord["requestHeaders"] != nil)
            #expect(nilGenRecord["responseBody"] as? String == #"{"resp":"keep"}"#)
        }

        private final class PlainNSObjectDelegate: NSObject, URLSessionDataDelegate {
            private let lock = NSLock()
            private var completedURLs: Set<String> = []

            func urlSession(_: URLSession, dataTask _: URLSessionDataTask, didReceive _: Data) {}

            func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError _: Error?) {
                if let path = task.originalRequest?.url?.path {
                    lock.withLock {
                        completedURLs.insert(path)
                    }
                }
            }

            func isCompleted(_ path: String) -> Bool {
                lock.withLock { completedURLs.contains(path) }
            }
        }

        private func makeReleasedDelegate() throws -> (CapturingSessionDelegate, () -> Bool) {
            final class WeakBox {
                weak var value: PostHogSDK?
            }
            let box = WeakBox()
            let delegate: CapturingSessionDelegate = try autoreleasepool {
                let (sut1, _) = try makeSut(
                    captureNetworkHeaders: true,
                    captureNetworkBodies: true
                )
                box.value = sut1
                let created = CapturingSessionDelegate(postHog: sut1)
                sut1.close()
                return created
            }
            return (delegate, { box.value == nil })
        }

        @Test("Redirect to or from denied host api.segment.io returns deny-list marker without retaining bytes")
        func redirectToOrFromDeniedHostReturnsDenyListMarker() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/start" {
                    return ServerResponsePlan(
                        statusCode: 302,
                        reason: "Found",
                        headers: ["Location": "https://api.segment.io/v1/collect"],
                        chunks: []
                    )
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"after_redirect_allowed":true}"#.utf8)]
                )
            }
            defer { server.stop() }

            stub(condition: isHost("api.segment.io") && pathStartsWith("/v1/collect")) { _ in
                HTTPStubsResponse(
                    data: Data(#"{"denied_host_payload":true}"#.utf8),
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("api.segment.io") && pathStartsWith("/redirect-out")) { _ in
                HTTPStubsResponse(
                    data: Data(),
                    statusCode: 302,
                    headers: ["Location": server.url("/allowed-final").absoluteString]
                )
            }

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            // (a) postHogData completion path: allowed -> denied
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: server.url("/start")), postHog: sut)
            await settleAsyncCapture(sut)

            // (b) delegate streaming path: allowed -> denied
            let delegate = CapturingSessionDelegate(postHog: sut)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            session.dataTask(with: URLRequest(url: server.url("/start"))).resume()
            #expect(await delegate.waitForCompletion())
            await settleAsyncCapture(sut)

            // (c) postHogData completion path: denied -> allowed stays denied
            let reverseURL = try #require(URL(string: "https://api.segment.io/redirect-out"))
            _ = try await URLSession.shared.postHogData(for: URLRequest(url: reverseURL), postHog: sut)
            await settleAsyncCapture(sut)

            // (d) direct cleaner & interceptor prepareResponseBodyInput checks
            let deniedURL = try #require(URL(string: "https://api.segment.io/v1/collect"))
            let deniedResponse = try #require(
                HTTPURLResponse(
                    url: deniedURL,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )
            )
            let allowedURL = try #require(URL(string: "https://allowed.example.test/start"))
            let payload = Data(#"{"denied_host_payload":true}"#.utf8)
            let directPrepared = PostHogNetworkPayloadCleaner.prepareResponseBody(
                input: .data(payload),
                sawBodyBytes: true,
                httpMethod: "GET",
                response: deniedResponse,
                error: nil,
                url: allowedURL
            )
            let interceptorPrepared = URLSessionInterceptor.prepareResponseBodyInput(
                data: payload,
                url: allowedURL,
                httpMethod: "GET",
                response: deniedResponse,
                error: nil,
                isDownloadTask: false,
                captureBodies: true
            )

            let reqs = networkRequests(from: snapshots)
            let startReqs = reqs.filter { ($0["name"] as? String)?.hasSuffix("/start") == true }
            let reverseReqs = reqs.filter { ($0["name"] as? String)?.hasSuffix("/redirect-out") == true }
            #expect(directPrepared == .marker("api.segment.io is in deny list"))
            #expect(interceptorPrepared.input == .deniedHost)
            #expect(startReqs.count == 2)
            #expect(startReqs.allSatisfy { ($0["responseBody"] as? String) == "api.segment.io is in deny list" })
            #expect(reverseReqs.count == 1)
            #expect((reverseReqs.first?["responseBody"] as? String) == "api.segment.io is in deny list")
        }

        @Test("Unwrapped delegate task is finalized by scheduled grace-interval scan without extra traffic")
        func unwrappedDelegateGraceIntervalRescansWithoutFurtherTraffic() async throws {
            let server = try LoopbackHTTPServer { req in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"path\":\"\(req.target)\"}".utf8)]
                )
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut.close() }

            let plainDelegate = PlainNSObjectDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: plainDelegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            var req1 = URLRequest(url: server.url("/unwrapped-1"))
            req1.httpMethod = "POST"
            req1.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req1.httpBody = Data(#"{"req":1}"#.utf8)
            session.dataTask(with: req1).resume()
            await waitUntil(timeout: 5) { plainDelegate.isCompleted("/unwrapped-1") }

            // Start task 2 to stamp task 1's firstSeenCompletedAt, then stop all traffic.
            session.dataTask(with: URLRequest(url: server.url("/unwrapped-2"))).resume()
            await waitUntil(timeout: 5) { plainDelegate.isCompleted("/unwrapped-2") }

            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/unwrapped-1") == true }
            }
            await settleAsyncCapture(sut)

            let emittedNames = networkRequests(from: snapshots).compactMap { $0["name"] as? String }
            #expect(emittedNames.contains { $0.hasSuffix("/unwrapped-1") })
        }

        @Test("handleReplayStopped cancels scheduled unwrapped grace-interval scan")
        func handleReplayStoppedCancelsDeferredFinishScan() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"ok":true}"#.utf8)]
                )
            }
            defer { server.stop() }

            let startState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )
            let enqueued = Counter()
            let interceptor = URLSessionInterceptor(
                getStartState: { startState },
                getCurrentState: { startState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { _ in enqueued.increment() },
                getSessionId: { _ in "session-cancel" }
            )

            let plainDelegate = PlainNSObjectDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: plainDelegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            let task1 = session.dataTask(with: URLRequest(url: server.url("/cancel-1")))
            interceptor.taskCreated(task: task1, session: session, hasCompletionHandler: false)
            task1.resume()
            await waitUntil(timeout: 5) { plainDelegate.isCompleted("/cancel-1") }

            // Trigger finishAll() to stamp task1.firstSeenCompletedAt and schedule the deferred scan.
            let task2 = session.dataTask(with: URLRequest(url: server.url("/cancel-2")))
            interceptor.taskCreated(task: task2, session: session, hasCompletionHandler: false)
            await interceptor.drainForTesting()
            #expect(interceptor.hasScheduledDeferredFinishForTesting == true)

            interceptor.handleReplayStopped()
            #expect(interceptor.hasScheduledDeferredFinishForTesting == false)
            try await Task.sleep(nanoseconds: 700_000_000)
            await interceptor.drainForTesting()

            #expect(enqueued.value == 0)
        }

        @Test("5 x 400KB delegate chunks enforce cumulative cap before interceptor queue drains")
        func delegateChunksBoundedBeforeInterceptorQueueDrains() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [Data("init".utf8)]
                )
            }
            defer { server.stop() }

            let queueBlockedGate = CallbackGate()
            defer { queueBlockedGate.release() }
            let enqueuedRecords = ValueBox<[PostHogPendingNetworkRecord]>([])
            let startState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )

            let interceptor = URLSessionInterceptor(
                getStartState: { startState },
                getCurrentState: { startState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { record in
                    if record.requestURL?.path == "/blocker" {
                        queueBlockedGate.waitWhileHeld()
                    }
                    var list = enqueuedRecords.value
                    list.append(record)
                    enqueuedRecords.value = list
                },
                getSessionId: { _ in "session-7" }
            )

            let taskA = URLSession.shared.dataTask(with: URLRequest(url: server.url("/blocker")))
            let taskB = URLSession.shared.dataTask(with: URLRequest(url: server.url("/stream-7")))
            interceptor.taskCreated(task: taskA, hasCompletionHandler: false)
            interceptor.taskCreated(task: taskB, hasCompletionHandler: false)
            interceptor.didComplete(task: taskA, error: nil)
            await waitUntil(timeout: 5) { queueBlockedGate.didEnter }

            let chunkSize = 400_000
            for _ in 0 ..< 5 {
                interceptor.didReceive(data: Data(repeating: 0x61, count: chunkSize), for: taskB)
            }

            let retainedBytesWhileBlocked = interceptor.activeDelegateBodyBytesForTesting
            #expect(retainedBytesWhileBlocked == 800_000)
            #expect(retainedBytesWhileBlocked <= PostHogNetworkPayloadCleaner.maxBodySizeBytes)

            // Verify untracked task chunk is also dropped immediately without consuming budget.
            let untrackedTask = URLSession.shared.dataTask(with: URLRequest(url: server.url("/untracked-7")))
            interceptor.didReceive(data: Data(repeating: 0x62, count: 1024), for: untrackedTask)
            #expect(interceptor.activeDelegateBodyBytesForTesting == 800_000)

            queueBlockedGate.release()
            await interceptor.drainForTesting()
            interceptor.didComplete(task: taskB, error: nil)
            await interceptor.drainForTesting()

            let taskBRecord = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/stream-7" })
            #expect(interceptor.activeDelegateBodyBytesForTesting == 0)
            #expect(taskBRecord.responseBodyInput == .streamedTooLarge)
        }

        @Test("Aggregate queued delegate chunks cap at maxPendingBodyBytes while interceptor queue is blocked")
        func delegateQueuedChunksRespectGlobalPendingCap() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [Data("init".utf8)]
                )
            }
            defer { server.stop() }

            let queueBlockedGate = CallbackGate()
            defer { queueBlockedGate.release() }
            let enqueuedRecords = ValueBox<[PostHogPendingNetworkRecord]>([])
            let startState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )

            let interceptor = URLSessionInterceptor(
                getStartState: { startState },
                getCurrentState: { startState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { record in
                    if record.requestURL?.path == "/global-blocker" {
                        queueBlockedGate.waitWhileHeld()
                    }
                    var list = enqueuedRecords.value
                    list.append(record)
                    enqueuedRecords.value = list
                },
                getSessionId: { _ in "session-global" }
            )

            let blocker = URLSession.shared.dataTask(with: URLRequest(url: server.url("/global-blocker")))
            interceptor.taskCreated(task: blocker, hasCompletionHandler: false)

            let taskCount = 21
            let chunkSize = 800_000
            let tasks = (1 ... taskCount).map {
                URLSession.shared.dataTask(with: URLRequest(url: server.url("/g-\($0)")))
            }
            for task in tasks {
                interceptor.taskCreated(task: task, hasCompletionHandler: false)
            }
            interceptor.didComplete(task: blocker, error: nil)
            await waitUntil(timeout: 5) { queueBlockedGate.didEnter }

            for task in tasks {
                interceptor.didReceive(data: Data(repeating: 0x63, count: chunkSize), for: task)
            }

            #expect(interceptor.activeDelegateBodyBytesForTesting == PostHogReplayNetworkLifecycle.maxPendingBodyBytes)

            queueBlockedGate.release()
            await interceptor.drainForTesting()
            for task in tasks {
                interceptor.didComplete(task: task, error: nil)
            }
            await interceptor.drainForTesting()

            let overflowRecord = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/g-21" })
            #expect(overflowRecord.responseBodyInput == .uncapturable)
            #expect(interceptor.activeDelegateBodyBytesForTesting == 0)
        }

        @Test("Open delegate task buffers retain global 16 MB cap after queue drains until tasks complete")
        func openDelegateTaskBuffersRespectGlobal16MBCapUntilFinalized() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [Data("init".utf8)]
                )
            }
            defer { server.stop() }

            let enqueuedRecords = ValueBox<[PostHogPendingNetworkRecord]>([])
            let startState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )

            let interceptor = URLSessionInterceptor(
                getStartState: { startState },
                getCurrentState: { startState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { record in
                    var list = enqueuedRecords.value
                    list.append(record)
                    enqueuedRecords.value = list
                },
                getSessionId: { _ in "session-open-global" }
            )

            let chunkSize = 800_000

            let openTasks = (1 ... 20).map {
                URLSession.shared.dataTask(with: URLRequest(url: server.url("/open-\($0)")))
            }
            for task in openTasks {
                interceptor.taskCreated(task: task, hasCompletionHandler: false)
                interceptor.didReceive(data: Data(repeating: 0x61, count: chunkSize), for: task)
            }
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 16_000_000)

            let task21 = URLSession.shared.dataTask(with: URLRequest(url: server.url("/open-21")))
            interceptor.taskCreated(task: task21, hasCompletionHandler: false)
            interceptor.didReceive(data: Data(repeating: 0x62, count: chunkSize), for: task21)
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 16_000_000)

            interceptor.didComplete(task: openTasks[0], error: nil)
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 15_200_000)

            let task22 = URLSession.shared.dataTask(with: URLRequest(url: server.url("/open-22")))
            interceptor.taskCreated(task: task22, hasCompletionHandler: false)
            interceptor.didReceive(data: Data(repeating: 0x63, count: chunkSize), for: task22)
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 16_000_000)

            for task in openTasks.dropFirst() {
                interceptor.didComplete(task: task, error: nil)
            }
            interceptor.didComplete(task: task21, error: nil)
            interceptor.didComplete(task: task22, error: nil)
            await interceptor.drainForTesting()

            let record1 = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/open-1" })
            let record21 = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/open-21" })
            let record22 = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/open-22" })
            #expect(record1.responseBodyInput.copiedByteCount == chunkSize)
            #expect(record21.responseBodyInput == .uncapturable)
            #expect(record22.responseBodyInput.copiedByteCount == chunkSize)
            #expect(interceptor.activeDelegateBodyBytesForTesting == 0)
        }

        @Test("Non-completion delegate transitions (overflow, disable, chunk-2 backpressure) release global budget")
        func nonCompletionTransitionsReleaseGlobalDelegateBudget() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [Data("init".utf8)]
                )
            }
            defer { server.stop() }

            let enqueuedRecords = ValueBox<[PostHogPendingNetworkRecord]>([])
            let shouldCaptureBodiesBox = ValueBox(true)
            let startState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )

            let interceptor = URLSessionInterceptor(
                getStartState: { startState },
                getCurrentState: { startState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in shouldCaptureBodiesBox.value },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { record in
                    var list = enqueuedRecords.value
                    list.append(record)
                    enqueuedRecords.value = list
                },
                getSessionId: { _ in "session-non-completion-budget" }
            )

            let chunkSize = 800_000

            let openTasks = (1 ... 20).map {
                URLSession.shared.dataTask(with: URLRequest(url: server.url("/nc-open-\($0)")))
            }
            for task in openTasks {
                interceptor.taskCreated(task: task, hasCompletionHandler: false)
                interceptor.didReceive(data: Data(repeating: 0x61, count: chunkSize), for: task)
            }
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 16_000_000)

            // 1. Overflow openTasks[0] (> 1 MB) while still open frees its 800 KB budget.
            interceptor.didReceive(data: Data(repeating: 0x62, count: 300_000), for: openTasks[0])
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 15_200_000)

            let afterOverflowTask = URLSession.shared.dataTask(with: URLRequest(url: server.url("/after-overflow")))
            interceptor.taskCreated(task: afterOverflowTask, hasCompletionHandler: false)
            interceptor.didReceive(data: Data(repeating: 0x63, count: chunkSize), for: afterOverflowTask)
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 16_000_000)

            // 2. Disable body buffering on openTasks[1] while still open frees its 800 KB budget.
            shouldCaptureBodiesBox.value = false
            interceptor.didReceive(data: Data(repeating: 0x64, count: 16), for: openTasks[1])
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 15_200_000)
            shouldCaptureBodiesBox.value = true

            // 3. Chunk-2 backpressure (500 KB fits, then 400 KB exceeds 800 KB free) frees its 500 KB budget.
            let bpChunk2Task = URLSession.shared.dataTask(with: URLRequest(url: server.url("/bp-chunk2")))
            interceptor.taskCreated(task: bpChunk2Task, hasCompletionHandler: false)
            interceptor.didReceive(data: Data(repeating: 0x65, count: 500_000), for: bpChunk2Task)
            interceptor.didReceive(data: Data(repeating: 0x66, count: 400_000), for: bpChunk2Task)
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 15_200_000)

            let afterDisableBPTask = URLSession.shared.dataTask(with: URLRequest(url: server.url("/after-disable-bp")))
            interceptor.taskCreated(task: afterDisableBPTask, hasCompletionHandler: false)
            interceptor.didReceive(data: Data(repeating: 0x67, count: chunkSize), for: afterDisableBPTask)
            await interceptor.drainForTesting()
            #expect(interceptor.activeDelegateBodyBytesForTesting == 16_000_000)

            for task in openTasks {
                interceptor.didComplete(task: task, error: nil)
            }
            interceptor.didComplete(task: afterOverflowTask, error: nil)
            interceptor.didComplete(task: bpChunk2Task, error: nil)
            interceptor.didComplete(task: afterDisableBPTask, error: nil)
            await interceptor.drainForTesting()

            let afterOverflowRecord = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/after-overflow" })
            let bpChunk2Record = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/bp-chunk2" })
            let afterDisableBPRecord = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/after-disable-bp" })
            #expect(afterOverflowRecord.responseBodyInput.copiedByteCount == chunkSize)
            #expect(bpChunk2Record.responseBodyInput == .uncapturable)
            #expect(afterDisableBPRecord.responseBodyInput.copiedByteCount == chunkSize)
            #expect(interceptor.activeDelegateBodyBytesForTesting == 0)
        }

        @Test("Ineligible delegate tasks do not consume global chunk budget needed by eligible streams")
        func ineligibleDelegateTasksDoNotStarveEligibleGlobalChunkBudget() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "text/plain"],
                    chunks: [Data("init".utf8)]
                )
            }
            defer { server.stop() }

            let gen0 = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true,
                headersDisableGeneration: 0,
                bodyDisableGeneration: 0
            )
            let gen1 = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true,
                headersDisableGeneration: 0,
                bodyDisableGeneration: 1
            )

            let startBox = ValueBox(gen0)
            let currentBox = ValueBox(gen0)
            let queueBlockedGate = CallbackGate()
            defer { queueBlockedGate.release() }
            let enqueuedRecords = ValueBox<[PostHogPendingNetworkRecord]>([])

            let interceptor = URLSessionInterceptor(
                getStartState: { startBox.value },
                getCurrentState: { currentBox.value },
                shouldCaptureHeaders: { $0.remoteRecordHeaders },
                shouldCaptureBodies: { $0.remoteRecordBody },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { record in
                    if record.requestURL?.path == "/starve-blocker" {
                        queueBlockedGate.waitWhileHeld()
                    }
                    var list = enqueuedRecords.value
                    list.append(record)
                    enqueuedRecords.value = list
                },
                getSessionId: { _ in "session-ineligible" }
            )

            let blocker = URLSession.shared.dataTask(with: URLRequest(url: server.url("/starve-blocker")))
            interceptor.taskCreated(task: blocker, hasCompletionHandler: false)

            let ineligibleTasks = (1 ... 16).map {
                URLSession.shared.dataTask(with: URLRequest(url: server.url("/stale-\($0)")))
            }
            for task in ineligibleTasks {
                interceptor.taskCreated(task: task, hasCompletionHandler: false)
            }
            await interceptor.drainForTesting()

            startBox.value = gen1
            currentBox.value = gen1
            let eligibleTask = URLSession.shared.dataTask(with: URLRequest(url: server.url("/eligible")))
            interceptor.taskCreated(task: eligibleTask, hasCompletionHandler: false)
            await interceptor.drainForTesting()

            interceptor.didComplete(task: blocker, error: nil)
            await waitUntil(timeout: 5) { queueBlockedGate.didEnter }

            let staleChunkSize = 1_000_000
            for task in ineligibleTasks {
                interceptor.didReceive(data: Data(repeating: 0x64, count: staleChunkSize), for: task)
            }

            let eligiblePayload = Data("eligible-body".utf8)
            interceptor.didReceive(data: eligiblePayload, for: eligibleTask)

            #expect(interceptor.activeDelegateBodyBytesForTesting == eligiblePayload.count)

            queueBlockedGate.release()
            await interceptor.drainForTesting()
            interceptor.didComplete(task: eligibleTask, error: nil)
            for task in ineligibleTasks {
                interceptor.didComplete(task: task, error: nil)
            }
            await interceptor.drainForTesting()

            let eligibleRecord = try #require(enqueuedRecords.value.first { $0.requestURL?.path == "/eligible" })
            #expect(eligibleRecord.responseBodyInput == .data(eligiblePayload))
            #expect(interceptor.activeDelegateBodyBytesForTesting == 0)
        }

        @Test("Delegate targeting sut1 leaves sut2 unblocked to finalize via grace interval")
        func scopedDelegateLeavesOtherSdkUnblocked() async throws {
            let server = try LoopbackHTTPServer { req in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("{\"ok\":\"\(req.target)\"}".utf8)]
                )
            }
            defer { server.stop() }

            let (sut1, snapshots1) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut1.close() }
            let (sut2, snapshots2) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut2.close() }

            let delegate = CapturingSessionDelegate(postHog: sut1)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            var req1 = URLRequest(url: server.url("/shared-del-1"))
            req1.httpMethod = "POST"
            req1.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req1.httpBody = Data(#"{"req":"from-both"}"#.utf8)
            session.dataTask(with: req1).resume()
            #expect(await delegate.waitForCompletion())

            await settleAsyncCapture(sut1)
            await settleAsyncCapture(sut2)

            // Trigger finishAll() once on sut2; the scheduled grace-interval scan finishes /shared-del-1.
            _ = try await performDataTask(URLRequest(url: server.url("/bump-a")))
            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots2).contains { ($0["name"] as? String)?.hasSuffix("/shared-del-1") == true }
            }
            await settleAsyncCapture(sut2)
            #expect(networkRequests(from: snapshots2).contains { ($0["name"] as? String)?.hasSuffix("/shared-del-1") == true })

            // Direct interceptor check verifying target-scoped delegate does not retain the tracked task.
            let startState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                optedOut: false,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )
            let interceptor2 = URLSessionInterceptor(
                getStartState: { startState },
                getCurrentState: { startState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { _ in },
                getSessionId: { _ in "s-8" },
                forwardsDelegateCallbacks: { ($0 as? PostHogURLSessionDelegate)?.targets(sut2) == true }
            )
            let directDelegate = CapturingSessionDelegate(postHog: sut1)
            let directSession = URLSession(configuration: .ephemeral, delegate: directDelegate, delegateQueue: nil)
            defer { directSession.finishTasksAndInvalidate() }
            let directTask = directSession.dataTask(with: URLRequest(url: server.url("/retained-check")))
            interceptor2.taskCreated(
                task: directTask,
                session: directSession,
                uploadBody: .data(Data(repeating: 0x42, count: 1024)),
                hasCompletionHandler: false
            )
            await interceptor2.drainForTesting()
            #expect(interceptor2.trackedTaskCountForTesting == 1)
            directTask.resume()
            #expect(await directDelegate.waitForCompletion())
            let bumpTask = URLSession.shared.dataTask(with: URLRequest(url: server.url("/bump-c")))
            interceptor2.taskCompleted(task: bumpTask, responseData: nil, error: nil, isDownloadTask: false)
            await interceptor2.drainForTesting()
            await waitUntil(timeout: 5) { interceptor2.trackedTaskCountForTesting == 0 }
            await interceptor2.drainForTesting()

            let names1 = networkRequests(from: snapshots1).compactMap { $0["name"] as? String }
            let names2 = networkRequests(from: snapshots2).compactMap { $0["name"] as? String }
            #expect(names1.contains { $0.hasSuffix("/shared-del-1") })
            #expect(names2.contains { $0.hasSuffix("/shared-del-1") })
            #expect(interceptor2.trackedTaskCountForTesting == 0)
        }

        @Test("Delegate scoped to released sut1 does not broadcast to sut2 while nil-target delegate still broadcasts")
        func releasedScopedDelegateDoesNotBroadcastToOtherSdk() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"from_released_sut1":"leaked_to_sut2"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let (sut2, snapshots2) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true
            )
            defer { sut2.close() }

            let (scopedDelegate, isSut1Released) = try makeReleasedDelegate()
            await waitUntil(timeout: 2) { isSut1Released() }
            let sut1WasReleased = isSut1Released()
            #expect(sut1WasReleased == true)

            let scopedSession = URLSession(configuration: .ephemeral, delegate: scopedDelegate, delegateQueue: nil)
            defer { scopedSession.finishTasksAndInvalidate() }
            scopedSession.dataTask(with: URLRequest(url: server.url("/after-release"))).resume()
            #expect(await scopedDelegate.waitForCompletion())
            await settleAsyncCapture(sut2)

            // Trigger finishAll so /after-release emits timing-only without duration or responseBody.
            _ = try await performDataTask(URLRequest(url: server.url("/bump-10")))
            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots2).contains { ($0["name"] as? String)?.hasSuffix("/after-release") == true }
            }
            await settleAsyncCapture(sut2)

            let leaked = try #require(
                networkRequests(from: snapshots2).first { ($0["name"] as? String)?.hasSuffix("/after-release") == true }
            )
            #expect(sut1WasReleased == true)
            #expect(leaked["duration"] == nil)
            #expect(leaked["responseBody"] == nil)

            // Broadcast delegate (init(postHog: nil)) still forwards to active sut2.
            let broadcastDelegate = CapturingSessionDelegate(postHog: nil)
            let broadcastSession = URLSession(configuration: .ephemeral, delegate: broadcastDelegate, delegateQueue: nil)
            defer { broadcastSession.finishTasksAndInvalidate() }
            broadcastSession.dataTask(with: URLRequest(url: server.url("/broadcast-10"))).resume()
            #expect(await broadcastDelegate.waitForCompletion())
            await settleAsyncCapture(sut2)

            let broadcastReq = try #require(
                networkRequests(from: snapshots2).first { ($0["name"] as? String)?.hasSuffix("/broadcast-10") == true }
            )
            #expect(broadcastReq["duration"] != nil)
            #expect((broadcastReq["responseBody"] as? String)?.contains("leaked_to_sut2") == true)
        }

        @Test("postHogData(from:) with nil postHog performs request without capturing replay telemetry")
        func nilPostHogWrapperPerformsRequestWithoutReplayCapture() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"ok":true}"#.utf8)]
                )
            }
            defer { server.stop() }

            // Case A: timing gates off on shared.
            let offConfig = PostHogConfig(projectToken: UUID().uuidString, host: "https://us.i.posthog.com")
            offConfig.sessionReplay = true
            offConfig.sessionReplayConfig.captureNetworkTelemetry = false
            offConfig.disableReachabilityForTesting = true
            offConfig.disableQueueTimerForTesting = true
            offConfig.disableFlushOnBackgroundForTesting = true
            offConfig.disableRemoteConfigForTesting = true
            offConfig.preloadFeatureFlags = false
            offConfig.captureApplicationLifecycleEvents = false
            offConfig.captureScreenViews = false
            let offSnapshots = ReplaySnapshots()
            offConfig.setBeforeSend { event in
                offSnapshots.record(event)
                return nil
            }
            PostHogStorage(offConfig).setDictionary(
                forKey: .remoteConfig,
                contents: ["sessionRecording": ["endpoint": "/s/"]]
            )
            PostHogReplayIntegration.clearInstalls()
            PostHogSDK.shared.setup(offConfig)

            _ = try await URLSession.shared.postHogData(from: server.url("/shared-nil-off"))
            await settleAsyncCapture(PostHogSDK.shared)
            #expect(networkRequests(from: offSnapshots).isEmpty)
            PostHogSDK.shared.close()

            // Case B: timing, headers, and bodies enabled on shared — nil still captures 0, explicit .shared captures 1.
            let onConfig = PostHogConfig(projectToken: UUID().uuidString, host: "https://us.i.posthog.com")
            onConfig.sessionReplay = true
            onConfig.sessionReplayConfig.captureNetworkTelemetry = true
            onConfig.sessionReplayConfig.captureNetworkHeaders = true
            onConfig.sessionReplayConfig.captureNetworkBodies = true
            onConfig.disableReachabilityForTesting = true
            onConfig.disableQueueTimerForTesting = true
            onConfig.disableFlushOnBackgroundForTesting = true
            onConfig.disableRemoteConfigForTesting = true
            onConfig.preloadFeatureFlags = false
            onConfig.captureApplicationLifecycleEvents = false
            onConfig.captureScreenViews = false
            let onSnapshots = ReplaySnapshots()
            onConfig.setBeforeSend { event in
                onSnapshots.record(event)
                return nil
            }
            PostHogStorage(onConfig).setDictionary(
                forKey: .remoteConfig,
                contents: fullRemoteConfig
            )
            PostHogReplayIntegration.clearInstalls()
            PostHogSDK.shared.setup(onConfig)
            defer { PostHogSDK.shared.close() }

            _ = try await URLSession.shared.postHogData(from: server.url("/shared-nil-on"))
            await settleAsyncCapture(PostHogSDK.shared)
            #expect(networkRequests(from: onSnapshots).isEmpty)

            _ = try await URLSession.shared.postHogData(from: server.url("/shared-explicit-on"), postHog: .shared)
            await settleAsyncCapture(PostHogSDK.shared)
            let onReqs = networkRequests(from: onSnapshots)
            #expect(onReqs.count == 1)
            #expect((onReqs.first?["name"] as? String)?.hasSuffix("/shared-explicit-on") == true)
        }

        private func snapshotContainsNetworkPath(_ event: PostHogEvent, suffix: String) -> Bool {
            guard event.event == "$snapshot",
                  let records = event.properties["$snapshot_data"] as? [[String: Any]]
            else {
                return false
            }
            return records.contains { record in
                guard let data = record["data"] as? [String: Any],
                      data["plugin"] as? String == "rrweb/network@1",
                      let payload = data["payload"] as? [String: Any],
                      let requests = payload["requests"] as? [[String: Any]]
                else {
                    return false
                }
                return requests.contains { ($0["name"] as? String)?.hasSuffix(suffix) == true }
            }
        }

        @Test("In-flight opening-buffer network payload blocked in beforeSend is dropped when live /config disables payloads")
        func openingBufferDisableRaceInBeforeSendDropsInFlightPayload() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Resp-Race": "resp-hdr-race"],
                    chunks: [Data(#"{"race_body":"resp-body-race"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let configGate = CallbackGate()
            defer { configGate.release() }
            let beforeSendGate = CallbackGate()
            defer { beforeSendGate.release() }
            let uploadedSnapshots = ValueBox<[String]>([])

            stub(condition: isHost("ph15r.example.test") && pathStartsWith("/array/")) { _ in
                configGate.waitWhileHeld()
                return HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": false,
                                "recordBody": false,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("ph15r.example.test") && pathStartsWith("/s")) { request in
                let rawBody = request.body() ?? request.ohhttpStubs_httpBody ?? Data()
                let decoded = (try? rawBody.gunzipped()) ?? rawBody
                let text = String(data: decoded, encoding: .utf8) ?? "<binary \(rawBody.count) bytes>"
                var list = uploadedSnapshots.value
                list.append(text)
                uploadedSnapshots.value = list
                return HTTPStubsResponse(jsonObject: ["status": "Ok"], statusCode: 200, headers: ["Content-Type": "application/json"])
            }

            let (sut, _) = try makeSut(
                host: "https://ph15r.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                disableRemoteConfigForTesting: false,
                beforeSend: { [self] event in
                    if snapshotContainsNetworkPath(event, suffix: "/p15-race") {
                        beforeSendGate.waitWhileHeld()
                    }
                    return event
                }
            )
            defer { sut.close() }

            let integration = try #require(sut.getReplayIntegration())
            let replayQueue = try #require(sut.replayQueue)
            await waitUntil(timeout: 5) { configGate.didEnter }
            #expect(integration.isBuffering)

            var req = URLRequest(url: server.url("/p15-race"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("req-hdr-race", forHTTPHeaderField: "X-Req-Race")
            req.httpBody = Data(#"{"race_req":"req-body-race"}"#.utf8)
            _ = try await URLSession.shared.postHogData(for: req, postHog: sut)

            await waitUntil(timeout: 5) { beforeSendGate.didEnter }
            configGate.release()
            await waitUntil(timeout: 5) { sut.remoteConfig?.hasFetchedRemoteConfig == true && !integration.isBuffering }
            #expect(integration.currentNetworkPayloadDisableGenerations == PostHogNetworkPayloadDisableGenerations(headers: 1, bodies: 1))

            beforeSendGate.release()
            await drainReplayQueue()
            replayQueue.flush()
            await waitUntil(timeout: 0.5) { !uploadedSnapshots.value.isEmpty }

            let leaked = uploadedSnapshots.value.contains {
                $0.contains("req-hdr-race")
                    || $0.contains("resp-hdr-race")
                    || $0.contains("req-body-race")
                    || $0.contains("resp-body-race")
                    || $0.contains("/p15-race")
            }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(!leaked)
        }

        @Test("In-flight wrapper opening-buffer payload blocked in beforeSend is dropped when live /config disables payloads")
        func wrapperOpeningBufferDisableRaceInBeforeSendDropsInFlightPayload() async throws {
            let configGate = CallbackGate()
            defer { configGate.release() }
            let beforeSendGate = CallbackGate()
            defer { beforeSendGate.release() }
            let uploadedSnapshots = ValueBox<[String]>([])

            stub(condition: isHost("ph15wr.example.test") && pathStartsWith("/array/")) { _ in
                configGate.waitWhileHeld()
                return HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": false,
                                "recordBody": false,
                            ],
                        ],
                        "capturePerformance": ["network_timing": true],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }
            stub(condition: isHost("ph15wr.example.test") && pathStartsWith("/s")) { request in
                let rawBody = request.body() ?? request.ohhttpStubs_httpBody ?? Data()
                let decoded = (try? rawBody.gunzipped()) ?? rawBody
                let text = String(data: decoded, encoding: .utf8) ?? "<binary \(rawBody.count) bytes>"
                var list = uploadedSnapshots.value
                list.append(text)
                uploadedSnapshots.value = list
                return HTTPStubsResponse(jsonObject: ["status": "Ok"], statusCode: 200, headers: ["Content-Type": "application/json"])
            }

            let (sut, _) = try makeSut(
                host: "https://ph15wr.example.test",
                captureNetworkTelemetry: false,
                captureNetworkHeaders: false,
                captureNetworkBodies: false,
                disableRemoteConfigForTesting: false,
                beforeSend: { [self] event in
                    if snapshotContainsNetworkPath(event, suffix: "/wrapper-race") {
                        beforeSendGate.waitWhileHeld()
                    }
                    return event
                }
            )
            defer { sut.close() }

            let integration = try #require(sut.getReplayIntegration())
            let replayQueue = try #require(sut.replayQueue)
            await waitUntil(timeout: 5) { configGate.didEnter }
            #expect(integration.isBuffering)

            let startState = sut.sessionReplayNetworkCaptureState()
            let wrapperItem: [String: Any] = [
                "name": "https://api.example.test/wrapper-race",
                "requestHeaders": ["x-wrap-req": "wrap-req-hdr-race"],
                "responseHeaders": ["x-wrap-resp": "wrap-resp-hdr-race"],
                "requestBody": #"{"req":"wrap-req-body-race"}"#,
                "responseBody": #"{"resp":"wrap-resp-body-race"}"#,
            ]
            #expect(sut.captureWrapperReplayNetworkRecord(
                wrapperItem,
                timestamp: Date(),
                startMirrorState: .active,
                startReplayActivationGeneration: startState.replayActivationGeneration,
                startStopGeneration: startState.stopGeneration,
                startLifecycleGeneration: startState.lifecycleGeneration,
                startHeadersDisableGeneration: startState.headersDisableGeneration,
                startBodyDisableGeneration: startState.bodyDisableGeneration
            ))

            await waitUntil(timeout: 5) { beforeSendGate.didEnter }
            configGate.release()
            await waitUntil(timeout: 5) { sut.remoteConfig?.hasFetchedRemoteConfig == true && !integration.isBuffering }
            #expect(integration.currentNetworkPayloadDisableGenerations == PostHogNetworkPayloadDisableGenerations(headers: 1, bodies: 1))

            beforeSendGate.release()
            await drainReplayQueue()
            replayQueue.flush()
            await waitUntil(timeout: 0.5) { !uploadedSnapshots.value.isEmpty }

            let leaked = uploadedSnapshots.value.contains {
                $0.contains("wrap-req-hdr-race")
                    || $0.contains("wrap-resp-hdr-race")
                    || $0.contains("wrap-req-body-race")
                    || $0.contains("wrap-resp-body-race")
                    || $0.contains("/wrapper-race")
            }
            #expect(replayQueue.bufferDepth == 0)
            #expect(replayQueue.depth == 0)
            #expect(!leaked)
        }

        @Test("Toggling capturePerformance.network_timing true -> false -> true advances disable generations and omits payloads")
        func networkTimingToggleTrueFalseTrueOmitsPayloads() async throws {
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json", "X-Resp-Timing": "resp-hdr-timing"],
                    chunks: [Data(#"{"timing_body":"resp-body-timing"}"#.utf8)]
                )
            }
            defer { server.stop() }

            let remoteTimingFlag = ValueBox(true)
            stub(condition: isHost("ph-timing.example.test") && pathStartsWith("/array/")) { _ in
                HTTPStubsResponse(
                    jsonObject: [
                        "sessionRecording": [
                            "endpoint": "/s/",
                            "networkPayloadCapture": [
                                "recordHeaders": true,
                                "recordBody": true,
                            ],
                        ],
                        "capturePerformance": ["network_timing": remoteTimingFlag.value],
                    ],
                    statusCode: 200,
                    headers: ["Content-Type": "application/json"]
                )
            }

            let gate = CallbackGate()
            defer { gate.release() }
            let entered = Counter()
            let (sut, snapshots) = try makeSut(
                host: "https://ph-timing.example.test",
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { req in
                    if req.url.hasSuffix("/timing-toggle"), entered.incrementAndGet() == 1 {
                        gate.waitWhileHeld()
                    }
                    return req
                }
            )
            defer { sut.close() }

            let initialState = sut.sessionReplayNetworkCaptureState()
            var req = URLRequest(url: server.url("/timing-toggle"))
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("req-hdr-timing", forHTTPHeaderField: "X-Req-Timing")
            req.httpBody = Data(#"{"timing_req":"req-body-timing"}"#.utf8)
            _ = try await URLSession.shared.postHogData(for: req, postHog: sut)
            await waitUntil(timeout: 5) { gate.didEnter }

            remoteTimingFlag.value = false
            await reloadRemoteConfigAndSettle(sut)
            remoteTimingFlag.value = true
            await reloadRemoteConfigAndSettle(sut)
            let stateAfterOn = sut.sessionReplayNetworkCaptureState()

            gate.release()
            await settleAsyncCapture(sut)

            let record = try #require(networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/timing-toggle") == true })
            #expect(stateAfterOn.headersDisableGeneration == initialState.headersDisableGeneration + 1)
            #expect(stateAfterOn.bodyDisableGeneration == initialState.bodyDisableGeneration + 1)
            #expect(record["requestHeaders"] == nil)
            #expect(record["responseHeaders"] == nil)
            #expect(record["requestBody"] == nil)
            #expect(record["responseBody"] == nil)
        }

        private final class NonForwardingTaskDelegate: NSObject, URLSessionTaskDelegate {
            private let semaphore = DispatchSemaphore(value: 0)

            func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError _: Error?) {
                semaphore.signal()
            }

            func waitForCompletion(timeout: TimeInterval = 5) async -> Bool {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async { [semaphore] in
                        continuation.resume(returning: semaphore.wait(timeout: .now() + timeout) == .success)
                    }
                }
            }
        }

        private final class BecomeDownloadSessionDelegate: PostHogURLSessionDelegate, URLSessionDownloadDelegate {
            private let didBecomeSemaphore = DispatchSemaphore(value: 0)
            private let finishedSemaphore = DispatchSemaphore(value: 0)
            private let downloadedBytesBox = ValueBox(0)

            var downloadedBytes: Int {
                downloadedBytesBox.value
            }

            func urlSession(
                _: URLSession,
                dataTask _: URLSessionDataTask,
                didReceive _: URLResponse,
                completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
            ) {
                completionHandler(.becomeDownload)
            }

            func urlSession(_: URLSession, dataTask _: URLSessionDataTask, didBecome _: URLSessionDownloadTask) {
                didBecomeSemaphore.signal()
            }

            func urlSession(_: URLSession, downloadTask _: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
                downloadedBytesBox.value = (try? Data(contentsOf: location).count) ?? 0
                finishedSemaphore.signal()
            }

            func waitForDownloadAndCompletion(timeout: TimeInterval = 5) async -> Bool {
                await withCheckedContinuation { continuation in
                    DispatchQueue.global(qos: .utility).async { [didBecomeSemaphore, finishedSemaphore] in
                        let deadline = DispatchTime.now() + timeout
                        let became = didBecomeSemaphore.wait(timeout: deadline) == .success
                        let finished = finishedSemaphore.wait(timeout: deadline) == .success
                        continuation.resume(returning: became && finished)
                    }
                }
            }
        }

        @Test("Task-specific non-forwarding didCompleteWithError delegate cleans up and frees request body")
        func taskSpecificNonForwardingCompletionDelegateFreesRequestBody() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/task-delegate-override" {
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data(#"{"task_delegate":"ok"}"#.utf8)]
                    )
                }
                return ServerResponsePlan()
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let sessionDelegate = CapturingSessionDelegate(postHog: sut)
            let taskDelegate = NonForwardingTaskDelegate()
            let session = URLSession(configuration: .ephemeral, delegate: sessionDelegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            var request = URLRequest(url: server.url("/task-delegate-override"))
            request.httpMethod = "POST"
            request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
            let task = session.uploadTask(with: request, from: Data(repeating: 0x41, count: 2048))
            task.delegate = taskDelegate
            task.resume()

            #expect(await taskDelegate.waitForCompletion())

            // Trigger finishAll() via a follow-up request; the task must finalize and be removed.
            _ = try await performDataTask(URLRequest(url: server.url("/followup")))
            let interceptor = try #require(sut.sessionReplayNetworkPlugin().flatMap {
                Mirror(reflecting: $0).descendant("_interceptor") as? URLSessionInterceptor
            })
            await waitUntil(timeout: 5) {
                self.networkRequests(from: snapshots).contains { ($0["name"] as? String)?.hasSuffix("/task-delegate-override") == true }
                    && interceptor.trackedTaskCountForTesting == 0
            }
            await settleAsyncCapture(sut)

            #expect(sut.isSessionReplayActive())
            #expect(interceptor.trackedTaskCountForTesting == 0)
            #expect(!interceptor.hasScheduledDeferredFinishForTesting)
            let records = networkRequests(from: snapshots).filter { ($0["name"] as? String)?.hasSuffix("/task-delegate-override") == true }
            #expect(records.count == 1)

            // Verify direct interceptor eviction removes the tracked task and its copied request body even after didReceive.
            let activeState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )
            let enqueuedCount = Counter()
            let bodyInterceptor = URLSessionInterceptor(
                getStartState: { activeState },
                getCurrentState: { activeState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { _ in enqueuedCount.increment() },
                getSessionId: { _ in "s-task-del" },
                forwardsDelegateCallbacks: { ($0 as? PostHogURLSessionDelegate)?.targets(sut) == true }
            )
            let directTaskDelegate = NonForwardingTaskDelegate()
            let directTask = session.dataTask(with: URLRequest(url: server.url("/task-delegate-body")))
            directTask.delegate = directTaskDelegate
            bodyInterceptor.taskCreated(
                task: directTask,
                session: session,
                uploadBody: .data(Data(repeating: 0x41, count: 2048)),
                hasCompletionHandler: false
            )
            bodyInterceptor.taskResumed(task: directTask)
            // didReceive on session.delegate must not re-enable expectsDelegateCompletion.
            bodyInterceptor.didReceive(data: Data(#"{"chunk":true}"#.utf8), for: directTask)
            await bodyInterceptor.drainForTesting()
            #expect(bodyInterceptor.trackedTaskCountForTesting == 1)
            directTask.resume()
            #expect(await directTaskDelegate.waitForCompletion())
            let bumpTask = URLSession.shared.dataTask(with: URLRequest(url: server.url("/bump-task-del")))
            bodyInterceptor.taskCompleted(task: bumpTask, responseData: nil, error: nil, isDownloadTask: false)
            await waitUntil(timeout: 5) { bodyInterceptor.trackedTaskCountForTesting == 0 }
            await bodyInterceptor.drainForTesting()

            #expect(enqueuedCount.value == 1)
            #expect(bodyInterceptor.trackedTaskCountForTesting == 0)
        }

        @Test("Orphaned dataTask after becomeDownload frees request body without recording download response body")
        func becomeDownloadOrphanedDataTaskFreesRequestBody() async throws {
            let downloadPayload = Data(#"{"downloaded_secret":"must-not-capture"}"#.utf8)
            let server = try LoopbackHTTPServer { _ in
                ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [downloadPayload]
                )
            }
            defer { server.stop() }

            let (sut, snapshots) = try makeSut(captureNetworkHeaders: true, captureNetworkBodies: true)
            defer { sut.close() }

            let delegate = BecomeDownloadSessionDelegate(postHog: sut)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            var request = URLRequest(url: server.url("/become-download"))
            request.httpMethod = "POST"
            request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
            let task = session.uploadTask(with: request, from: Data(repeating: 0x42, count: 2048))
            task.resume()

            #expect(await delegate.waitForDownloadAndCompletion())
            #expect(delegate.downloadedBytes == downloadPayload.count)

            let interceptor = try #require(sut.sessionReplayNetworkPlugin().flatMap {
                Mirror(reflecting: $0).descendant("_interceptor") as? URLSessionInterceptor
            })
            await settleAsyncCapture(sut)
            // Wait for the 2.0s expectedDelegateCleanupGraceInterval triggered by the replacement downloadTask completion.
            await waitUntil(timeout: 3.5) {
                interceptor.trackedTaskCountForTesting == 0 && !interceptor.hasScheduledDeferredFinishForTesting
            }
            await settleAsyncCapture(sut)

            #expect(sut.isSessionReplayActive())
            #expect(interceptor.trackedTaskCountForTesting == 0)
            #expect(!interceptor.hasScheduledDeferredFinishForTesting)
            let records = networkRequests(from: snapshots)
            #expect(records.allSatisfy { ($0["responseBody"] as? String)?.contains("must-not-capture") != true })

            // Verify orphaned eviction removes the tracked task and its copied request body without calling finalize/enqueuePostCopy.
            let activeState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )
            let enqueuedCount = Counter()
            let bodyInterceptor = URLSessionInterceptor(
                getStartState: { activeState },
                getCurrentState: { activeState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { _ in enqueuedCount.increment() },
                getSessionId: { _ in "s-become-dl" },
                forwardsDelegateCallbacks: { _ in true }
            )
            let directDelegate = BecomeDownloadSessionDelegate(postHog: sut)
            let directSession = URLSession(configuration: .ephemeral, delegate: directDelegate, delegateQueue: nil)
            defer { directSession.finishTasksAndInvalidate() }
            let directTask = directSession.dataTask(with: URLRequest(url: server.url("/become-download-body")))
            bodyInterceptor.taskCreated(
                task: directTask,
                session: directSession,
                uploadBody: .data(Data(repeating: 0x42, count: 2048)),
                hasCompletionHandler: false
            )
            await bodyInterceptor.drainForTesting()
            #expect(bodyInterceptor.trackedTaskCountForTesting == 1)
            directTask.resume()
            #expect(await directDelegate.waitForDownloadAndCompletion())
            // Simulate the replacement download task completing (untracked key) triggering finishAll().
            let untrackedDownloadTask = directSession.downloadTask(with: URLRequest(url: server.url("/untracked-dl")))
            bodyInterceptor.didComplete(task: untrackedDownloadTask, error: nil)
            await waitUntil(timeout: 3.5) { bodyInterceptor.trackedTaskCountForTesting == 0 }
            await bodyInterceptor.drainForTesting()

            #expect(enqueuedCount.value == 0)
            #expect(bodyInterceptor.trackedTaskCountForTesting == 0)
        }

        @Test("uploadTask with unowned bytesNoCopy freed in completion handler captures owned copy")
        func uploadWithUnownedBytesNoCopyFreedInCompletionHandlerCapturesOwnedCopy() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/unowned-upload" {
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data(#"{"uploaded":true}"#.utf8)]
                    )
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"blocker":true}"#.utf8)]
                )
            }
            defer { server.stop() }

            let gate = CallbackGate()
            defer { gate.release() }
            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { req in
                    if req.url.hasSuffix("/gate-blocker") {
                        gate.waitWhileHeld()
                    }
                    return req
                }
            )
            defer { sut.close() }

            // Hold postCopyQueue on /gate-blocker so /unowned-upload is guaranteed to be
            // cleaned/decoded only after the upload completion handler poisons and frees raw.
            _ = try await performDataTask(URLRequest(url: server.url("/gate-blocker")))
            await waitUntil(timeout: 5) { gate.didEnter }

            let byteCount = 65_536
            let reqPrefix = #"{"kind":"unowned-upload","pad":""#
            let reqSuffix = #""}"#
            let expectedPayload = reqPrefix + String(repeating: "a", count: byteCount - reqPrefix.utf8.count - reqSuffix.utf8.count) + reqSuffix
            let expectedData = Data(expectedPayload.utf8)
            #expect(expectedData.count == byteCount)

            let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 1)
            expectedData.withUnsafeBytes { buffer in
                if let base = buffer.baseAddress {
                    raw.copyMemory(from: base, byteCount: byteCount)
                }
            }
            let rawBox = ValueBox<UnsafeMutableRawPointer?>(raw)
            defer {
                if let ptr = rawBox.value {
                    rawBox.value = nil
                    ptr.deallocate()
                }
            }

            let unownedBody = Data(bytesNoCopy: raw, count: byteCount, deallocator: .none)
            var uploadRequest = URLRequest(url: server.url("/unowned-upload"))
            uploadRequest.httpMethod = "POST"
            uploadRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")

            let freedInCompletion = Counter()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let task = URLSession.shared.uploadTask(with: uploadRequest, from: unownedBody) { _, _, error in
                    if let ptr = rawBox.value {
                        rawBox.value = nil
                        ptr.initializeMemory(as: UInt8.self, repeating: 0xFF, count: byteCount)
                        ptr.deallocate()
                        freedInCompletion.increment()
                    }
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: ())
                    }
                }
                task.resume()
            }

            #expect(freedInCompletion.value == 1)
            // Ensure taskCompleted has enqueued the upload record onto postCopyQueue while gate is still held.
            let interceptor = try #require(sut.sessionReplayNetworkPlugin().flatMap {
                Mirror(reflecting: $0).descendant("_interceptor") as? URLSessionInterceptor
            })
            await interceptor.drainForTesting()

            gate.release()
            await settleAsyncCapture(sut)

            let serverUpload = try #require(server.requests.first { $0.target == "/unowned-upload" })
            #expect(serverUpload.body == expectedData)

            let capturedUpload = try #require(
                networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/unowned-upload") == true }
            )
            #expect(capturedUpload["requestBody"] as? String == expectedPayload)
            #expect(capturedUpload["responseBody"] as? String == #"{"uploaded":true}"#)

            // Direct prepareRequestBodyInput check: poison + deallocate immediately after hook returns.
            let directReqRaw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 1)
            expectedData.withUnsafeBytes { buffer in
                if let base = buffer.baseAddress {
                    directReqRaw.copyMemory(from: base, byteCount: byteCount)
                }
            }
            let unownedReq = Data(bytesNoCopy: directReqRaw, count: byteCount, deallocator: .none)
            let preparedReq = URLSessionInterceptor.prepareRequestBodyInput(
                request: uploadRequest,
                uploadBody: .data(unownedReq),
                url: uploadRequest.url,
                captureBodies: true
            )
            directReqRaw.initializeMemory(as: UInt8.self, repeating: 0x00, count: byteCount)
            directReqRaw.deallocate()

            guard case let .data(copiedReq) = preparedReq else {
                Issue.record("Expected .data from prepareRequestBodyInput, got \(preparedReq)")
                return
            }
            #expect(copiedReq == expectedData)
            #expect(String(data: copiedReq, encoding: .utf8) == expectedPayload)

            // Direct prepareResponseBodyInput check: poison + deallocate immediately after hook returns.
            let respPrefix = #"{"kind":"unowned-response","pad":""#
            let respSuffix = #""}"#
            let expectedRespPayload = respPrefix + String(repeating: "b", count: byteCount - respPrefix.utf8.count - respSuffix.utf8.count) + respSuffix
            let expectedRespData = Data(expectedRespPayload.utf8)
            #expect(expectedRespData.count == byteCount)

            let directRespRaw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 1)
            expectedRespData.withUnsafeBytes { buffer in
                if let base = buffer.baseAddress {
                    directRespRaw.copyMemory(from: base, byteCount: byteCount)
                }
            }
            let unownedResp = Data(bytesNoCopy: directRespRaw, count: byteCount, deallocator: .none)
            let httpResponse = try #require(
                HTTPURLResponse(
                    url: server.url("/unowned-upload"),
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )
            )
            let preparedResp = URLSessionInterceptor.prepareResponseBodyInput(
                data: unownedResp,
                url: uploadRequest.url,
                httpMethod: "POST",
                response: httpResponse,
                error: nil,
                isDownloadTask: false,
                captureBodies: true
            )
            directRespRaw.initializeMemory(as: UInt8.self, repeating: 0xFF, count: byteCount)
            directRespRaw.deallocate()

            #expect(preparedResp.sawBytes == true)
            guard case let .data(copiedResp) = preparedResp.input else {
                Issue.record("Expected .data from prepareResponseBodyInput, got \(preparedResp.input)")
                return
            }
            #expect(copiedResp == expectedRespData)
            #expect(String(data: copiedResp, encoding: .utf8) == expectedRespPayload)
        }

        private final class UnownedChunkForwardingDelegate: PostHogURLSessionDelegate {
            private let targetPostHog: PostHogSDK
            private let payload: Data
            private let lock = NSLock()
            private var forwarded = false
            private var isCompleted = false
            let poisonedAndFreedCount = Counter()

            init(postHog: PostHogSDK, payload: Data) {
                targetPostHog = postHog
                self.payload = payload
                super.init(postHog: postHog)
            }

            override func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive _: Data) {
                let shouldForward = lock.withLock { () -> Bool in
                    guard !forwarded else { return false }
                    forwarded = true
                    return true
                }
                guard shouldForward else { return }

                let byteCount = payload.count
                let raw = UnsafeMutableRawPointer.allocate(byteCount: byteCount, alignment: 1)
                payload.withUnsafeBytes { buffer in
                    if let base = buffer.baseAddress {
                        raw.copyMemory(from: base, byteCount: byteCount)
                    }
                }
                let unownedChunk = Data(bytesNoCopy: raw, count: byteCount, deallocator: .none)
                PostHogURLSessionDelegate.didReceive(data: unownedChunk, for: dataTask, postHog: targetPostHog)
                raw.initializeMemory(as: UInt8.self, repeating: 0xFF, count: byteCount)
                raw.deallocate()
                poisonedAndFreedCount.increment()
            }

            override func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
                super.urlSession(session, task: task, didCompleteWithError: error)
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

        @Test("PostHogURLSessionDelegate.didReceive with unowned bytesNoCopy captures owned copy before caller frees")
        func delegateDidReceiveWithUnownedBytesNoCopyCapturesOwnedCopy() async throws {
            let server = try LoopbackHTTPServer { req in
                if req.target == "/unowned-delegate" {
                    return ServerResponsePlan(
                        headers: ["Content-Type": "application/json"],
                        chunks: [Data("x".utf8)],
                        chunked: true
                    )
                }
                return ServerResponsePlan(
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"blocker":true}"#.utf8)]
                )
            }
            defer { server.stop() }

            let gate = CallbackGate()
            defer { gate.release() }
            let (sut, snapshots) = try makeSut(
                captureNetworkHeaders: true,
                captureNetworkBodies: true,
                maskCallback: { req in
                    if req.url.hasSuffix("/delegate-gate-blocker") {
                        gate.waitWhileHeld()
                    }
                    return req
                }
            )
            defer { sut.close() }

            // Hold postCopyQueue so /unowned-delegate is guaranteed to be cleaned/decoded
            // only after didReceive has poisoned and freed the caller's raw buffer.
            _ = try await performDataTask(URLRequest(url: server.url("/delegate-gate-blocker")))
            await waitUntil(timeout: 5) { gate.didEnter }

            let byteCount = 65_536
            let prefix = #"{"kind":"unowned-delegate","pad":""#
            let suffix = #""}"#
            let expectedPayload = prefix + String(repeating: "d", count: byteCount - prefix.utf8.count - suffix.utf8.count) + suffix
            let expectedData = Data(expectedPayload.utf8)
            #expect(expectedData.count == byteCount)

            let delegate = UnownedChunkForwardingDelegate(postHog: sut, payload: expectedData)
            let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }

            session.dataTask(with: URLRequest(url: server.url("/unowned-delegate"))).resume()
            #expect(await delegate.waitForCompletion())
            #expect(delegate.poisonedAndFreedCount.value == 1)

            let interceptor = try #require(sut.sessionReplayNetworkPlugin().flatMap {
                Mirror(reflecting: $0).descendant("_interceptor") as? URLSessionInterceptor
            })
            await interceptor.drainForTesting()

            gate.release()
            await settleAsyncCapture(sut)

            let captured = try #require(
                networkRequests(from: snapshots).first { ($0["name"] as? String)?.hasSuffix("/unowned-delegate") == true }
            )
            #expect(captured["responseBody"] as? String == expectedPayload)
        }

        @Test("taskResumed skips untracked and completion-handler tasks before probing forwardsDelegateCallbacks")
        func taskResumedSkipsUntrackedAndCompletionHandlerTasks() async {
            let activeState = PostHogSessionReplayNetworkCaptureState(
                replayActive: true,
                explicitlyStopped: false,
                replayActivationGeneration: 1,
                stopGeneration: 0,
                lifecycleGeneration: 0,
                remoteNetworkTimingEnabled: true,
                remoteRecordHeaders: true,
                remoteRecordBody: true
            )
            let forwardsCalls = Counter()
            let probedDelegates = ValueBox<[ObjectIdentifier]>([])
            let interceptor = URLSessionInterceptor(
                getStartState: { activeState },
                getCurrentState: { activeState },
                shouldCaptureHeaders: { _ in true },
                shouldCaptureBodies: { _ in true },
                shouldCaptureRequest: { _ in true },
                enqueuePostCopy: { _ in },
                getSessionId: { _ in "s-task-resumed" },
                forwardsDelegateCallbacks: { delegate in
                    forwardsCalls.increment()
                    if let delegate {
                        var list = probedDelegates.value
                        list.append(ObjectIdentifier(delegate))
                        probedDelegates.value = list
                    }
                    return false
                }
            )

            let session = URLSession(configuration: .ephemeral)
            defer { session.finishTasksAndInvalidate() }
            let url = URL(string: "https://example.test/task-resumed")!

            // 1. Untracked task with URLSessionTaskDelegate does not call forwardsDelegateCallbacks.
            let untrackedTask = session.dataTask(with: URLRequest(url: url))
            let untrackedDelegate = NonForwardingTaskDelegate()
            untrackedTask.delegate = untrackedDelegate
            interceptor.taskResumed(task: untrackedTask)
            #expect(forwardsCalls.value == 0)
            #expect(probedDelegates.value.isEmpty)

            // 2. Tracked task with hasCompletionHandler: true does not call forwardsDelegateCallbacks.
            let completionTask = session.dataTask(with: URLRequest(url: url))
            let completionDelegate = NonForwardingTaskDelegate()
            completionTask.delegate = completionDelegate
            interceptor.taskCreated(task: completionTask, session: session, hasCompletionHandler: true)
            await interceptor.drainForTesting()
            interceptor.taskResumed(task: completionTask)
            #expect(forwardsCalls.value == 0)
            #expect(probedDelegates.value.isEmpty)

            // 3. Newly created delegate task (hasCompletionHandler: false) calls forwardsDelegateCallbacks
            // even before drainForTesting() while only in pendingDelegateCreationTasks.
            let delegateTask = session.dataTask(with: URLRequest(url: url))
            let delegateTaskDelegate = NonForwardingTaskDelegate()
            delegateTask.delegate = delegateTaskDelegate
            interceptor.taskCreated(task: delegateTask, session: session, hasCompletionHandler: false)
            let callsBeforeResume = forwardsCalls.value
            interceptor.taskResumed(task: delegateTask)
            #expect(forwardsCalls.value == callsBeforeResume + 1)
            #expect(probedDelegates.value == [ObjectIdentifier(delegateTaskDelegate)])

            await interceptor.drainForTesting()
        }
    }
#endif
