//
//  PostHogApiTest.swift
//  PostHog
//
//  Created by Yiannis Josephides on 29/01/2025.
//

import Foundation
import OHHTTPStubs
import OHHTTPStubsSwift
@_spi(PostHogInternal) @testable import PostHog
import Testing

struct RequestBodyHelperTests {
    @Test func readsDirectAndStreamedBodies() {
        let data = Data((0 ..< 100).map(UInt8.init))
        var request = URLRequest(url: URL(string: "https://example.com")!)
        #expect(request.body() == nil)
        request.httpBody = data
        #expect(request.body() == data)
        request.httpBody = nil
        request.httpBodyStream = InputStream(data: data)
        #expect(request.body() == data)
    }

    @Test(arguments: [-1, 0])
    func terminatesAndClosesStream(readResult: Int) {
        let stream = TerminalBodyStream(result: readResult)
        var request = URLRequest(url: URL(string: "https://example.com")!)
        request.httpBodyStream = stream
        let body = request.body()
        #expect(body == (readResult < 0 ? nil : Data()))
        #expect(stream.didClose)
        #expect(stream.readCount == 1)
    }
}

struct GzipSPITests {
    @Test("posthogGzipped produces a gzip stream that decodes to the input")
    func roundTrips() throws {
        let input = Data(String(repeating: "{\"event\":\"€ test\"}", count: 1000).utf8)

        let output = try input.posthogGzipped()

        #expect(output.prefix(2) == Data([0x1F, 0x8B]))
        #expect(output.count < input.count)
        #expect(try output.gunzipped() == input)
    }
}

private final class TerminalBodyStream: InputStream {
    let result: Int
    var didClose = false
    var readCount = 0

    init(result: Int) {
        self.result = result
        super.init(data: Data())
    }

    override func open() {}
    override var hasBytesAvailable: Bool { true }
    override func read(_: UnsafeMutablePointer<UInt8>, maxLength _: Int) -> Int {
        readCount += 1
        return result
    }

    override func close() {
        didClose = true
    }
}

@Suite(.serialized)
enum PostHogApiTests {
    class BaseTestSuite {
        var server: MockPostHogServer!

        init() {
            server = MockPostHogServer()
            server.start()
        }

        deinit {
            server.stop()
            server = nil
        }

        func getApiResponse<T>(
            apiCall: @escaping (@escaping (T) -> Void) -> Void
        ) async -> T {
            await withCheckedContinuation { continuation in
                apiCall { resp in
                    continuation.resume(returning: resp)
                }
            }
        }

        private func requireEndpoint(_ request: URLRequest?, host: String, path: String) throws {
            let url = try #require(request?.url)
            let base = try #require(URL(string: host))
            #expect(url.scheme == base.scheme)
            #expect(url.host == base.host)
            #expect(url.port == base.port)
            let expectedPath = "/" + ([base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")), path].filter { !$0.isEmpty }.joined(separator: "/"))
            #expect(url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == expectedPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        }

        func testSnapshotEndpoint(forHost host: String) async throws {
            let sut = getSut(host: host)
            let resp = await getApiResponse { completion in
                sut.snapshot(events: [], completion: completion)
            }

            try requireEndpoint(server.snapshotRequests.last, host: host, path: "s")
            #expect(resp.error == nil)
            #expect(resp.statusCode == 200)
        }

        func testFlagsEndpoint(forHost host: String) async throws {
            let sut = getSut(host: host)
            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, _ in
                    completion(data)
                }
            }

            try requireEndpoint(server.flagsRequests.last, host: host, path: "flags")
            let url = try #require(server.flagsRequests.last?.url)
            #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "v", value: "2")])
            #expect(try #require(resp)["errorsWhileComputingFlags"] as? Bool == false)
        }

        func testFlagsDoesNotRetryHTTPStatus(_ statusCode: Int) async throws {
            server.reset(flagsCount: 1)
            server.flagsResponseHandler = { _ in
                HTTPStubsResponse(jsonObject: ["error": "server error"], statusCode: Int32(statusCode), headers: nil)
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 1
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            try await Task.sleep(nanoseconds: 50_000_000)

            #expect(resp.0 == nil)
            #expect(resp.1 != nil)
            #expect(server.flagsRequests.count == 1)
        }

        func testCaptureV1Endpoint(forHost host: String) async throws {
            let sut = getSut(host: host)
            let resp = await getApiResponse { completion in
                sut.captureV1(events: [], completion: completion)
            }

            try requireEndpoint(server.batchRequests.last, host: host, path: "i/v1/analytics/events")
            #expect(resp.error == nil)
            #expect(resp.statusCode == 200)
        }

        func testPushSubscriptionEndpoint(forHost host: String) async throws {
            let sut = getSut(host: host)
            let resp: PostHogUploadInfo = await getApiResponse { completion in
                sut.pushSubscription(
                    distinctId: "test-user",
                    deviceToken: "abc123",
                    appId: "com.example.app",
                    identityToken: nil,
                    completion: completion
                )
            }

            try requireEndpoint(server.pushSubscriptionRequests.last, host: host, path: "api/push_subscriptions")
            #expect(resp.error == nil)
            #expect(resp.statusCode == 200)
        }

        /// Shared test vector 3: the registration body must serialize exactly the five snake_case fields.
        @Test("push subscription body serializes exactly the five snake_case fields")
        func pushSubscriptionBodyFields() async throws {
            let sut = getSut(host: "http://localhost")
            let _: PostHogUploadInfo = await getApiResponse { completion in
                sut.pushSubscription(
                    distinctId: "user-42",
                    deviceToken: "deadbeef",
                    appId: "com.example.app",
                    identityToken: nil,
                    completion: completion
                )
            }

            let request = try #require(server.pushSubscriptionRequests.first)
            let body = try #require(server.parseRequest(request))

            #expect(Set(body.keys) == ["api_key", "distinct_id", "device_token", "platform", "app_id"])
            #expect(body["api_key"] as? String == "test_project_token")
            #expect(body["distinct_id"] as? String == "user-42")
            #expect(body["device_token"] as? String == "deadbeef")
            #expect(body["platform"] as? String == "ios")
            #expect(body["app_id"] as? String == "com.example.app")
        }

        /// Shared test vector 9 at the API layer: a provided identity token is serialized as
        /// `identity_token` alongside the unchanged five fields, on POST and DELETE alike.
        @Test("push subscription bodies carry identity_token when provided")
        func pushSubscriptionBodyIdentityToken() async throws {
            let sut = getSut(host: "http://localhost")
            let _: PostHogUploadInfo = await getApiResponse { completion in
                sut.pushSubscription(
                    distinctId: "user-42",
                    deviceToken: "deadbeef",
                    appId: "com.example.app",
                    identityToken: "jwt-abc",
                    completion: completion
                )
            }
            let _: PostHogUploadInfo = await getApiResponse { completion in
                sut.deletePushSubscription(
                    distinctId: "user-42",
                    deviceToken: "deadbeef",
                    appId: "com.example.app",
                    identityToken: "jwt-abc",
                    completion: completion
                )
            }

            #expect(server.pushSubscriptionRequests.count == 2)
            for request in server.pushSubscriptionRequests {
                let body = try #require(server.parseRequest(request))
                #expect(Set(body.keys) == ["api_key", "distinct_id", "device_token", "platform", "app_id", "identity_token"])
                #expect(body["identity_token"] as? String == "jwt-abc")
            }
        }

        func getSut(host: String) -> PostHogApi {
            PostHogApi(PostHogConfig(projectToken: "test_project_token", host: host))
        }
    }

    @Suite("Test capture V1 endpoint with different host paths")
    class TestCaptureV1Endpoint: BaseTestSuite {
        @Test("with host containing no path")
        func hostWithNoPath() async throws {
            try await testCaptureV1Endpoint(forHost: "http://localhost")
        }

        @Test("with host containing no path and trailing slash")
        func hostWithNoPathAndTrailingSlash() async throws {
            try await testCaptureV1Endpoint(forHost: "http://localhost/")
        }

        @Test("with host containing path")
        func hostWithPath() async throws {
            try await testCaptureV1Endpoint(forHost: "http://localhost/api/v1")
        }

        @Test("with host containing path and trailing slash")
        func hostWithPathAndTrailingSlash() async throws {
            try await testCaptureV1Endpoint(forHost: "http://localhost/api/v1/")
        }

        @Test("with host containing port number")
        func hostWithPortNumber() async throws {
            try await testCaptureV1Endpoint(forHost: "http://localhost:9000")
        }

        @Test("with host containing port number and path")
        func hostWithPortNumberAndPath() async throws {
            try await testCaptureV1Endpoint(forHost: "http://localhost:9000/api/v1")
        }

        @Test("with host containing port number, path and trailing slash")
        func hostWithPortNumberAndTrailingSlash() async throws {
            try await testCaptureV1Endpoint(forHost: "http://localhost:9000/api/v1/")
        }
    }

    @Suite("Test snapshot endpoint with different host paths")
    class TestSnapshotEndpoint: BaseTestSuite {
        @Test("with host containing no path")
        func testHostWithNoPath() async throws {
            try await testSnapshotEndpoint(forHost: "http://localhost")
        }

        @Test("with host containing no path and trailing slash")
        func testHostWithNoPathAndTrailingSlash() async throws {
            try await testSnapshotEndpoint(forHost: "http://localhost/")
        }

        @Test("with host containing path")
        func testHostWithPath() async throws {
            try await testSnapshotEndpoint(forHost: "http://localhost/api/v1")
        }

        @Test("with host containing path and trailing slash")
        func testHostWithPathAndTrailingSlash() async throws {
            try await testSnapshotEndpoint(forHost: "http://localhost/api/v1/")
        }

        @Test("with host containing port number")
        func testHostWithPortNumber() async throws {
            try await testSnapshotEndpoint(forHost: "http://localhost:9000")
        }

        @Test("with host containing port number and path")
        func testHostWithPortNumberAndPath() async throws {
            try await testSnapshotEndpoint(forHost: "http://localhost:9000/api/v1")
        }

        @Test("with host containing port number, path and trailing slash")
        func testHostWithPortNumberAndTrailingSlash() async throws {
            try await testSnapshotEndpoint(forHost: "http://localhost:9000/api/v1/")
        }
    }

    @Suite("Test push subscription endpoint with different host paths")
    class TestPushSubscriptionEndpoint: BaseTestSuite {
        @Test("with host containing no path")
        func testHostWithNoPath() async throws {
            try await testPushSubscriptionEndpoint(forHost: "http://localhost")
        }

        @Test("with host containing no path and trailing slash")
        func testHostWithNoPathAndTrailingSlash() async throws {
            try await testPushSubscriptionEndpoint(forHost: "http://localhost/")
        }

        @Test("with host containing path")
        func testHostWithPath() async throws {
            try await testPushSubscriptionEndpoint(forHost: "http://localhost/api/v1")
        }

        @Test("with host containing path and trailing slash")
        func testHostWithPathAndTrailingSlash() async throws {
            try await testPushSubscriptionEndpoint(forHost: "http://localhost/api/v1/")
        }

        @Test("with host containing port number")
        func testHostWithPortNumber() async throws {
            try await testPushSubscriptionEndpoint(forHost: "http://localhost:9000")
        }

        @Test("with host containing port number and path")
        func testHostWithPortNumberAndPath() async throws {
            try await testPushSubscriptionEndpoint(forHost: "http://localhost:9000/api/v1")
        }

        @Test("with host containing port number, path and trailing slash")
        func testHostWithPortNumberAndTrailingSlash() async throws {
            try await testPushSubscriptionEndpoint(forHost: "http://localhost:9000/api/v1/")
        }
    }

    /// Guards the per-request Content-Encoding policy: upload endpoints
    /// declare `gzip`, /flags does not. A regression that re-added
    /// session-level gzip would silently mis-label /flags on the wire.
    @Suite("Content-Encoding header per endpoint")
    class TestContentEncodingHeader: BaseTestSuite {
        @Test("capture V1 declares gzip Content-Encoding")
        func captureV1DeclaresGzip() async throws {
            let sut = getSut(host: "http://localhost")
            _ = await getApiResponse { completion in
                sut.captureV1(events: [], completion: completion)
            }
            let request = try #require(server.batchRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        }

        @Test("/s declares gzip Content-Encoding")
        func snapshotDeclaresGzip() async throws {
            let sut = getSut(host: "http://localhost")
            _ = await getApiResponse { completion in
                sut.snapshot(events: [], completion: completion)
            }
            let request = try #require(server.snapshotRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        }

        @Test("/i/v1/logs declares gzip Content-Encoding")
        func logsDeclaresGzip() async throws {
            let sut = getSut(host: "http://localhost")
            _ = await getApiResponse { completion in
                sut.logs(payload: ["resourceLogs": []], completion: completion)
            }
            let request = try #require(server.logsRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        }

        @Test("/push_subscriptions declares gzip Content-Encoding")
        func pushSubscriptionDeclaresGzip() async throws {
            let sut = getSut(host: "http://localhost")
            let _: PostHogUploadInfo = await getApiResponse { completion in
                sut.pushSubscription(distinctId: "x", deviceToken: "tok", appId: "app", identityToken: nil, completion: completion)
            }
            let request = try #require(server.pushSubscriptionRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        }

        @Test("capture V1 falls back to uncompressed when gzip fails")
        func captureV1FallsBackToUncompressedWhenGzipFails() async throws {
            let originalGzipData = PostHogApi.gzipData
            PostHogApi.gzipData = { _ in throw NSError(domain: "PostHogApiTests", code: 1) }
            defer { PostHogApi.gzipData = originalGzipData }

            let sut = getSut(host: "http://localhost")
            _ = await getApiResponse { completion in
                sut.captureV1(events: [], completion: completion)
            }
            let request = try #require(server.batchRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
            #expect(server.parseRequest(request, gzip: false)?["batch"] != nil)
        }

        @Test("/flags does not declare Content-Encoding")
        func flagsDoesNotDeclareGzip() async throws {
            let sut = getSut(host: "http://localhost")
            _ = await getApiResponse { completion in
                sut.flags(distinctId: "x", anonymousId: nil, groups: [:], personProperties: [:]) { data, _ in
                    completion(data)
                }
            }
            let request = try #require(server.flagsRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
        }

        private func getUncompressedSut() -> PostHogApi {
            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.compression = .none
            return PostHogApi(config)
        }

        @Test("compression defaults to gzip")
        func compressionDefaultsToGzip() {
            #expect(PostHogConfig(projectToken: "test_project_token", host: "http://localhost").compression == .gzip)
        }

        @Test("capture V1 sends an uncompressed body when compression is none")
        func captureV1SendsUncompressedWhenCompressionIsNone() async throws {
            let sut = getUncompressedSut()
            _ = await getApiResponse { completion in
                sut.captureV1(events: [], completion: completion)
            }
            let request = try #require(server.batchRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
            #expect(server.parseRequest(request, gzip: false)?["batch"] != nil)
        }

        @Test("/s sends an uncompressed body when compression is none")
        func snapshotSendsUncompressedWhenCompressionIsNone() async throws {
            let sut = getUncompressedSut()
            _ = await getApiResponse { completion in
                sut.snapshot(events: [], completion: completion)
            }
            let request = try #require(server.snapshotRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
            let body = try #require(request.body())
            #expect(try JSONSerialization.jsonObject(with: body) as? [Any] != nil)
        }

        @Test("/i/v1/logs sends an uncompressed body when compression is none")
        func logsSendsUncompressedWhenCompressionIsNone() async throws {
            let sut = getUncompressedSut()
            _ = await getApiResponse { completion in
                sut.logs(payload: ["resourceLogs": []], completion: completion)
            }
            let request = try #require(server.logsRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
            #expect(server.parseRequest(request, gzip: false)?["resourceLogs"] != nil)
        }

        @Test("capture V1 drops a session-level Content-Encoding when compression is none")
        func captureV1DropsSessionContentEncodingWhenCompressionIsNone() async throws {
            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.compression = .none
            let sessionConfig = URLSessionConfiguration.default
            sessionConfig.httpAdditionalHeaders = ["content-encoding": "gzip"]
            config.urlSessionConfiguration = sessionConfig
            let sut = PostHogApi(config)
            _ = await getApiResponse { completion in
                sut.captureV1(events: [], completion: completion)
            }
            let request = try #require(server.batchRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
            #expect(server.parseRequest(request, gzip: false)?["batch"] != nil)
        }

        @Test("/push_subscriptions sends an uncompressed body when compression is none")
        func pushSubscriptionSendsUncompressedWhenCompressionIsNone() async throws {
            let sut = getUncompressedSut()
            let _: PostHogUploadInfo = await getApiResponse { completion in
                sut.pushSubscription(distinctId: "x", deviceToken: "tok", appId: "app", identityToken: nil, completion: completion)
            }
            let request = try #require(server.pushSubscriptionRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Encoding") == nil)
            #expect(server.parseRequest(request, gzip: false)?["device_token"] as? String == "tok")
        }
    }

    @Suite("Custom request headers")
    class TestCustomRequestHeaders: BaseTestSuite {
        func getSut(host: String, requestHeaders: [String: String]?) -> PostHogApi {
            let config = PostHogConfig(projectToken: "test_project_token", host: host)
            config.requestHeaders = requestHeaders
            return PostHogApi(config)
        }

        @Test("attaches custom headers to capture V1 requests")
        func attachesToCaptureV1() async throws {
            let sut = getSut(host: "http://localhost", requestHeaders: ["X-Proxy-Token": "test-token"])
            _ = await getApiResponse { completion in
                sut.captureV1(events: [], completion: completion)
            }
            let request = try #require(server.batchRequests.first)
            #expect(request.value(forHTTPHeaderField: "X-Proxy-Token") == "test-token")
        }

        @Test("attaches custom headers to /flags requests")
        func attachesToFlags() async throws {
            let sut = getSut(host: "http://localhost", requestHeaders: ["Authorization": "Bearer test-jwt"])
            _ = await getApiResponse { completion in
                sut.flags(distinctId: "x", anonymousId: nil, groups: [:], personProperties: [:]) { data, _ in
                    completion(data)
                }
            }
            let request = try #require(server.flagsRequests.first)
            #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-jwt")
        }

        @Test("does not attach an Authorization header when none is configured")
        func noHeaderWhenUnset() async throws {
            let sut = getSut(host: "http://localhost", requestHeaders: nil)
            _ = await getApiResponse { completion in
                sut.flags(distinctId: "x", anonymousId: nil, groups: [:], personProperties: [:]) { data, _ in
                    completion(data)
                }
            }
            let request = try #require(server.flagsRequests.first)
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        }

        @Test("does not let custom headers override SDK-managed headers")
        func doesNotOverrideSDKManagedHeaders() async throws {
            let sut = getSut(host: "http://localhost", requestHeaders: ["content-type": "text/plain", "User-Agent": "evil"])
            _ = await getApiResponse { completion in
                sut.captureV1(events: [], completion: completion)
            }
            let request = try #require(server.batchRequests.first)
            #expect(request.value(forHTTPHeaderField: "Content-Type") != "text/plain")
            #expect(request.value(forHTTPHeaderField: "User-Agent") != "evil")
        }
    }

    @Suite("Wrapper SDK identity", .resetsGlobalState)
    class TestWrapperSdkIdentity: BaseTestSuite {
        @Test("setSdkName is exposed to Objective-C and names the sending SDK")
        func setSdkNameNamesSendingSdk() async throws {
            let originalVersion = postHogVersion
            defer { postHogVersion = originalVersion }
            #expect((PostHogSDK.self as AnyObject).responds(to: NSSelectorFromString("setSdkName:version:")))

            PostHogSDK.setSdkName("posthog-kmp", version: "1.2.3")
            let sut = PostHogApi(PostHogConfig(projectToken: "test_project_token", host: "http://localhost"))
            _ = await getApiResponse { completion in
                sut.captureV1(events: [PostHogEvent(event: "test", distinctId: "user")], completion: completion)
            }
            let request = try #require(server.batchRequests.first)
            #expect(request.value(forHTTPHeaderField: "User-Agent") == "posthog-kmp/1.2.3")
            #expect(request.value(forHTTPHeaderField: "PostHog-Sdk-Info") == "posthog-kmp/1.2.3")
        }
    }

    @Suite("Custom request headers host scoping", .serialized)
    final class TestCustomRequestHeadersHostScoping {
        init() {
            HTTPStubs.removeAllStubs()
        }
        deinit { HTTPStubs.removeAllStubs() }

        @Test("does not send custom headers to the rewritten static-config host")
        func skipsRewrittenConfigHost() async throws {
            let captured = CapturedRequestBox()
            stub(condition: isHost("us-assets.i.posthog.com")) { request in
                captured.set(request)
                return HTTPStubsResponse(jsonObject: [:], statusCode: 200, headers: nil)
            }
            let config = PostHogConfig(projectToken: "test_project_token", host: "https://us.i.posthog.com")
            config.requestHeaders = ["Authorization": "Bearer test-jwt"]
            let sut = PostHogApi(config)

            await withCheckedContinuation { continuation in
                sut.remoteConfig { _, _ in continuation.resume() }
            }

            let request = try #require(captured.request)
            #expect(request.url?.host == "us-assets.i.posthog.com")
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        }

        @Test("strips custom headers on a redirect to a different host")
        func stripsHeadersOnCrossHostRedirect() async throws {
            let captured = CapturedRequestBox()
            let initial = CapturedRequestBox()
            stub(condition: isHost("proxy.example.com")) { request in
                initial.set(request)
                return HTTPStubsResponse(data: Data(), statusCode: 307, headers: ["Location": "https://other.example.com/flags"])
            }
            stub(condition: isHost("other.example.com")) { request in
                captured.set(request)
                return HTTPStubsResponse(jsonObject: ["featureFlags": [:]], statusCode: 200, headers: nil)
            }
            let config = PostHogConfig(projectToken: "test_project_token", host: "https://proxy.example.com")
            config.requestHeaders = ["Authorization": "Bearer test-jwt"]
            let sut = PostHogApi(config)

            await withCheckedContinuation { continuation in
                sut.flags(distinctId: "x", anonymousId: nil, groups: [:], personProperties: [:]) { _, _ in continuation.resume() }
            }

            let original = try #require(initial.request)
            #expect(original.value(forHTTPHeaderField: "Authorization") == "Bearer test-jwt")
            let destination = try #require(captured.request)
            #expect(destination.url?.host == "other.example.com")
            #expect(destination.value(forHTTPHeaderField: "Authorization") == nil)
        }
    }

    @Suite("Test flags endpoint with different host paths")
    class TestFlagsEndpoint: BaseTestSuite {
        @Test("feature flag retry delay starts at 300ms and doubles")
        func featureFlagRetryDelayStartsAt300msAndDoubles() {
            #expect(abs(PostHogApi.featureFlagsRetryDelay(forFailedAttempt: 1) - 0.3) < 0.0001)
            #expect(abs(PostHogApi.featureFlagsRetryDelay(forFailedAttempt: 2) - 0.6) < 0.0001)
            #expect(abs(PostHogApi.featureFlagsRetryDelay(forFailedAttempt: 3) - 1.2) < 0.0001)
        }

        @Test("retries transient URLSession errors before returning flags", arguments: [
            NSURLErrorTimedOut,
            NSURLErrorNetworkConnectionLost,
            NSURLErrorNotConnectedToInternet,
            NSURLErrorCannotFindHost,
            NSURLErrorDNSLookupFailed,
            NSURLErrorSecureConnectionFailed,
        ])
        func retriesURLSessionErrors(errorCode: Int) async throws {
            server.reset(flagsCount: 2)

            var requestCount = 0
            let requestCountLock = NSLock()
            let networkError = NSError(domain: NSURLErrorDomain, code: errorCode, userInfo: nil)
            server.flagsResponseHandler = { _ in
                requestCountLock.lock()
                requestCount += 1
                let currentRequestCount = requestCount
                requestCountLock.unlock()

                if currentRequestCount == 1 {
                    return HTTPStubsResponse(error: networkError)
                }

                return HTTPStubsResponse(jsonObject: ["errorsWhileComputingFlags": false], statusCode: 200, headers: nil)
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 1
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            #expect(try #require(resp.0)["errorsWhileComputingFlags"] as! Bool == false)
            #expect(resp.1 == nil)
            #expect(server.flagsRequests.count == 2)
        }

        @Test("retries retryable HTTP status responses before returning flags", arguments: [502, 504])
        func retriesRetryableHTTPStatusResponses(statusCode: Int) async throws {
            server.reset(flagsCount: 2)

            var requestCount = 0
            let requestCountLock = NSLock()
            server.flagsResponseHandler = { _ in
                requestCountLock.lock()
                requestCount += 1
                let currentRequestCount = requestCount
                requestCountLock.unlock()

                if currentRequestCount == 1 {
                    return HTTPStubsResponse(jsonObject: ["error": "server error"], statusCode: Int32(statusCode), headers: nil)
                }

                return HTTPStubsResponse(
                    jsonObject: [
                        "errorsWhileComputingFlags": false,
                        "featureFlags": ["retry-flag": "success"],
                    ],
                    statusCode: 200,
                    headers: nil
                )
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 1
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            let data = try #require(resp.0)
            #expect(data["errorsWhileComputingFlags"] as! Bool == false)
            #expect((data["featureFlags"] as? [String: Any])?["retry-flag"] as? String == "success")
            #expect(resp.1 == nil)
            #expect(server.flagsRequests.count == 2)
        }

        @Test("does not retry retryable HTTP status responses when feature flag request max retries is zero", arguments: [502, 504])
        func doesNotRetryRetryableHTTPStatusResponsesWhenFeatureFlagRequestMaxRetriesIsZero(statusCode: Int) async throws {
            server.reset(flagsCount: 1)
            server.flagsResponseHandler = { _ in
                HTTPStubsResponse(jsonObject: ["error": "server error"], statusCode: Int32(statusCode), headers: nil)
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 0
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            try await Task.sleep(nanoseconds: 50_000_000)

            #expect(resp.0 == nil)
            #expect(resp.1 != nil)
            #expect(server.flagsRequests.count == 1)
        }

        @Test("does not retry when feature flag request max retries is zero")
        func doesNotRetryWhenFeatureFlagRequestMaxRetriesIsZero() async throws {
            server.reset(flagsCount: 1)
            let networkError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: nil)
            server.flagsResponseHandler = { _ in
                HTTPStubsResponse(error: networkError)
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 0
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            try await Task.sleep(nanoseconds: 50_000_000)

            #expect(resp.0 == nil)
            #expect(resp.1 != nil)
            #expect(server.flagsRequests.count == 1)
        }

        @Test("stops retrying retryable HTTP status responses after feature flag request max retries", arguments: [502, 504])
        func stopsRetryingRetryableHTTPStatusResponsesAfterFeatureFlagRequestMaxRetries(statusCode: Int) async throws {
            server.reset(flagsCount: 3)
            server.flagsResponseHandler = { _ in
                HTTPStubsResponse(jsonObject: ["error": "server error"], statusCode: Int32(statusCode), headers: nil)
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 2
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            #expect(resp.0 == nil)
            #expect(resp.1 != nil)
            #expect(server.flagsRequests.count == 3)
        }

        @Test("stops retrying transient URLSession errors after feature flag request max retries")
        func stopsRetryingTransientURLSessionErrorsAfterFeatureFlagRequestMaxRetries() async throws {
            server.reset(flagsCount: 3)
            let networkError = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut, userInfo: nil)
            server.flagsResponseHandler = { _ in
                HTTPStubsResponse(error: networkError)
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 2
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            #expect(resp.0 == nil)
            #expect(resp.1 != nil)
            #expect(server.flagsRequests.count == 3)
        }

        @Test("does not retry non-transient URLSession errors", arguments: [NSURLErrorCannotConnectToHost, NSURLErrorCancelled])
        func doesNotRetryNonTransientURLSessionErrors(errorCode: Int) async throws {
            server.reset(flagsCount: 1)
            let networkError = NSError(domain: NSURLErrorDomain, code: errorCode, userInfo: nil)
            server.flagsResponseHandler = { _ in
                HTTPStubsResponse(error: networkError)
            }

            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            config.featureFlagRequestMaxRetries = 1
            let sut = PostHogApi(config)

            let resp = await getApiResponse { completion in
                sut.flags(distinctId: "", anonymousId: "", groups: [:], personProperties: [:]) { data, error in
                    completion((data, error))
                }
            }

            try await Task.sleep(nanoseconds: 50_000_000)

            #expect(resp.0 == nil)
            #expect(resp.1 != nil)
            #expect(server.flagsRequests.count == 1)
        }

        @Test("does not retry HTTP error responses", arguments: [408, 429, 500])
        func doesNotRetryHTTPErrorResponses(statusCode: Int) async throws {
            try await testFlagsDoesNotRetryHTTPStatus(statusCode)
        }

        @Test("with host containing no path")
        func testHostWithNoPath() async throws {
            try await testFlagsEndpoint(forHost: "http://localhost")
        }

        @Test("with host containing no path and trailing slash")
        func testHostWithNoPathAndTrailingSlash() async throws {
            try await testFlagsEndpoint(forHost: "http://localhost/")
        }

        @Test("with host containing path")
        func testHostWithPath() async throws {
            try await testFlagsEndpoint(forHost: "http://localhost/api/v1")
        }

        @Test("with host containing path and trailing slash")
        func testHostWithPathAndTrailingSlash() async throws {
            try await testFlagsEndpoint(forHost: "http://localhost/api/v1/")
        }

        @Test("with host containing port number")
        func testHostWithPortNumber() async throws {
            try await testFlagsEndpoint(forHost: "http://localhost:9000")
        }

        @Test("with host containing port number and path")
        func testHostWithPortNumberAndPath() async throws {
            try await testFlagsEndpoint(forHost: "http://localhost:9000/api/v1")
        }

        @Test("with host containing port number, path and trailing slash")
        func testHostWithPortNumberAndTrailingSlash() async throws {
            try await testFlagsEndpoint(forHost: "http://localhost:9000/api/v1/")
        }
    }

    @Suite("Upload response handling", .serialized)
    final class TestUploadResponseHandling {
        @Test("preserves an HTTP status when URLSession also returns an error", arguments: [200, 400, 408, 429, 503])
        func preservesHTTPStatusAlongsideError(statusCode: Int) throws {
            let url = try #require(URL(string: "http://localhost/batch"))
            let httpResponse = try #require(HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: nil))
            let error = URLError(.timedOut)
            var uploadInfo: PostHogUploadInfo?

            processUploadResponse(endpointName: "batch", data: nil, response: httpResponse, error: error) {
                uploadInfo = $0
            }

            let result = try #require(uploadInfo)
            #expect(result.statusCode == statusCode)
            #expect((result.error as? URLError)?.code == .timedOut)
        }

        @Test("reports no status for a redirect left on a failed task", arguments: [301, 302, 307, 308])
        func dropsRedirectStatusAlongsideError(statusCode: Int) throws {
            let url = try #require(URL(string: "http://localhost/i/v1/logs"))
            let httpResponse = try #require(HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: nil, headerFields: ["Retry-After": "30"]))
            let error = URLError(.httpTooManyRedirects)
            var uploadInfo: PostHogUploadInfo?

            processUploadResponse(endpointName: "logs", data: nil, response: httpResponse, error: error) {
                uploadInfo = $0
            }

            let result = try #require(uploadInfo)
            // no status keeps the records retryable for the logs and push-unregister
            // policies, which classify 3xx as terminal
            #expect(result.statusCode == nil)
            #expect(result.retryAfter == 30)
            #expect((result.error as? URLError)?.code == .httpTooManyRedirects)
        }

        @Test("preserves Retry-After when URLSession also returns an error")
        func preservesRetryAfterAlongsideError() throws {
            let url = try #require(URL(string: "http://localhost/batch"))
            let httpResponse = try #require(HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "120"]))
            let error = URLError(.networkConnectionLost)
            var uploadInfo: PostHogUploadInfo?

            processUploadResponse(endpointName: "batch", data: nil, response: httpResponse, error: error) {
                uploadInfo = $0
            }

            let result = try #require(uploadInfo)
            #expect(result.statusCode == 429)
            #expect(result.retryAfter == 120)
        }
    }

    @Suite("Non-HTTPURLResponse handling", .serialized)
    final class TestNonHTTPResponseHandling {
        private func getSut() -> PostHogApi {
            let config = PostHogConfig(projectToken: "test_project_token", host: "http://localhost")
            let sessionConfig = URLSessionConfiguration.ephemeral
            sessionConfig.protocolClasses = [NonHTTPResponseURLProtocol.self]
            config.urlSessionConfiguration = sessionConfig
            return PostHogApi(config)
        }

        @Test("flags completes gracefully when the response is not an HTTPURLResponse")
        func flagsHandlesNonHTTPResponse() async {
            let sut = getSut()

            let resp: ([String: Any]?, Error?) = await withCheckedContinuation { continuation in
                sut.flags(distinctId: "x", anonymousId: nil, groups: [:], personProperties: [:]) { data, error in
                    continuation.resume(returning: (data, error))
                }
            }

            #expect(resp.0 == nil)
            #expect(resp.1 == nil)
        }

        @Test("remote config completes gracefully when the response is not an HTTPURLResponse")
        func remoteConfigHandlesNonHTTPResponse() async {
            let sut = getSut()

            let resp: ([String: Any]?, Error?) = await withCheckedContinuation { continuation in
                sut.remoteConfig { data, error in
                    continuation.resume(returning: (data, error))
                }
            }

            #expect(resp.0 == nil)
            #expect(resp.1 == nil)
        }
    }
}

/// Replies to every request with a plain `URLResponse` (not `HTTPURLResponse`),
/// the case that used to hit a force-cast crash in the flags/remote config handlers.
private final class NonHTTPResponseURLProtocol: URLProtocol {
    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let data = Data("{}".utf8)
        let response = URLResponse(url: url, mimeType: "application/json", expectedContentLength: data.count, textEncodingName: nil)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class CapturedRequestBox {
    private let lock = NSLock()
    private var stored: URLRequest?

    var request: URLRequest? {
        lock.withLock { stored }
    }

    func set(_ request: URLRequest) {
        lock.withLock { stored = request }
    }
}
