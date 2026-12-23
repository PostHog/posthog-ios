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
            expectActive: Bool = true,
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

            await waitUntil(timeout: 5) { self.networkRequests(from: snapshots).count == 2 }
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
    }
#endif
