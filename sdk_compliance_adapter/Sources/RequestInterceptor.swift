import Foundation
import PostHog

#if os(Linux)
    import zlibLinux
#else
    import zlib
#endif

/// Tracks HTTP requests made by the PostHog SDK
struct TrackedRequest: Codable {
    let timestampMs: Int64
    let statusCode: Int
    let retryAttempt: Int
    let eventCount: Int
    let uuidList: [String]

    enum CodingKeys: String, CodingKey {
        case timestampMs = "timestamp_ms"
        case statusCode = "status_code"
        case retryAttempt = "retry_attempt"
        case eventCount = "event_count"
        case uuidList = "uuid_list"
    }
}

/// URLProtocol subclass that intercepts all HTTP requests
class RequestInterceptor: URLProtocol {
    static var trackedRequests: [TrackedRequest] = []
    static var totalEventsSent: Int = 0
    /// Sent as `flag_keys_to_evaluate` in the SDK's `/flags` requests.
    static var flagKeysToEvaluate: [String] = []

    private static let condition = NSCondition()
    private static var _inFlightCount = 0
    private static var _generation = 0
    private static let proxySession = URLSession(configuration: .default)

    /// Header that tags each request with the generation of the SDK instance that sent it.
    /// A closed SDK can still send a flush it scheduled before close(); without the tag that
    /// request lands in the next test's mock window, where it uses up scripted responses and
    /// adds events the test never captured. Only intercepted (capture and flags) requests are
    /// fenced, and the header is stripped before they are forwarded.
    static let generationHeader = "X-Compliance-Adapter-Generation"

    /// The generation the current SDK instance sends.
    static var generation: Int {
        condition.lock()
        defer { condition.unlock() }
        return _generation
    }

    /// Fails every later request from the current SDK instance. Call before close(): close()
    /// doesn't cancel a flush the SDK already scheduled.
    static func fenceOffCurrentSDK() {
        condition.lock()
        _generation += 1
        condition.unlock()
    }

    private static func isCurrent(_ generation: Int) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return generation == _generation
    }

    static var inFlightCount: Int {
        condition.lock()
        defer { condition.unlock() }
        return _inFlightCount
    }

    /// Counts the request as in flight and returns its generation, or returns nil for a request
    /// from a fenced-off SDK. Checked and counted under one lock, so a fence can't land between.
    private static func startInFlightIfCurrent(_ request: URLRequest) -> Int? {
        condition.lock()
        defer { condition.unlock() }
        guard request.value(forHTTPHeaderField: generationHeader) == String(_generation) else { return nil }
        _inFlightCount += 1
        condition.broadcast()
        return _generation
    }

    /// Uncounts a request started in `generation`. A fence is always followed by reset(), which
    /// clears the count, so a request from an older generation isn't decremented again.
    private static func endInFlight(generation: Int) {
        condition.lock()
        if generation == _generation {
            _inFlightCount = max(0, _inFlightCount - 1)
        }
        condition.broadcast()
        condition.unlock()
    }

    /// Returns once the in-flight count has been 0 for `stabilityWindow` after seeing at least
    /// one request, or after `gracePeriod` if nothing flew. Times out after `timeout`.
    static func waitForFlushSettle(
        timeout: TimeInterval = 30.0,
        gracePeriod: TimeInterval = 0.1,
        stabilityWindow: TimeInterval = 2.5
    ) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let absoluteDeadline = Date().addingTimeInterval(timeout)
                var sawRequest = false
                var idleSince: Date?

                condition.lock()
                defer { condition.unlock() }

                while Date() < absoluteDeadline {
                    if _inFlightCount > 0 {
                        sawRequest = true
                        idleSince = nil
                    } else if idleSince == nil {
                        idleSince = Date()
                    }

                    let wakeBy: Date = {
                        guard let since = idleSince else { return absoluteDeadline }
                        let window = sawRequest ? stabilityWindow : gracePeriod
                        return min(since.addingTimeInterval(window), absoluteDeadline)
                    }()

                    if Date() >= wakeBy {
                        if _inFlightCount == 0 {
                            continuation.resume()
                            return
                        }
                        continue
                    }

                    condition.wait(until: wakeBy)
                }
                print("[INTERCEPTOR] waitForFlushSettle timed out after \(timeout)s with \(_inFlightCount) in flight")
                continuation.resume()
            }
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        // Only intercept requests to the mock server (not to real PostHog endpoints)
        guard let url = request.url else { return false }

        // Intercept capture and flags endpoints, but not /config
        let urlString = url.absoluteString
        if isFlagsRequest(request) || urlString.contains("/i/v1/analytics/events") || urlString.contains("/i/v1/ai/events")
            || urlString.contains("/e/") || urlString.contains("/s/"),
            !urlString.contains("/config")
        {
            print("[INTERCEPTOR] Can handle: \(urlString)")
            return true
        }

        return false
    }

    private static func isFlagsRequest(_ request: URLRequest) -> Bool {
        request.url?.path.hasPrefix("/flags") == true
    }

    /// Adds the fields that the harness tests on server SDKs and this client SDK doesn't send.
    private static func addingServerFields(toFlagsBody body: Data) -> Data {
        guard var json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return body }
        json["flag_keys_to_evaluate"] = flagKeysToEvaluate
        json["group_properties"] = json["group_properties"] ?? [String: Any]()
        return (try? JSONSerialization.data(withJSONObject: json)) ?? body
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let request = self.request
        print("[INTERCEPTOR] startLoading called for: \(request.url?.absoluteString ?? "nil")")

        guard let generation = Self.startInFlightIfCurrent(request) else {
            print("[INTERCEPTOR] Dropping request from a closed SDK instance: \(request.url?.absoluteString ?? "nil")")
            client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
            return
        }

        // Capture the request body BEFORE sending. Upload tasks may provide the body
        // as a stream rather than httpBody, so normalize it onto the proxied request.
        let isFlagsRequest = Self.isFlagsRequest(request)
        var requestBody = Self.extractBody(from: request)
        var proxiedRequest = request
        proxiedRequest.setValue(nil, forHTTPHeaderField: Self.generationHeader)
        if isFlagsRequest {
            requestBody = requestBody.map(Self.addingServerFields)
            // It may still hold the length of the SDK's own body.
            proxiedRequest.setValue(nil, forHTTPHeaderField: "Content-Length")
        }
        if let requestBody {
            proxiedRequest.httpBody = requestBody
        }

        // Actually perform the request. Keep the proxy session alive for the process;
        // a local URLSession can be deallocated while the task is still running, which
        // leaves /flush waiting forever for in-flight interception to settle.
        let task = Self.proxySession.dataTask(with: proxiedRequest) { [weak self] data, response, error in
            // Decrement only after every URLProtocol client callback has fired, so the SDK
            // has fully processed the response (including any sync retry/queue hand-off)
            // before waitForFlushSettle can see in-flight = 0.
            defer { Self.endInFlight(generation: generation) }
            print("[INTERCEPTOR] Task completed for: \(proxiedRequest.url?.absoluteString ?? "nil"), error: \(error?.localizedDescription ?? "none")")
            guard let self = self else { return }
            // Sent before a reset but answered after it: don't track it as the next test's request.
            if !Self.isCurrent(generation) {
                self.client?.urlProtocol(self, didFailWithError: URLError(.cancelled))
                return
            }

            if let error = error {
                self.client?.urlProtocol(self, didFailWithError: error)
                return
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                self.client?.urlProtocolDidFinishLoading(self)
                return
            }

            // Track the request (pass the captured body). /state reports capture requests only.
            if !isFlagsRequest {
                self.trackRequest(request: proxiedRequest, response: httpResponse, requestBody: requestBody)
            }

            // Forward the response to the client in URLProtocol's expected order.
            self.client?.urlProtocol(self, didReceive: httpResponse, cacheStoragePolicy: .notAllowed)
            if let data = data {
                self.client?.urlProtocol(self, didLoad: data)
            }
            self.client?.urlProtocolDidFinishLoading(self)
        }
        task.resume()
    }

    override func stopLoading() {
        // Nothing to do
    }

    private static func extractBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }

        guard let stream = request.httpBodyStream else {
            return nil
        }

        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 16 * 1024
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 {
                data.append(buffer, count: read)
            } else {
                break
            }
        }

        return data.isEmpty ? nil : data
    }

    private func trackRequest(request: URLRequest, response: HTTPURLResponse, requestBody: Data?) {
        guard let url = request.url else { return }

        print("[INTERCEPTOR] Tracking request to: \(url.absoluteString)")
        print("[INTERCEPTOR] Status code: \(response.statusCode)")

        var events: [[String: Any]] = []
        var eventCount = 0
        var uuidList: [String] = []

        // Parse the request body to extract events
        print("[INTERCEPTOR] requestBody is nil: \(requestBody == nil), size: \(requestBody?.count ?? 0)")
        if let bodyData = requestBody {
            print("[INTERCEPTOR] Parsing body data, size: \(bodyData.count)")
            do {
                // Try to decompress if it's gzipped using the PostHog SDK's gunzipped() method
                let decompressed: Data
                if let contentEncoding = request.allHTTPHeaderFields?["Content-Encoding"],
                   contentEncoding.contains("gzip")
                {
                    // Use the same gunzipped() method that PostHog SDK uses
                    decompressed = try bodyData.gunzipped()
                    print("[INTERCEPTOR] Decompressed gzipped payload")
                } else {
                    decompressed = bodyData
                }

                if let json = try JSONSerialization.jsonObject(with: decompressed) as? [String: Any] {
                    // Capture V1 format: {"created_at": "...", "batch": [...]}.
                    if let batch = json["batch"] as? [[String: Any]] {
                        events = batch
                        print("[INTERCEPTOR] Found batch with \(events.count) events")
                    }
                } else if let jsonArray = try? JSONSerialization.jsonObject(with: decompressed) as? [[String: Any]] {
                    // Client SDK format: [{event}, {event}, ...]
                    events = jsonArray
                    print("[INTERCEPTOR] Found array with \(events.count) events")
                }

                eventCount = events.count
                uuidList = events.compactMap { $0["uuid"] as? String }

                print("[INTERCEPTOR] Extracted \(eventCount) events with UUIDs: \(uuidList)")
            } catch {
                print("[INTERCEPTOR] Error parsing request body: \(error)")
            }
        }

        // Capture v1 numbers each send in `PostHog-Attempt`, starting at 1.
        let attempt = request.value(forHTTPHeaderField: "PostHog-Attempt").flatMap { Int($0) } ?? 1
        let retryCount = max(attempt - 1, 0)

        let trackedRequest = TrackedRequest(
            timestampMs: Int64(Date().timeIntervalSince1970 * 1000),
            statusCode: response.statusCode,
            retryAttempt: retryCount,
            eventCount: eventCount,
            uuidList: uuidList
        )

        RequestInterceptor.trackedRequests.append(trackedRequest)

        if response.statusCode == 200 {
            RequestInterceptor.totalEventsSent += eventCount
            print("[INTERCEPTOR] Successfully sent \(eventCount) events (total: \(RequestInterceptor.totalEventsSent))")
        }
    }

    static func reset() {
        trackedRequests = []
        totalEventsSent = 0
        flagKeysToEvaluate = []
        condition.lock()
        _inFlightCount = 0
        condition.broadcast()
        condition.unlock()
        print("[INTERCEPTOR] Reset state")
    }
}

// MARK: - Gzip Decompression Extension

// Based on https://github.com/1024jp/GzipSwift (MIT License)
// Also used in PostHog SDK at PostHog/Utils/Data+Gzip.swift

private enum GzipConstants {
    static let maxWindowBits = MAX_WBITS
    static let chunk = 1 << 14
    static let streamSize = MemoryLayout<z_stream>.size
}

extension Data {
    /// Decompress gzip data
    func gunzipped() throws -> Data {
        guard !isEmpty else {
            return Data()
        }

        var data = Data(capacity: count * 2)
        var totalIn: uLong = 0
        var totalOut: uLong = 0

        repeat {
            var stream = z_stream()
            var status: Int32

            let wBits = GzipConstants.maxWindowBits + 32
            status = inflateInit2_(&stream, wBits, ZLIB_VERSION, Int32(GzipConstants.streamSize))

            guard status == Z_OK else {
                throw NSError(domain: "gunzip", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "inflateInit2 failed"])
            }

            repeat {
                if Int(totalOut + stream.total_out) >= data.count {
                    data.count += count / 2
                }

                let inputCount = count
                let outputCount = data.count

                withUnsafeBytes { (inputPointer: UnsafeRawBufferPointer) in
                    let inputStartPosition = totalIn + stream.total_in
                    let baseAddress = inputPointer.bindMemory(to: Bytef.self).baseAddress!
                    stream.next_in = UnsafeMutablePointer<Bytef>(mutating: baseAddress)
                        .advanced(by: Int(inputStartPosition))
                    stream.avail_in = uInt(inputCount) - uInt(inputStartPosition)

                    data.withUnsafeMutableBytes { (outputPointer: UnsafeMutableRawBufferPointer) in
                        let outputStartPosition = totalOut + stream.total_out
                        stream.next_out = outputPointer.bindMemory(to: Bytef.self).baseAddress!.advanced(by: Int(outputStartPosition))
                        stream.avail_out = uInt(outputCount) - uInt(outputStartPosition)

                        status = inflate(&stream, Z_SYNC_FLUSH)

                        stream.next_out = nil
                    }

                    stream.next_in = nil
                }
            } while status == Z_OK

            totalIn += stream.total_in

            guard inflateEnd(&stream) == Z_OK, status == Z_STREAM_END else {
                throw NSError(domain: "gunzip", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "inflate failed"])
            }

            totalOut += stream.total_out

        } while totalIn < count

        data.count = Int(totalOut)

        return data
    }
}
