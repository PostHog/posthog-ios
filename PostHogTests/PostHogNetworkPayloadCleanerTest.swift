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

        @Test("stripCredentials removes user and password while preserving port, query, and fragment")
        func stripCredentialsRemovesUserinfo() throws {
            let withBoth = "https://user:secret@api.example.com:8443/v1/items?a=1&b=2#section"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: withBoth) == "https://api.example.com:8443/v1/items?a=1&b=2#section")
            #expect(
                PostHogNetworkPayloadCleaner.stripCredentials(from: try #require(URL(string: withBoth)))
                    == "https://api.example.com:8443/v1/items?a=1&b=2#section"
            )

            let userOnly = "https://alice@api.example.com/profile"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: userOnly) == "https://api.example.com/profile")
        }

        @Test("stripCredentials leaves URLs without credentials untouched including percent-encoding")
        func stripCredentialsPreservesCleanURL() throws {
            let clean = "https://api.example.com/search?q=hello%20world&path=%2Fv1%2Ffoo&literal=a%2Bb#top"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: clean) == clean)
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: try #require(URL(string: clean))) == clean)
        }

        @Test("stripCredentials falls back when URLComponents cannot parse a URL with userinfo")
        func stripCredentialsMalformedFallback() {
            let malformed = "https://user:s3cr3t@bad host/path?a=1"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: malformed) == "https://bad host/path?a=1")

            let atInPassword = "https://user:p@ss@example.com/path"
            #expect(PostHogNetworkPayloadCleaner.stripCredentials(from: atInPassword) == "https://example.com/path")
        }

        @Test("cleanHeaders lowercases keys, joins duplicate case variants, and redacts all 12 exact sensitive names")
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
            ]

            for name in exactNames {
                #expect(PostHogNetworkPayloadCleaner.isSensitiveHeader(name), "expected sensitive: \(name)")
                let cleaned = PostHogNetworkPayloadCleaner.cleanHeaders([name: "top-secret-value"])
                #expect(cleaned[name.lowercased()] == "redacted")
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

        @Test("cleanHeaders redacts all 13 sensitive substrings")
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
            ]

            let cleaned = PostHogNetworkPayloadCleaner.cleanHeaders(headers)
            for (name, _) in headers {
                #expect(PostHogNetworkPayloadCleaner.isSensitiveHeader(name), "expected sensitive: \(name)")
                #expect(cleaned[name.lowercased()] == "redacted", "expected redacted: \(name)")
            }
        }

        @Test("binary content types and SSE responses skip bodies")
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

        @Test("uncapturable, HEAD, 204, 304, and errored responses skip bodies")
        func ineligibleBodiesReturnNone() throws {
            let url = try #require(URL(string: "https://api.example.com/resource"))
            let data = Data(#"{"ok":true}"#.utf8)
            let okResponse = try makeResponse(statusCode: 200)

            #expect(PostHogNetworkPayloadCleaner.prepareRequestBody(input: .uncapturable, url: url, rawHeaders: ["Content-Type": "application/json"]) == .none)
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
                    response: okResponse,
                    error: nil,
                    url: url
                ) == .none
            )

            for status in [204, 304] {
                let response = try makeResponse(statusCode: status)
                #expect(
                    PostHogNetworkPayloadCleaner.prepareResponseBody(
                        input: .data(data),
                        sawBodyBytes: true,
                        httpMethod: "GET",
                        response: response,
                        error: nil,
                        url: url
                    ) == .none
                )
            }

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
                    input: .tooLarge,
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
                    input: .data(overData),
                    sawBodyBytes: true,
                    httpMethod: "GET",
                    response: okResponse,
                    error: nil,
                    url: url
                ) == .marker(PostHogNetworkPayloadCleaner.bodyTooLargeMarker)
            )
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
        }

        @Test("default scrubber detects valid credit cards and ignores invalid Luhn, timestamps, and identifier-embedded digits")
        func scrubBodyCreditCards() {
            let validCards = [
                "4111111111119", // Visa 13
                "4111 1111 1111 1111", // Visa 16
                "5500-0000-0000-0004", // MasterCard 16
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
            let sample = makeSample(url: url.absoluteString, method: "POST", status: 201)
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

                        // Replace default scrubber: strip "password" but keep "author" (contains "auth").
                        request.requestBody = #"{"author":"Ada"}"#
                        request.requestHeaders?["authorization"] = "custom-kept"
                        request.url = "https://rewritten:cred@example.com/custom"
                        request.statusCode = NSNumber(value: 202)
                        return request
                    }
                )
            )

            #expect(observedURL == "https://api.example.com/v1/users")
            #expect(observedAuthHeader == "redacted")
            #expect(observedSetCookie == "redacted")
            #expect(observedBody == #"{"author":"Ada","password":"secret"}"#)

            #expect(updated.name == "https://rewritten:cred@example.com/custom")
            #expect(updated.responseStatus == 202)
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
    }
#endif
