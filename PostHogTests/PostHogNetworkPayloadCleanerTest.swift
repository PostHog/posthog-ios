#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    @testable import PostHog
    import Testing

    @Suite("Remote Network Payload Capture")
    struct PostHogRemoteNetworkPayloadCaptureTest {
        private func config(payloadCapture: Any?) -> [String: Any] {
            guard let payloadCapture else { return ["sessionRecording": ["endpoint": "/s/"]] }
            return ["sessionRecording": ["networkPayloadCapture": payloadCapture]]
        }

        @Test("missing or malformed paths parse to false")
        func missingOrMalformedPathsParseFalse() {
            let configs: [[String: Any]?] = [
                nil,
                [:],
                ["sessionRecording": true],
                ["sessionRecording": "invalid"],
                config(payloadCapture: nil),
                config(payloadCapture: NSNull()),
                config(payloadCapture: "true"),
                config(payloadCapture: ["request": true, "response": true]),
                config(payloadCapture: [true, true]),
            ]

            for remoteConfig in configs {
                let parsed = PostHogRemoteNetworkPayloadCapture.parse(from: remoteConfig)
                #expect(parsed == PostHogRemoteNetworkPayloadCapture(recordHeaders: false, recordBody: false))
            }
        }

        @Test("non-boolean values including numeric 1 and 0 are rejected")
        func nonBooleanValuesRejected() {
            let values: [Any] = [false, NSNull(), "true", 1, 1.0, 0, NSNumber(value: 1), NSNumber(value: 0), ["request": true], [true]]
            for value in values {
                let parsed = PostHogRemoteNetworkPayloadCapture.parse(
                    from: config(payloadCapture: ["recordHeaders": value, "recordBody": value])
                )
                #expect(parsed == PostHogRemoteNetworkPayloadCapture(recordHeaders: false, recordBody: false), "value: \(value)")
            }
        }

        @Test("strict JSON booleans parse independently")
        func jsonBooleansParseIndependently() throws {
            let data = Data(#"{"sessionRecording":{"networkPayloadCapture":{"recordHeaders":true,"recordBody":1}}}"#.utf8)
            let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let parsed = PostHogRemoteNetworkPayloadCapture.parse(from: json)
            #expect(parsed == PostHogRemoteNetworkPayloadCapture(recordHeaders: true, recordBody: false))

            let reversedData = Data(#"{"sessionRecording":{"networkPayloadCapture":{"recordHeaders":false,"recordBody":true}}}"#.utf8)
            let reversedJSON = try #require(JSONSerialization.jsonObject(with: reversedData) as? [String: Any])
            let reversedParsed = PostHogRemoteNetworkPayloadCapture.parse(from: reversedJSON)
            #expect(reversedParsed == PostHogRemoteNetworkPayloadCapture(recordHeaders: false, recordBody: true))
        }

        @Test("resolve combines local and remote flags with logical AND independently")
        func resolveCombinesWithAnd() {
            let locals: [(headers: Bool, bodies: Bool)] = [
                (false, false),
                (false, true),
                (true, false),
                (true, true),
            ]
            let remotes: [PostHogRemoteNetworkPayloadCapture] = [
                .init(recordHeaders: false, recordBody: false),
                .init(recordHeaders: false, recordBody: true),
                .init(recordHeaders: true, recordBody: false),
                .init(recordHeaders: true, recordBody: true),
            ]

            for local in locals {
                for remote in remotes {
                    let resolved = PostHogRemoteNetworkPayloadCapture.resolve(local: local, remote: remote)
                    #expect(resolved.recordHeaders == (local.headers && remote.recordHeaders))
                    #expect(resolved.recordBody == (local.bodies && remote.recordBody))
                }
            }
        }
    }

    @Suite("Network Payload Cleaner")
    struct PostHogNetworkPayloadCleanerTest {
        private func makeSample(url: String = "https://api.example.com/v1/items", method: String? = "POST", status: Int? = 200) -> NetworkSample {
            var sample = NetworkSample(sessionId: "session-1", timeOrigin: Date(timeIntervalSince1970: 1_700_000_000), url: url)
            sample.httpMethod = method
            sample.responseStatus = status
            return sample
        }

        private func makeResponse(
            url: String = "https://api.example.com/v1/items",
            statusCode: Int = 200,
            headers: [String: String]? = ["Content-Type": "application/json"]
        ) throws -> HTTPURLResponse {
            let parsedURL = try #require(URL(string: url))
            return try #require(HTTPURLResponse(url: parsedURL, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: headers))
        }

        private func hexData(_ hex: String) -> Data {
            var bytes: [UInt8] = []
            bytes.reserveCapacity(hex.count / 2)
            var index = hex.startIndex
            while index < hex.endIndex {
                let next = hex.index(index, offsetBy: 2)
                if let byte = UInt8(hex[index ..< next], radix: 16) {
                    bytes.append(byte)
                }
                index = next
            }
            return Data(bytes)
        }

        @Test("stripCredentials removes user, password, and fragment while preserving port and query")
        func stripCredentialsRemovesUserinfoAndFragment() throws {
            let withAll = "https://ada:pw123@api.example.com/v1/items?page=2#frag-secret"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: withAll) == "https://api.example.com/v1/items?page=2")
            #expect(
                PostHogNetworkPayloadCleaner.stripCredentials(from: try #require(URL(string: withAll)))
                    == "https://api.example.com/v1/items?page=2"
            )

            let withPort = "https://user:secret@api.example.com:8443/v1/items?a=1&b=2#section"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: withPort) == "https://api.example.com:8443/v1/items?a=1&b=2")
            #expect(
                PostHogNetworkPayloadCleaner.stripCredentials(from: try #require(URL(string: withPort)))
                    == "https://api.example.com:8443/v1/items?a=1&b=2"
            )

            let userOnly = "https://alice@api.example.com/profile"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: userOnly) == "https://api.example.com/profile")

            let fragmentOnly = "https://api.example.com/v1/items?page=2#frag-secret"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: fragmentOnly) == "https://api.example.com/v1/items?page=2")
            #expect(
                PostHogNetworkPayloadCleaner.stripCredentials(from: try #require(URL(string: fragmentOnly)))
                    == "https://api.example.com/v1/items?page=2"
            )

            let trailingHash = "https://api.example.com/items#"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: trailingHash) == "https://api.example.com/items")
            #expect(
                PostHogNetworkPayloadCleaner.stripCredentials(from: try #require(URL(string: trailingHash)))
                    == "https://api.example.com/items"
            )
        }

        @Test("stripCredentials leaves URLs without credentials or fragment untouched including percent-encoding")
        func stripCredentialsPreservesCleanURL() throws {
            let clean = "https://api.example.com/search?q=hello%20world&path=%2Fv1%2Ffoo&literal=a%2Bb"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: clean) == clean)
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: try #require(URL(string: clean))) == clean)
        }

        @Test("stripCredentials falls back when URLComponents cannot parse a URL with userinfo or fragment")
        func stripCredentialsMalformedFallback() {
            let malformed = "https://user:s3cr3t@bad host/path?a=1"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: malformed) == "https://bad host/path?a=1")

            let malformedWithFragment = "https://user:s3cr3t@bad host/path?a=1#frag-secret"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: malformedWithFragment) == "https://bad host/path?a=1")

            let malformedFragmentOnly = "https://bad host/path?a=1#frag-secret"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: malformedFragmentOnly) == "https://bad host/path?a=1")

            let atInPassword = "https://user:p@ss@example.com/path"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: atInPassword) == "https://example.com/path")
        }

        @Test("isSupportedHTTPURL allows only http and https schemes case-insensitively")
        func supportedHTTPURLSchemes() {
            for allowed in ["http://example.com", "https://example.com", "HTTPS://EXAMPLE.COM/path"] {
                #expect(PostHogNetworkPayloadCleaner.isSupportedHTTPURL(URL(string: allowed)), "expected allowed: \(allowed)")
            }

            for rejected in ["data:text/plain;base64,SGVsbG8=", "file:///tmp/test.json", "ws://example.com/ws", "wss://example.com/ws"] {
                #expect(!PostHogNetworkPayloadCleaner.isSupportedHTTPURL(URL(string: rejected)), "expected rejected: \(rejected)")
            }
            #expect(!PostHogNetworkPayloadCleaner.isSupportedHTTPURL(nil))
        }

        @Test("isWebSocketUpgradeRequest detects Upgrade header containing websocket case-insensitively")
        func webSocketUpgradeDetection() throws {
            let url = try #require(URL(string: "https://api.example.com/socket"))
            var wsRequest = URLRequest(url: url)
            wsRequest.setValue("websocket", forHTTPHeaderField: "Upgrade")
            #expect(PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(wsRequest))

            var mixedCaseRequest = URLRequest(url: url)
            mixedCaseRequest.setValue("WebSocket", forHTTPHeaderField: "upgrade")
            #expect(PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(mixedCaseRequest))

            var multiValueRequest = URLRequest(url: url)
            multiValueRequest.setValue("h2c, WebSocket", forHTTPHeaderField: "Upgrade")
            #expect(PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(multiValueRequest))

            var h2cRequest = URLRequest(url: url)
            h2cRequest.setValue("h2c", forHTTPHeaderField: "Upgrade")
            #expect(!PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(h2cRequest))

            let plainRequest = URLRequest(url: url)
            #expect(!PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(plainRequest))
            #expect(!PostHogNetworkPayloadCleaner.isWebSocketUpgradeRequest(nil))
        }

        @Test("cleanHeaders lowercases keys, joins duplicate case variants, and redacts all 13 exact sensitive names")
        func cleanHeadersRedactsExactNames() {
            let exactNames = [
                "Authorization",
                "X-Forwarded-For",
                "Cookie",
                "Set-Cookie",
                "X-Api-Key",
                "X-Real-Ip",
                "Remote-Addr",
                "Forwarded",
                "Proxy-Authorization",
                "X-Csrf-Token",
                "X-Csrftoken",
                "X-Xsrf-Token",
                "Location",
            ]

            for name in exactNames {
                #expect(PostHogNetworkPayloadCleaner.isSensitiveHeader(name), "expected sensitive: \(name)")
                let cleaned = PostHogNetworkPayloadCleaner.cleanHeaders([name: "top-secret-value"])
                #expect(cleaned[name.lowercased()] == "redacted")
            }

            let nonSensitiveLocationHeaders = [
                "Content-Location": "/v1/items/42",
                "X-Geo-Location": "37.77,-122.41",
                "X-User-Location": "London",
            ]
            let cleanedLocations = PostHogNetworkPayloadCleaner.cleanHeaders(nonSensitiveLocationHeaders)
            for (name, value) in nonSensitiveLocationHeaders {
                #expect(!PostHogNetworkPayloadCleaner.isSensitiveHeader(name), "expected non-sensitive: \(name)")
                #expect(cleanedLocations[name.lowercased()] == value, "expected unredacted: \(name)")
            }

            let mixed = PostHogNetworkPayloadCleaner.cleanHeaders([
                "Content-Type": "application/json",
                "X-Custom": "first",
                "x-custom": "second",
                "Accept": "application/json",
            ])
            #expect(mixed["content-type"] == "application/json")
            #expect(mixed["accept"] == "application/json")
            #expect(mixed["x-custom"] == "first, second")
        }

        @Test("cleanHeaders redacts all 15 sensitive substrings")
        func cleanHeadersRedactsSubstrings() {
            let headers = [
                "X-Gist-Encoded-User-Token": "tok",
                "X-My-Auth-Header": "a",
                "X-Client-Secret-V2": "s",
                "X-Session-Id": "sid",
                "My-Api-Key-Header": "k1",
                "My-Apikey-Header": "k2",
                "My-Api_Key": "k3",
                "X-Credential-Id": "cred",
                "X-User-Password": "pw",
                "X-My-Passwd": "pw2",
                "X-Tracking-Cookie-Id": "c",
                "X-Custom-Csrf": "csrf",
                "X-Xsrf-Header": "xsrf",
                "X-Firebase-AppCheck": "appcheck-tok",
                "X-JWT": "jwt-val",
                "X-JWT-Assertion": "jwt-assertion-val",
            ]

            let cleaned = PostHogNetworkPayloadCleaner.cleanHeaders(headers)
            for (name, _) in headers {
                #expect(PostHogNetworkPayloadCleaner.isSensitiveHeader(name), "expected sensitive: \(name)")
                #expect(cleaned[name.lowercased()] == "redacted", "expected redacted: \(name)")
            }
        }

        @Test("binary, protobuf, ConnectRPC, gRPC content types and SSE responses skip bodies")
        func binaryAndSSESkipBodies() throws {
            let binaryTypes = [
                "image/png",
                "VIDEO/MP4",
                "audio/mpeg",
                "font/woff2",
                "application/octet-stream",
                "application/pdf",
                "application/zip",
                "application/wasm; charset=binary",
                "application/proto",
                "application/connect+proto",
                "application/grpc+proto",
                "application/grpc-web",
                "application/grpc",
                "application/x-protobuf",
                "application/protobuf",
                "application/x-google-protobuf",
                "application/vnd.google.protobuf; charset=binary",
            ]
            let payload = Data("not-actually-binary".utf8)
            let url = try #require(URL(string: "https://api.example.com/upload"))

            for contentType in binaryTypes {
                #expect(PostHogNetworkPayloadCleaner.isBinaryContentType(contentType))
                let reqBody = PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(payload),
                    url: url,
                    rawHeaders: ["Content-Type": contentType]
                )
                #expect(reqBody == .none, "request binary type: \(contentType)")

                let response = try makeResponse(headers: ["Content-Type": contentType])
                let resBody = PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(payload),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: response,
                    error: nil,
                    url: url
                )
                #expect(resBody == .none, "response binary type: \(contentType)")
            }

            let sseResponse = try makeResponse(headers: ["Content-Type": "text/event-stream; charset=utf-8"])
            let sseBody = PostHogNetworkPayloadCleaner.prepareResponseBody(
                input: .data(Data("data: hello\n\n".utf8)),
                sawBodyBytes: true,
                httpMethod: "GET",
                response: sseResponse,
                error: nil,
                url: url
            )
            #expect(sseBody == .none)
        }

        @Test("request Content-Encoding skips non-identity in Step 1 while identity and decompressed responses are kept")
        func contentEncodingRules() throws {
            let url = try #require(URL(string: "https://api.example.com/events"))
            let deniedURL = try #require(URL(string: "https://api.segment.io/v1/t"))
            let body = Data(#"{"ok":true}"#.utf8)

            for encoding in ["gzip", "br", "deflate", "zstd", "identity, gzip"] {
                #expect(PostHogNetworkPayloadCleaner.hasNonIdentityContentEncoding(["Content-Encoding": encoding]))
                #expect(
                    PostHogNetworkPayloadCleaner.prepareRequestBody(
                        input: .data(body),
                        url: deniedURL,
                        rawHeaders: ["Content-Type": "application/json", "Content-Encoding": encoding]
                    ) == .none,
                    "expected request omitted for \(encoding)"
                )
            }

            // Multiple case-variant Content-Encoding headers must all be inspected.
            #expect(
                PostHogNetworkPayloadCleaner.hasNonIdentityContentEncoding([
                    "Content-Encoding": "identity",
                    "content-encoding": "gzip",
                ])
            )
            #expect(!PostHogNetworkPayloadCleaner.hasNonIdentityContentEncoding(["Content-Encoding": "identity"]))
            #expect(!PostHogNetworkPayloadCleaner.hasNonIdentityContentEncoding(["Content-Encoding": "   ,  "]))
            #expect(!PostHogNetworkPayloadCleaner.hasNonIdentityContentEncoding(nil))

            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(body),
                    url: url,
                    rawHeaders: ["Content-Type": "application/json", "Content-Encoding": "identity"]
                ) == .decoded(#"{"ok":true}"#)
            )

            // URLSession transparently decompresses response bodies while keeping Content-Encoding in allHeaderFields.
            let gzipResponse = try makeResponse(headers: [
                "Content-Type": "application/json",
                "Content-Encoding": "gzip",
                "Content-Length": "67",
            ])
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(body),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: gzipResponse,
                    error: nil,
                    url: url
                ) == .decoded(#"{"ok":true}"#)
            )
        }

        @Test("strict decoding rejects invalid UTF-8 and disallowed ASCII control characters while allowing declared charset and JSON whitespace")
        func strictDecodingAndControlCharacters() throws {
            let url = try #require(URL(string: "https://api.example.com/resource"))
            let invalidUTF8 = Data([0xFF, 0xFE, 0x80])

            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(invalidUTF8),
                    url: url,
                    rawHeaders: ["Content-Type": "application/json"]
                ) == .none
            )

            // No Content-Type header: must not fall back to HTTPURLResponse.textEncodingName / Latin-1 mojibake.
            let headerlessResponse = try makeResponse(headers: nil)
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(invalidUTF8),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: headerlessResponse,
                    error: nil,
                    url: url
                ) == .none
            )

            let latin1Bytes = Data([0x63, 0x61, 0x66, 0xE9]) // "café" in ISO-8859-1
            let latin1Response = try makeResponse(headers: ["Content-Type": "text/plain; charset=iso-8859-1"])
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(latin1Bytes),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: latin1Response,
                    error: nil,
                    url: url
                ) == .decoded("café")
            )

            let unlabelledProtobuf = hexData("0a0f616461406578616d706c652e636f6d121568756e746572322d636f72726563742d686f727365")
            let okResponse = try makeResponse()
            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(unlabelledProtobuf),
                    url: url,
                    rawHeaders: ["Content-Type": "text/plain"]
                ) == .none
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(unlabelledProtobuf),
                    sawBodyBytes: true,
                    httpMethod: "POST",
                    response: okResponse,
                    error: nil,
                    url: url
                ) == .none
            )

            // No Content-Type header on a .png URL: must not rely on HTTPURLResponse.mimeType extension guessing.
            let pngURL = try #require(URL(string: "https://api.example.com/photo.png"))
            let pngHeaderlessResponse = try makeResponse(url: pngURL.absoluteString, headers: nil)
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(Data(#"{"ok":true}"#.utf8)),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: pngHeaderlessResponse,
                    error: nil,
                    url: pngURL
                ) == .decoded(#"{"ok":true}"#)
            )

            for controlByte: UInt8 in [0x00, 0x07, 0x0B, 0x0C, 0x1B, 0x7F] {
                let sample = Data([0x61, controlByte, 0x62])
                #expect(
                    PostHogNetworkPayloadCleaner.prepareRequestBody(
                        input: .data(sample),
                        url: url,
                        rawHeaders: ["Content-Type": "text/plain"]
                    ) == .none,
                    "expected control byte 0x\(String(controlByte, radix: 16)) rejected"
                )
            }

            let validJSON = "{\r\n\t\"note\": \"café\"\n}"
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(Data(validJSON.utf8)),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: nil,
                    url: url
                ) == .decoded(validJSON)
            )
        }

        @Test("Step 1 bodyless, 1xx, 204, 304, HEAD, and Content-Length: 0 precede Step 2 deny list")
        func ineligibleBodiesReturnNone() throws {
            let url = try #require(URL(string: "https://api.example.com/resource"))
            let deniedURL = try #require(URL(string: "https://api.segment.io/v1/t"))
            let data = Data(#"{"ok":true}"#.utf8)
            let okResponse = try makeResponse(statusCode: 200)

            #expect(PostHogNetworkPayloadCleaner.prepareRequestBody(input: .uncapturable, url: url, rawHeaders: ["Content-Type": "application/json"]) == .none)
            #expect(PostHogNetworkPayloadCleaner.prepareRequestBody(input: .data(Data()), url: deniedURL, rawHeaders: ["Content-Type": "application/json"]) == .none)
            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(data),
                    url: deniedURL,
                    rawHeaders: ["Content-Type": "application/json", "Content-Length": "0"]
                ) == .none
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .deniedHost,
                    url: deniedURL,
                    rawHeaders: ["Content-Type": "application/json", "Content-Length": "0"]
                ) == .none
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .uncapturable,
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: nil,
                    url: url
                ) == .none
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(data),
                    sawBodyBytes: true,
                    httpMethod: "HEAD",
                    response: try makeResponse(url: deniedURL.absoluteString, statusCode: 200),
                    error: nil,
                    url: deniedURL
                ) == .none
            )

            for status in [100, 101, 103, 204, 304] {
                #expect(PostHogNetworkPayloadCleaner.isResponseStatusBodyless(status))
                let response = try makeResponse(url: deniedURL.absoluteString, statusCode: status)
                #expect(
                    PostHogNetworkPayloadCleaner.prepareResponseBody(
                        input: .data(data),
                        sawBodyBytes: true,
                        httpMethod: "GET",
                        response: response,
                        error: nil,
                        url: deniedURL
                    ) == .none,
                    "expected status \(status) omitted before deny list"
                )
            }

            let zeroLengthDeniedResponse = try makeResponse(
                url: deniedURL.absoluteString,
                statusCode: 200,
                headers: ["Content-Type": "application/json", "Content-Length": "0"]
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .deniedHost,
                    sawBodyBytes: false,
                    httpMethod: "POST",
                    response: zeroLengthDeniedResponse,
                    error: nil,
                    url: deniedURL
                ) == .none
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(data),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: URLError(.timedOut),
                    url: url
                ) == .none
            )
        }

        @Test("Step 2 deny list and Step 3 declaredTooLarge survive post-header errors while Step 4 and pre-header failures return none")
        func errorPrecedenceAcrossSteps() throws {
            let url = try #require(URL(string: "https://api.example.com/resource"))
            let deniedURL = try #require(URL(string: "https://api.segment.io/v1/t"))
            let deniedResponse = try makeResponse(url: deniedURL.absoluteString, statusCode: 200)
            let largeResponse = try makeResponse(
                url: url.absoluteString,
                statusCode: 200,
                headers: ["Content-Type": "application/json", "Content-Length": "5000000"]
            )
            let okResponse = try makeResponse(url: url.absoluteString, statusCode: 200)
            let timeout = URLError(.timedOut)

            // Step 1: failure before HTTP response headers arrived -> .none even for denied host.
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .deniedHost,
                    sawBodyBytes: false,
                    httpMethod: "POST",
                    response: nil,
                    error: timeout,
                    url: deniedURL
                ) == .none
            )

            // Step 2: denied host placeholder kept after headers arrived despite later error.
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .deniedHost,
                    sawBodyBytes: false,
                    httpMethod: "POST",
                    response: deniedResponse,
                    error: timeout,
                    url: deniedURL
                ) == .marker("api.segment.io is in deny list")
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .none,
                    sawBodyBytes: false,
                    httpMethod: "POST",
                    response: deniedResponse,
                    error: timeout,
                    url: deniedURL
                ) == .marker("api.segment.io is in deny list")
            )

            // Step 3: declaredTooLarge placeholder kept after headers arrived despite later error.
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .declaredTooLarge,
                    sawBodyBytes: false,
                    httpMethod: "GET",
                    response: largeResponse,
                    error: timeout,
                    url: url
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .none,
                    sawBodyBytes: false,
                    httpMethod: "GET",
                    response: largeResponse,
                    error: timeout,
                    url: url
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )

            // Step 4: streamedTooLarge and decoded data are omitted when error != nil.
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .streamedTooLarge,
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: timeout,
                    url: url
                ) == .none
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(Data(#"{"partial":true}"#.utf8)),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: timeout,
                    url: url
                ) == .none
            )
        }

        @Test("all 16 denied host entries return deny-list markers and preserve marker without callback")
        func hostDenyListAllEntries() throws {
            let hosts = [
                "foo.lr-ingest.io",
                "o1.ingest.sentry.io",
                "www.clarity.ms",
                "www.google-analytics.com",
                "region1.analytics.google.com",
                "bam.nr-data.net",
                "auth.datadoghq.com",
                "browser-intake.datadoghq.eu",
                "rum.ddog-gov.com",
                "api.segment.io",
                "hosted.rudderstack.com",
                "api2.amplitude.com",
                "api.mixpanel.com",
                "vars.hotjar.com",
                "in.hotjar.io",
                "rs.fullstory.com",
            ]
            let body = Data(#"{"password":"secret"}"#.utf8)

            for host in hosts {
                #expect(PostHogNetworkPayloadCleaner.isHostDenied(host), "expected denied: \(host)")
                let url = try #require(URL(string: "https://\(host)/v1/collect"))
                let expectedMarker = "\(host.lowercased()) is in deny list"

                #expect(
                    PostHogNetworkPayloadCleaner.prepareRequestBody(
                        input: .data(body),
                        url: url,
                        rawHeaders: ["Content-Type": "application/json"]
                    ) == .marker(expectedMarker)
                )

                let response = try makeResponse(url: url.absoluteString)
                #expect(
                    PostHogNetworkPayloadCleaner.prepareResponseBody(
                        input: .none,
                        sawBodyBytes: true,
                        httpMethod: "POST",
                        response: response,
                        error: nil,
                        url: url
                    ) == .marker(expectedMarker)
                )
            }

            // Ensure a denied host containing "auth" keeps its deny-list marker when default scrubbing runs.
            let datadogURL = try #require(URL(string: "https://auth.datadoghq.com/api/v2/rum"))
            let sample = makeSample(url: datadogURL.absoluteString)
            let updated = try #require(
                PostHogNetworkPayloadCleaner.apply(
                    to: sample,
                    requestURL: datadogURL,
                    rawRequestHeaders: ["Content-Type": "application/json"],
                    requestBodyInput: .data(body),
                    response: makeResponse(url: datadogURL.absoluteString),
                    responseBodyInput: .data(body),
                    sawResponseBodyBytes: true,
                    error: nil,
                    captureHeaders: false,
                    captureBodies: true,
                    maskCallback: nil
                )
            )
            #expect(updated.requestBody == "auth.datadoghq.com is in deny list")
            #expect(updated.responseBody == "auth.datadoghq.com is in deny list")
            #expect(!PostHogNetworkPayloadCleaner.isHostDenied("api.example.com"))
            #expect(!PostHogNetworkPayloadCleaner.isHostDenied("   "))
        }

        @Test("1,000,000-byte bodies are kept in full and larger bodies are replaced by the marker")
        func bodySizeCap() throws {
            let url = try #require(URL(string: "https://api.example.com/bulk"))
            let exactData = Data(repeating: 0x61, count: PostHogNetworkPayloadCleaner.maxBodySizeBytes)
            let overData = Data(repeating: 0x61, count: PostHogNetworkPayloadCleaner.maxBodySizeBytes + 1)
            let okResponse = try makeResponse()

            let exactPrepared = PostHogNetworkPayloadCleaner.prepareRequestBody(
                input: .data(exactData),
                url: url,
                rawHeaders: ["Content-Type": "text/plain"]
            )
            #expect(exactPrepared.value?.utf8.count == PostHogNetworkPayloadCleaner.maxBodySizeBytes)

            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(overData),
                    url: url,
                    rawHeaders: ["Content-Type": "text/plain"]
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .declaredTooLarge,
                    url: url,
                    rawHeaders: ["Content-Type": "text/plain"]
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .streamedTooLarge,
                    url: url,
                    rawHeaders: ["Content-Type": "text/plain"]
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(Data("hi".utf8)),
                    url: url,
                    rawHeaders: ["Content-Length": "5000000"]
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )

            // Step 2 deny list beats Step 3 Content-Length > 1,000,000.
            let deniedURL = try #require(URL(string: "https://auth.segment.io/v1/t"))
            let deniedSample = makeSample(url: deniedURL.absoluteString)
            let deniedOverCap = try #require(
                PostHogNetworkPayloadCleaner.apply(
                    to: deniedSample,
                    requestURL: deniedURL,
                    rawRequestHeaders: ["Content-Type": "application/json", "Content-Length": "5000000"],
                    requestBodyInput: .declaredTooLarge,
                    response: makeResponse(
                        url: deniedURL.absoluteString,
                        headers: ["Content-Type": "application/json", "Content-Length": "5000000"]
                    ),
                    responseBodyInput: .declaredTooLarge,
                    sawResponseBodyBytes: false,
                    error: nil,
                    captureHeaders: false,
                    captureBodies: true,
                    maskCallback: nil
                )
            )
            #expect(deniedOverCap.requestBody == "auth.segment.io is in deny list")
            #expect(deniedOverCap.responseBody == "auth.segment.io is in deny list")

            let largeResponse = try makeResponse(headers: ["Content-Type": "application/json", "Content-Length": "1000001"])
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(Data("{}".utf8)),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: largeResponse,
                    error: nil,
                    url: url
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .streamedTooLarge,
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: nil,
                    url: url
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(overData),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: nil,
                    url: url
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )

            #expect(PostHogNetworkBodyInput.none.copiedByteCount == 0)
            #expect(PostHogNetworkBodyInput.deniedHost.copiedByteCount == 0)
            #expect(PostHogNetworkBodyInput.declaredTooLarge.copiedByteCount == 0)
            #expect(PostHogNetworkBodyInput.streamedTooLarge.copiedByteCount == 0)
            #expect(PostHogNetworkBodyInput.uncapturable.copiedByteCount == 0)
            #expect(PostHogNetworkBodyInput.data(Data("abc".utf8)).copiedByteCount == 3)

            // Verify bodyTooLargeMarker survives default scrubbing without callback.
            let overCapUpdated = try #require(
                PostHogNetworkPayloadCleaner.apply(
                    to: makeSample(url: url.absoluteString),
                    requestURL: url,
                    rawRequestHeaders: ["Content-Type": "application/json", "Content-Length": "5000000"],
                    requestBodyInput: .declaredTooLarge,
                    response: largeResponse,
                    responseBodyInput: .declaredTooLarge,
                    sawResponseBodyBytes: false,
                    error: nil,
                    captureHeaders: false,
                    captureBodies: true,
                    maskCallback: nil
                )
            )
            #expect(overCapUpdated.requestBody == PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            #expect(overCapUpdated.responseBody == PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
        }

        @Test("default scrubber redacts all 11 keywords case-insensitively with request and response labels")
        func scrubBodyKeywords() {
            let keywords: [(sample: String, expected: String)] = [
                (#"{"Password":"x"}"#, "password"),
                (#"{"clientSecret":"x"}"#, "secret"),
                (#"{"PASSWD":"x"}"#, "passwd"),
                (#"{"api_key":"x"}"#, "api_key"),
                (#"{"apiKey":"x"}"#, "apikey"),
                (#"{"authorization":"x"}"#, "auth"),
                (#"{"credentials":"x"}"#, "credentials"),
                (#"{"mysql_pwd":"x"}"#, "mysql_pwd"),
                (#"{"privatekey":"x"}"#, "privatekey"),
                (#"{"PRIVATE_KEY":"x"}"#, "private_key"),
                (#"{"accessToken":"x"}"#, "token"),
            ]

            for entry in keywords {
                #expect(
                    PostHogNetworkPayloadCleaner.scrubBody(entry.sample, label: "Request")
                        == "[SessionRecording] Request body redacted as might contain: \(entry.expected)"
                )
                #expect(
                    PostHogNetworkPayloadCleaner.scrubBody(entry.sample, label: "Response")
                        == "[SessionRecording] Response body redacted as might contain: \(entry.expected)"
                )
            }

            // Mixed case, keyword priority order, and Unicode-adjacent matches.
            #expect(
                PostHogNetworkPayloadCleaner.scrubBody(#"{"PaSsWoRd":"x"}"#, label: "Request")
                    == "[SessionRecording] Request body redacted as might contain: password"
            )
            #expect(
                PostHogNetworkPayloadCleaner.scrubBody(#"{"API_KEY":"x"}"#, label: "Request")
                    == "[SessionRecording] Request body redacted as might contain: api_key"
            )
            #expect(
                PostHogNetworkPayloadCleaner.scrubBody(#"{"token":"a","password":"b"}"#, label: "Request")
                    == "[SessionRecording] Request body redacted as might contain: password"
            )
            #expect(
                PostHogNetworkPayloadCleaner.scrubBody("caféSECRET🚀", label: "Response")
                    == "[SessionRecording] Response body redacted as might contain: secret"
            )

            // 1 MB clean body returns unchanged.
            let cleanOneMB = String(repeating: "z", count: PostHogNetworkPayloadCleaner.maxBodySizeBytes)
            #expect(PostHogNetworkPayloadCleaner.scrubBody(cleanOneMB, label: "Response") == cleanOneMB)
        }

        @Test("default scrubber detects valid credit cards and ignores invalid Luhn, timestamps, and identifier-embedded digits")
        func scrubBodyCreditCards() {
            let validCards = [
                "4111111111119", // Visa 13
                "4111 1111 1111 1111", // Visa 16
                "5500-0000-0000-0004", // MasterCard 16 (5-series)
                "2223003122003222", // MasterCard 16 (2-series)
                "2223 0031 2200 3222", // MasterCard 16 (2-series spaced)
                "2221000000000009", // MasterCard 2-series lower boundary (2221)
                "2720000000000005", // MasterCard 2-series upper boundary (2720)
                "3782 822463 10005", // Amex 15
                "6011-1111-1111-1117", // Discover 16 (6011)
                "6500 0000 0000 0002", // Discover 16 (65)
                "30569309025904", // Diners 14
                "2131-1800-0000-003", // JCB 15 (2131)
                "1800 0000 0000 002", // JCB 15 (1800)
                "3530111333300000", // JCB 16
            ]

            for card in validCards {
                let body = #"{"card":"\#(card)"}"#
                #expect(
                    PostHogNetworkPayloadCleaner.scrubBody(body, label: "Request") == "[SessionRecording] Request body redacted",
                    "expected redacted for \(card)"
                )
            }

            let safeBodies = [
                #"{"card":"4111111111111112"}"#, // invalid Luhn
                #"{"card":"2220000000000000"}"#, // just below MasterCard 2-series (2220)
                #"{"card":"2721000000000004"}"#, // just above MasterCard 2-series (2721)
                #"{"version":"1785400913428"}"#, // 13-digit timestamp
                #"{"id":"abc4111111111111111def"}"#, // embedded inside identifier
            ]

            for safe in safeBodies {
                #expect(PostHogNetworkPayloadCleaner.scrubBody(safe, label: "Request") == safe, "expected kept for \(safe)")
            }
        }

        @Test("default scrubber detects valid US SSNs and ignores invalid groups, UUIDs, and longer digit runs")
        func scrubBodySSNs() {
            let validSSNs = ["123-45-6789", "123456789"]
            for ssn in validSSNs {
                let body = #"{"ssn":"\#(ssn)"}"#
                #expect(
                    PostHogNetworkPayloadCleaner.scrubBody(body, label: "Response") == "[SessionRecording] Response body redacted",
                    "expected redacted for \(ssn)"
                )
            }

            let safeBodies = [
                #"{"ssn":"000-12-3456"}"#,
                #"{"ssn":"666-12-3456"}"#,
                #"{"ssn":"123-00-4567"}"#,
                #"{"ssn":"123-45-0000"}"#,
                #"{"id":"a2086e30-2564-40d2-b260-074641cd3b89"}"#,
                #"{"id":"x123-45-6789y"}"#,
                #"{"digits":"9123456789"}"#,
            ]

            for safe in safeBodies {
                #expect(PostHogNetworkPayloadCleaner.scrubBody(safe, label: "Response") == safe, "expected kept for \(safe)")
            }
        }

        @Test("maskCallback receives pre-cleaned request, replaces default scrubber, and is not re-cleaned afterwards")
        func maskCallbackContract() throws {
            let url = try #require(URL(string: "https://user:pass@api.example.com/v1/users"))
            var sample = makeSample(url: url.absoluteString, method: "POST", status: 201)
            sample.duration = 123
            sample.decodedBodySize = 456
            let requestBody = Data(#"{"author":"Ada","password":"secret"}"#.utf8)
            let response = try makeResponse(
                url: "https://api.example.com/v1/users",
                statusCode: 201,
                headers: ["Set-Cookie": "sid=abc", "Content-Type": "application/json"]
            )

            var observedURL: String?
            var observedAuthHeader: String?
            var observedSetCookie: String?
            var observedBody: String?
            var observedTimestamp: Int64?
            var observedDuration: NSNumber?
            var observedTransferSize: NSNumber?

            let updated = try #require(
                PostHogNetworkPayloadCleaner.apply(
                    to: sample,
                    requestURL: url,
                    rawRequestHeaders: ["Authorization": "Bearer abc", "Content-Type": "application/json"],
                    requestBodyInput: .data(requestBody),
                    response: response,
                    responseBodyInput: .data(Data(#"{"ok":true}"#.utf8)),
                    sawResponseBodyBytes: true,
                    error: nil,
                    captureHeaders: true,
                    captureBodies: true,
                    maskCallback: { request in
                        observedURL = request.url
                        observedAuthHeader = request.requestHeaders?["authorization"]
                        observedSetCookie = request.responseHeaders?["set-cookie"]
                        observedBody = request.requestBody
                        observedTimestamp = request.timestamp
                        observedDuration = request.duration
                        observedTransferSize = request.transferSize

                        // Replace default scrubber: strip "password" but keep "author" (contains "auth").
                        request.requestBody = #"{"author":"Ada"}"#
                        request.requestHeaders?["authorization"] = "custom-kept"
                        request.url = "https://rewritten:cred@example.com/custom"
                        request.statusCode = NSNumber(value: 202)
                        request.timestamp = 1_700_000_123_456
                        request.duration = NSNumber(value: 321)
                        request.transferSize = NSNumber(value: 654)
                        return request
                    }
                )
            )

            #expect(observedURL == "https://api.example.com/v1/users")
            #expect(observedAuthHeader == "redacted")
            #expect(observedSetCookie == "redacted")
            #expect(observedBody == #"{"author":"Ada","password":"secret"}"#)
            #expect(observedTimestamp == sample.timeOrigin.toMillis())
            #expect(observedDuration == NSNumber(value: 123))
            #expect(observedTransferSize == NSNumber(value: 456))

            #expect(updated.name == "https://rewritten:cred@example.com/custom")
            #expect(updated.responseStatus == 202)
            #expect(updated.timeOrigin.toMillis() == 1_700_000_123_456)
            #expect(updated.duration == 321)
            #expect(updated.decodedBodySize == 654)
            #expect(updated.requestHeaders?["authorization"] == "custom-kept")
            #expect(updated.requestBody == #"{"author":"Ada"}"#)
        }

        @Test("maskCallback returning nil drops the sample")
        func maskCallbackReturningNilDropsSample() throws {
            let url = try #require(URL(string: "https://api.example.com/v1/drop"))
            let result = PostHogNetworkPayloadCleaner.apply(
                to: makeSample(url: url.absoluteString),
                requestURL: url,
                rawRequestHeaders: nil,
                requestBodyInput: .none,
                response: nil,
                responseBodyInput: .none,
                sawResponseBodyBytes: false,
                error: nil,
                captureHeaders: false,
                captureBodies: false,
                maskCallback: { _ in nil }
            )
            #expect(result == nil)
        }

        @Test("maskCallback raising NSException is caught, notifies handler, and drops the sample")
        func maskCallbackNSExceptionDropsSample() throws {
            let url = try #require(URL(string: "https://api.example.com/v1/throw"))
            var caughtName: String?

            let result = PostHogNetworkPayloadCleaner.apply(
                to: makeSample(url: url.absoluteString),
                requestURL: url,
                rawRequestHeaders: nil,
                requestBodyInput: .none,
                response: nil,
                responseBodyInput: .none,
                sawResponseBodyBytes: false,
                error: nil,
                captureHeaders: false,
                captureBodies: false,
                maskCallback: { request in
                    NSException(name: NSExceptionName("NetworkMaskBoom"), reason: "boom", userInfo: nil).raise()
                    return request
                },
                onMaskException: { exception in
                    caughtName = exception.name.rawValue
                }
            )

            #expect(result == nil)
            #expect(caughtName == "NetworkMaskBoom")
        }

        @Test("maskCallback still runs when both header and body capture are disabled")
        func maskCallbackRunsForTimingOnlyRequests() throws {
            let url = try #require(URL(string: "https://user:pass@api.example.com/v1/ping"))
            var callbackRan = false

            let updated = try #require(
                PostHogNetworkPayloadCleaner.apply(
                    to: makeSample(url: url.absoluteString, method: "GET", status: 204),
                    requestURL: url,
                    rawRequestHeaders: ["Authorization": "Bearer secret"],
                    requestBodyInput: .data(Data("body".utf8)),
                    response: try makeResponse(statusCode: 204),
                    responseBodyInput: .data(Data("res".utf8)),
                    sawResponseBodyBytes: true,
                    error: nil,
                    captureHeaders: false,
                    captureBodies: false,
                    maskCallback: { request in
                        callbackRan = true
                        #expect(request.url == "https://api.example.com/v1/ping")
                        #expect(request.requestHeaders == nil)
                        #expect(request.responseHeaders == nil)
                        #expect(request.requestBody == nil)
                        #expect(request.responseBody == nil)
                        request.url = "https://api.example.com/v1/ping-rewritten"
                        return request
                    }
                )
            )

            #expect(callbackRan)
            #expect(updated.name == "https://api.example.com/v1/ping-rewritten")
            #expect(updated.requestHeaders == nil)
            #expect(updated.responseHeaders == nil)
            #expect(updated.requestBody == nil)
            #expect(updated.responseBody == nil)
        }

        @Test("apply preserves request Content-Type charset when captureHeaders is false and rawRequestHeaders is nil")
        func applyPreservesRequestCharsetWithoutHeaders() throws {
            let url = try #require(URL(string: "https://api.example.com/v1/note"))
            let latin1Bytes = Data([0x63, 0x61, 0x66, 0xE9]) // "café" in ISO-8859-1

            let updated = try #require(
                PostHogNetworkPayloadCleaner.apply(
                    to: makeSample(url: url.absoluteString),
                    requestURL: url,
                    rawRequestHeaders: nil,
                    requestContentType: "text/plain; charset=iso-8859-1",
                    requestBodyInput: .data(latin1Bytes),
                    response: nil,
                    responseBodyInput: .none,
                    sawResponseBodyBytes: false,
                    error: nil,
                    captureHeaders: false,
                    captureBodies: true,
                    maskCallback: nil
                )
            )

            #expect(updated.requestHeaders == nil)
            #expect(updated.requestBody == "café")
        }

        @Test("prepareResponseBody checks response URL before request URL for redirect deny-list enforcement")
        func prepareResponseBodyRedirectDenyListChecksBothURLs() throws {
            let allowedURL = try #require(URL(string: "https://allowed.example.test/start"))
            let deniedURL = try #require(URL(string: "https://api.segment.io/v1/collect"))
            let otherDeniedURL = try #require(URL(string: "https://api.mixpanel.com/track"))
            let body = Data(#"{"denied_host_payload":true}"#.utf8)

            // Allowed -> denied redirect: denied response URL supplies the marker.
            let deniedResponse = try makeResponse(url: deniedURL.absoluteString)
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(body),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: deniedResponse,
                    error: nil,
                    url: allowedURL
                ) == .marker("api.segment.io is in deny list")
            )

            // Denied -> allowed redirect: denied request URL still blocks the response body.
            let allowedResponse = try makeResponse(url: allowedURL.absoluteString)
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(body),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: allowedResponse,
                    error: nil,
                    url: deniedURL
                ) == .marker("api.segment.io is in deny list")
            )

            // Both denied: response URL takes precedence over request URL.
            let otherDeniedResponse = try makeResponse(url: otherDeniedURL.absoluteString)
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(body),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: otherDeniedResponse,
                    error: nil,
                    url: deniedURL
                ) == .marker("api.mixpanel.com is in deny list")
            )
        }

        @Test("Trailing DNS root dots are stripped before deny-list and API host matching")
        func trailingDotHostnameMatchesDenyListAndApiHost() throws {
            #expect(PostHogNetworkPayloadCleaner.isHostDenied("api.segment.io."))
            #expect(PostHogNetworkPayloadCleaner.isHostDenied("API.SEGMENT.IO.."))
            #expect(!PostHogNetworkPayloadCleaner.isHostDenied("."))
            #expect(!PostHogNetworkPayloadCleaner.isHostDenied("..."))
            #expect(!PostHogNetworkPayloadCleaner.isHostDenied("   .   "))
            #expect(PostHogNetworkPayloadCleaner.normalizeHostname(".") == nil)
            #expect(PostHogNetworkPayloadCleaner.normalizeHostname("API.Segment.IO.") == "api.segment.io")

            let urlWithDot = try #require(URL(string: "https://api.segment.io./v1/collect"))
            #expect(
                PostHogNetworkPayloadCleaner.prepareRequestBody(
                    input: .data(Data(#"{"secret":"req"}"#.utf8)),
                    url: urlWithDot,
                    rawHeaders: ["Content-Type": "application/json"]
                ) == .marker("api.segment.io is in deny list")
            )
            let resp = try makeResponse(url: urlWithDot.absoluteString)
            #expect(
                PostHogNetworkPayloadCleaner.prepareResponseBody(
                    input: .data(Data(#"{"secret":"resp"}"#.utf8)),
                    sawBodyBytes: true,
                    httpMethod: "POST",
                    response: resp,
                    error: nil,
                    url: urlWithDot
                ) == .marker("api.segment.io is in deny list")
            )

            // Trailing dots also match own-ingestion filtering in matchesAPIHost.
            let apiHost = try #require(URL(string: "https://us.i.posthog.com"))
            let apiHostWithDot = try #require(URL(string: "https://us.i.posthog.com."))
            let ingestWithDot = try #require(URL(string: "https://us.i.posthog.com./s/"))
            let ingestWithoutDot = try #require(URL(string: "https://us.i.posthog.com/s/"))
            let dotOnlyHost = try #require(URL(string: "https://./s/"))

            #expect(
                PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                    url: ingestWithDot,
                    apiHost: apiHost,
                    snapshotEndpoint: "/s/"
                )
            )
            #expect(
                PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                    url: ingestWithoutDot,
                    apiHost: apiHostWithDot,
                    snapshotEndpoint: "/s/"
                )
            )
            #expect(
                !PostHogSessionReplayNetworkPlugin.shouldIgnoreNetworkRequest(
                    url: dotOnlyHost,
                    apiHost: apiHost,
                    snapshotEndpoint: "/s/"
                )
            )
        }

        @Test("19-digit Visa PANs are redacted while invalid Luhn and timestamps are kept")
        func nineteenDigitVisaPanIsRedacted() {
            let valid19Cards = [
                "4479667352342682672",
                "4479-6673-5234-2682-672",
                "4479 6673 5234 2682 672",
            ]
            for card in valid19Cards {
                let body = #"{"pan":"\#(card)"}"#
                #expect(
                    PostHogNetworkPayloadCleaner.scrubBody(body, label: "Request") == "[SessionRecording] Request body redacted",
                    "expected Request redacted for \(card)"
                )
                #expect(
                    PostHogNetworkPayloadCleaner.scrubBody(body, label: "Response") == "[SessionRecording] Response body redacted",
                    "expected Response redacted for \(card)"
                )
            }

            let safe19Bodies = [
                #"{"pan":"4479667352342682673"}"#, // Luhn-invalid 19-digit Visa
                #"{"ts":"1735000000000000005"}"#, // non-Visa 19-digit nanosecond timestamp
            ]
            for safe in safe19Bodies {
                #expect(
                    PostHogNetworkPayloadCleaner.scrubBody(safe, label: "Request") == safe,
                    "expected kept for \(safe)"
                )
            }
        }
    }
#endif
