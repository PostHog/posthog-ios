import Foundation
@_spi(PostHogInternal) import PostHog
import Vapor

// Redirect all SDK on-disk storage into a private sandbox this adapter fully owns, so a
// test can be isolated by wiping the sandbox wholesale — without the adapter having to
// mirror the SDK's internal path layout (Application Support / <bundleId> / <token> / …).
// CFFIXED_USER_HOME makes Foundation resolve NSHomeDirectory() (and the Application Support
// directory under it) here; HOME covers any path that derives from it. Set before any SDK
// call so the first storage lookup already uses the sandbox.
let adapterStorageHome = (NSTemporaryDirectory() as NSString).appendingPathComponent("posthog-ios-compliance-home")
setenv("CFFIXED_USER_HOME", adapterStorageHome, 1)
setenv("HOME", adapterStorageHome, 1)

/// Records the SDK's log lines for /state and still prints them. The SDK logs with `print`, so
/// this reads stdout through a pipe and keeps the lines with the SDK's prefix.
final class SdkLogRecorder {
    private let lock = NSLock()
    private var lines: [String] = []
    private let resetMarker = "[PostHogAdapterLogReset]"
    private let resetDone = DispatchSemaphore(value: 0)

    func start() {
        setvbuf(stdout, nil, _IOLBF, 0)
        let original = dup(STDOUT_FILENO)
        var fds: [Int32] = [0, 0]
        pipe(&fds)
        dup2(fds[1], STDOUT_FILENO)
        close(fds[1])
        let source = fds[0]

        Thread.detachNewThread { [self] in
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(source, &buffer, buffer.count)
                if count <= 0 { return }
                _ = write(original, buffer, count)
                pending.append(contentsOf: buffer[0 ..< count])
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[pending.startIndex ..< newline], as: UTF8.self)
                    pending.removeSubrange(pending.startIndex ... newline)
                    if line == resetMarker {
                        lock.withLock { lines = [] }
                        resetDone.signal()
                    } else if line.hasPrefix("[PostHog]") {
                        lock.withLock { lines.append(line) }
                    }
                }
            }
        }
    }

    func snapshot() -> [String] {
        lock.withLock { lines }
    }

    /// Clears through the pipe, so lines from an earlier test still in it can't reach the next one.
    func reset() {
        print(resetMarker)
        _ = resetDone.wait(timeout: .now() + 2)
    }
}

let sdkLogRecorder = SdkLogRecorder()
sdkLogRecorder.start()

// Global state for the adapter
class AdapterState {
    var posthogSDK: PostHogSDK?
    var capturedEvents: [[String: Any]] = []
    var totalEventsCaptured = 0
    var apiKey: String?
    var host: String?

    func reset() {
        capturedEvents = []
        totalEventsCaptured = 0
        apiKey = nil
        host = nil
        RequestInterceptor.reset()
        sdkLogRecorder.reset()
    }
}

let state = AdapterState()

// Wipe PostHog's on-disk storage so queued events, cached flags, and groups don't
// leak across tests. close() tears down the SDK but leaves its file-backed queue and
// storage on disk; the harness resets before every test and expects a clean slate.
// All SDK storage is redirected under adapterStorageHome (see CFFIXED_USER_HOME above),
// so nuking that one directory clears everything regardless of the SDK's internal path
// layout. The SDK recreates the directories it needs on the next setup().
func clearPostHogStorage() {
    try? FileManager.default.removeItem(atPath: adapterStorageHome)
}

// Events still on disk in the analytics and AI queues, one file per event. Reading the
// queue folders reflects what the SDK actually kept: a terminal 4xx removes the batch,
// and a partial-retry 200 keeps the retried events.
func pendingQueuedEventCount() -> Int {
    let fileManager = FileManager.default
    guard let walker = fileManager.enumerator(atPath: adapterStorageHome) else { return 0 }
    var count = 0
    for case let path as String in walker {
        let name = (path as NSString).lastPathComponent
        guard name == "posthog.queueFolder.uuid" || name == "posthog.aiFolder" else { continue }
        let folder = (adapterStorageHome as NSString).appendingPathComponent(path)
        count += (try? fileManager.contentsOfDirectory(atPath: folder).count) ?? 0
    }
    return count
}

// Configure and create the Vapor application
var env = try Environment.detect()
try LoggingSystem.bootstrap(from: &env)
let app = try await Application.make(env)

// Middleware to log all requests
app.middleware.use(RouteLoggingMiddleware())

// Health endpoint
app.get("health") { req async throws -> Response in
    let health: [String: Any] = [
        "sdk_name": postHogSdkName,
        "sdk_version": postHogVersion,
        "adapter_version": "1.0.0",
        // Declares which test suites apply. The iOS SDK posts events to
        // /i/v1/analytics/events (capture_v1) with gzip. Without this, the
        // harness skips the capability-gated capture suites entirely.
        // Durable ingestion retries retain events beyond a retry-count budget.
        "capabilities": [
            "capture_v1", "capture_ai_v1", "encoding_gzip", "event_options",
            "disable_geoip", "generated_payloads", "log_capture", "property_layers", "fail_open",
            "unbounded_retries",
        ],
    ]

    print("[ADAPTER] GET /health")
    return try await health.encodeResponse(for: req)
}

// Init endpoint
app.post("init") { req async throws -> Response in
    struct InitRequest: Content {
        let apiKey: String
        let host: String
        let flushAt: Int?
        let flushIntervalMs: Int?
        let maxRetries: Int?
        let enableCompression: Bool?
        let disableGeoip: Bool?
        let superProperties: [String: AnyCodable]?
        // Declarative hook: {"set_properties": {...}} sets those keys on every event.
        let beforeSend: [String: AnyCodable]?

        enum CodingKeys: String, CodingKey {
            // Wire field name remains api_key, but it carries the PostHog project token.
            case apiKey = "api_key"
            case host
            case flushAt = "flush_at"
            case flushIntervalMs = "flush_interval_ms"
            case maxRetries = "max_retries"
            case enableCompression = "enable_compression"
            case disableGeoip = "disable_geoip"
            case superProperties = "super_properties"
            case beforeSend = "before_send"
        }
    }

    let initReq = try req.content.decode(InitRequest.self)

    // An empty or personal (phx_) token is passed through as given: setup() leaves the SDK
    // disabled, so captures send nothing (fail_open).

    // Rewrite host.docker.internal to localhost since adapter runs on macOS host
    let host = initReq.host.replacingOccurrences(of: "host.docker.internal", with: "localhost")

    print("[ADAPTER] POST /init - api_key: \(initReq.apiKey), host: \(host) (original: \(initReq.host))")

    // Tear down any previous SDK instance. setup() is a no-op while the singleton
    // is already enabled, so without this the first test's config (token, host)
    // would freeze for every subsequent test. close() is a no-op if not enabled.
    RequestInterceptor.fenceOffCurrentSDK()
    PostHogSDK.shared.close()
    clearPostHogStorage()

    // Reset state
    state.reset()

    // Create PostHog configuration
    let config = PostHogConfig(projectToken: initReq.apiKey, host: host)

    // Configure for fast flushing in tests. When the harness explicitly raises
    // flush_at to verify batching, keep the timer out of the way so events are
    // flushed by the harness's explicit /flush call rather than split by a
    // periodic flush between /capture requests.
    config.flushAt = initReq.flushAt ?? 1
    let defaultFlushIntervalMs = config.flushAt > 1 ? 5000 : 500
    config.flushIntervalSeconds = TimeInterval(initReq.flushIntervalMs ?? defaultFlushIntervalMs) / 1000.0
    config.pushNotificationSubscriptionMaxRetries = initReq.maxRetries ?? config.pushNotificationSubscriptionMaxRetries
    if initReq.enableCompression == false {
        config.compression = .none
        config.captureAiCompression = .none
    }
    config.disableGeoIp = initReq.disableGeoip ?? config.disableGeoIp
    config.debug = true
    if let setProperties = initReq.beforeSend?["set_properties"]?.value as? [String: Any] {
        config.setBeforeSend { event in
            event.properties.merge(setProperties) { _, new in new }
            return event
        }
    }

    // Disable features for testing
    config.captureApplicationLifecycleEvents = false
    config.captureScreenViews = false
    config.preloadFeatureFlags = false
    config.sendFeatureFlagEvent = false
    config.enableSwizzling = false
    // The harness models a server SDK: it never identifies, and expects person
    // processing on unless an event opts out.
    config.personProfiles = .always

    #if os(iOS)
        config.sessionReplay = false
        config.surveys = false
    #endif

    // Configure custom URLSession with our RequestInterceptor
    let sessionConfig = URLSessionConfiguration.default
    sessionConfig.protocolClasses = [RequestInterceptor.self]
    sessionConfig.httpAdditionalHeaders = [RequestInterceptor.generationHeader: String(RequestInterceptor.generation)]
    config.urlSessionConfiguration = sessionConfig

    print("[ADAPTER] Config - flushAt: \(config.flushAt), flushInterval: \(config.flushIntervalSeconds)s")
    print("[ADAPTER] Configured URLSession with RequestInterceptor")

    // Initialize PostHog SDK
    PostHogSDK.shared.setup(config)
    if let superProperties = initReq.superProperties {
        PostHogSDK.shared.register(superProperties.mapValues(\.value))
    }
    state.posthogSDK = PostHogSDK.shared
    state.apiKey = initReq.apiKey
    state.host = host

    print("[ADAPTER] PostHog SDK initialized")

    let result = ["status": "ok"]
    return try await result.encodeResponse(for: req)
}

/// Parses an RFC 3339 timestamp with any UTC offset, with or without fractional seconds.
func parseHarnessTimestamp(_ value: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: value) {
        return date
    }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: value)
}

// Capture endpoint
app.post("capture") { req async throws -> Response in
    struct CaptureRequest: Content {
        let event: String
        let distinctId: String?
        let properties: [String: AnyCodable]?
        let timestamp: String?
        let options: [String: AnyCodable]?

        enum CodingKeys: String, CodingKey {
            case event
            case distinctId = "distinct_id"
            case properties
            case timestamp
            case options
        }
    }

    let captureReq = try req.content.decode(CaptureRequest.self)
    print("[ADAPTER] POST /capture - event: \(captureReq.event), distinct_id: \(captureReq.distinctId ?? "nil")")

    guard let sdk = state.posthogSDK else {
        throw Abort(.badRequest, reason: "SDK not initialized. Call /init first.")
    }

    // Convert properties
    var props: [String: Any] = [:]
    if let properties = captureReq.properties {
        for (key, value) in properties {
            props[key] = value.value
        }
    }

    // Capture the event with distinct_id parameter (don't use identify())
    // This ensures the distinct_id is set for THIS event, not globally
    // The harness may send a non-UTC offset; parsing keeps the instant, and the SDK serializes it as UTC.
    let timestamp = captureReq.timestamp.flatMap(parseHarnessTimestamp)
    sdk.capture(
        captureReq.event,
        distinctId: captureReq.distinctId,
        properties: props,
        timestamp: timestamp,
        options: captureReq.options?.mapValues(\.value)
    )

    state.totalEventsCaptured += 1
    print("[ADAPTER] Event captured: \(captureReq.event)")

    let result = ["status": "ok"]
    return try await result.encodeResponse(for: req)
}

// AI capture endpoint: same request as /capture, sent with captureAi to /i/v1/ai/events.
// AI events can be up to 48,000,000 bytes, plus the rest of the event, over Vapor's default 16 KB body limit.
app.on(.POST, "capture_ai", body: .collect(maxSize: "49mb")) { req async throws -> Response in
    struct CaptureAiRequest: Content {
        let event: String
        let distinctId: String?
        let properties: [String: AnyCodable]?
        let timestamp: String?
        let options: [String: AnyCodable]?
        let padPropertiesToBytes: Int?
        let marker: String?

        enum CodingKeys: String, CodingKey {
            case event
            case distinctId = "distinct_id"
            case properties
            case timestamp
            case options
            case padPropertiesToBytes = "pad_properties_to_bytes"
            case marker
        }
    }

    let captureReq = try req.content.decode(CaptureAiRequest.self)
    print("[ADAPTER] POST /capture_ai - event: \(captureReq.event), distinct_id: \(captureReq.distinctId ?? "nil")")

    guard let sdk = state.posthogSDK else {
        throw Abort(.badRequest, reason: "SDK not initialized. Call /init first.")
    }

    var properties = captureReq.properties?.mapValues(\.value)
    if let targetBytes = captureReq.padPropertiesToBytes {
        properties = try paddedProperties(properties ?? [:], toBytes: targetBytes, marker: captureReq.marker ?? "")
    }

    let uuid = sdk.captureAi(
        captureReq.event,
        distinctId: captureReq.distinctId,
        properties: properties,
        timestamp: captureReq.timestamp.flatMap(parseHarnessTimestamp),
        options: captureReq.options?.mapValues(\.value)
    )

    if uuid != nil {
        state.totalEventsCaptured += 1
    }

    var result: [String: Any] = ["success": true]
    result["uuid"] = uuid
    return try await result.encodeResponse(for: req)
}

/// Adds a `$test_padding` string so `properties`, as compact UTF-8 JSON, is exactly `targetBytes`
/// long (generated_payloads). The padding starts with `marker`.
func paddedProperties(_ properties: [String: Any], toBytes targetBytes: Int, marker: String) throws -> [String: Any] {
    // The harness asks for at most ~9 MiB; refuse anything far beyond that instead of allocating it.
    let maxTargetBytes = 64 * 1024 * 1024
    guard targetBytes <= maxTargetBytes else {
        throw Abort(.badRequest, reason: "pad_properties_to_bytes \(targetBytes) is over the \(maxTargetBytes)-byte limit.")
    }
    var padded = properties
    padded["$test_padding"] = marker
    let baseBytes = try JSONSerialization.data(withJSONObject: padded).count
    guard baseBytes <= targetBytes else {
        throw Abort(.badRequest, reason: "Properties are already \(baseBytes) bytes, over \(targetBytes).")
    }
    padded["$test_padding"] = marker + String(repeating: "x", count: targetBytes - baseBytes)
    return padded
}

func fetchFlagsWithRetry(flagsURL: URL, payload: [String: Any]) async throws -> Data {
    let body = try JSONSerialization.data(withJSONObject: payload)
    var lastStatus = 0

    for _ in 0 ..< 3 {
        var flagsRequest = URLRequest(url: flagsURL)
        flagsRequest.httpMethod = "POST"
        flagsRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        flagsRequest.httpBody = body

        let (data, response) = try await URLSession.shared.data(for: flagsRequest)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
        if (200 ..< 300).contains(statusCode) {
            return data
        }

        lastStatus = statusCode
        guard statusCode == 502 || statusCode == 504 else {
            break
        }
    }

    throw Abort(.internalServerError, reason: "flags request failed with status \(lastStatus)")
}

// Feature flag evaluation endpoint
app.post("get_feature_flag") { req async throws -> Response in
    struct FlagRequest: Content {
        let key: String
        let distinctId: String
        let personProperties: [String: AnyCodable]?
        let groups: [String: AnyCodable]?
        let groupProperties: [String: AnyCodable]?
        let disableGeoip: Bool?
        let forceRemote: Bool?

        enum CodingKeys: String, CodingKey {
            case key
            case distinctId = "distinct_id"
            case personProperties = "person_properties"
            case groups
            case groupProperties = "group_properties"
            case disableGeoip = "disable_geoip"
            case forceRemote = "force_remote"
        }
    }

    let flagReq = try req.content.decode(FlagRequest.self)
    print("[ADAPTER] POST /get_feature_flag - key: \(flagReq.key), distinct_id: \(flagReq.distinctId)")

    guard let sdk = state.posthogSDK else {
        throw Abort(.badRequest, reason: "SDK not initialized. Call /init first.")
    }

    guard let apiKey = state.apiKey, let host = state.host else {
        throw Abort(.badRequest, reason: "SDK not initialized. Call /init first.")
    }

    var personProperties: [String: Any] = ["distinct_id": flagReq.distinctId]
    if let requestedPersonProperties = flagReq.personProperties {
        for (key, value) in requestedPersonProperties {
            personProperties[key] = value.value
        }
    }

    var groups: [String: Any] = [:]
    if let requestedGroups = flagReq.groups {
        for (key, value) in requestedGroups {
            groups[key] = value.value
        }
    }

    var groupProperties: [String: Any] = [:]
    if let requestedGroupProperties = flagReq.groupProperties {
        for (key, value) in requestedGroupProperties {
            groupProperties[key] = value.value
        }
    }

    let flagsPayload: [String: Any] = [
        "api_key": apiKey,
        "distinct_id": flagReq.distinctId,
        "person_properties": personProperties,
        "groups": groups,
        "group_properties": groupProperties,
        "geoip_disable": flagReq.disableGeoip ?? false,
        "flag_keys_to_evaluate": [flagReq.key],
    ]

    guard let flagsURL = URL(string: host.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/flags/?v=2") else {
        throw Abort(.internalServerError, reason: "Invalid host URL: \(host)")
    }
    let data = try await fetchFlagsWithRetry(flagsURL: flagsURL, payload: flagsPayload)
    let decoded = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    let flags = decoded?["featureFlags"] as? [String: Any] ?? decoded?["flags"] as? [String: Any]
    let value = flags?[flagReq.key] ?? false
    print("[ADAPTER] Flag \(flagReq.key) resolved to: \(String(describing: value))")

    let flagDetails = (decoded?["flags"] as? [String: Any])?[flagReq.key] as? [String: Any]
    let flagMetadata = flagDetails?["metadata"] as? [String: Any]

    var callProperties: [String: Any] = [
        "$feature_flag": flagReq.key,
        "$feature_flag_response": value,
        "$feature/\(flagReq.key)": value,
    ]
    if let hasExperiment = flagMetadata?["has_experiment"] as? Bool {
        callProperties["$feature_flag_has_experiment"] = hasExperiment
    }

    sdk.capture(
        "$feature_flag_called",
        distinctId: flagReq.distinctId,
        properties: callProperties
    )
    sdk.flush()
    await RequestInterceptor.waitForFlushSettle()

    var result: [String: Any] = ["success": true]
    result["value"] = value

    return try await result.encodeResponse(for: req)
}

// Flush endpoint - critical for tests!
app.post("flush") { req async throws -> Response in
    print("[ADAPTER] POST /flush - forcing SDK flush")

    guard let sdk = state.posthogSDK else {
        throw Abort(.badRequest, reason: "SDK not initialized. Call /init first.")
    }

    sdk.flush()
    await RequestInterceptor.waitForFlushSettle()

    print("[ADAPTER] Flush complete, waited for network requests")

    let result = ["status": "ok"]
    return try await result.encodeResponse(for: req)
}

// State endpoint - returns internal state for test assertions
app.get("state") { req async throws -> Response in
    print("[ADAPTER] GET /state")

    let stateData: [String: Any] = [
        "pending_events": pendingQueuedEventCount(),
        "total_events_captured": state.totalEventsCaptured,
        "total_events_sent": RequestInterceptor.totalEventsSent,
        "total_retries": RequestInterceptor.trackedRequests.filter { $0.retryAttempt > 0 }.count,
        "last_error": NSNull(),
        "log_lines": sdkLogRecorder.snapshot(),
        "requests_made": RequestInterceptor.trackedRequests.map { request in
            [
                "timestamp_ms": request.timestampMs,
                "status_code": request.statusCode,
                "retry_attempt": request.retryAttempt,
                "event_count": request.eventCount,
                "uuid_list": request.uuidList,
            ]
        },
    ]

    print("[ADAPTER] State - total_events_sent: \(RequestInterceptor.totalEventsSent), requests: \(RequestInterceptor.trackedRequests.count)")

    return try await stateData.encodeResponse(for: req)
}

// Reset endpoint
app.post("reset") { req async throws -> Response in
    print("[ADAPTER] POST /reset")

    // Fully tear down the SDK (close, not reset). PostHogSDK.reset() correctly
    // reloads feature flags as the anonymous user — that's intended SDK behavior
    // for a real-app logout, since the flag cache would otherwise be stale. The
    // harness's per-test mock window just doesn't accommodate it: the reload
    // lands as an extra /flags in the next test ("Expected 0, got 1" lifecycle
    // failures). close() does no network I/O, which fits test teardown.
    RequestInterceptor.fenceOffCurrentSDK()
    state.posthogSDK?.close()
    state.posthogSDK = nil
    clearPostHogStorage()

    // Reset adapter state
    state.reset()

    print("[ADAPTER] Reset complete")

    let result = ["status": "ok"]
    return try await result.encodeResponse(for: req)
}

// Middleware for logging requests
struct RouteLoggingMiddleware: AsyncMiddleware {
    func respond(to request: Request, chainingTo next: AsyncResponder) async throws -> Response {
        print("[ADAPTER] \(request.method) \(request.url.path)")
        return try await next.respond(to: request)
    }
}

// Helper for encoding dictionaries as JSON
extension Dictionary where Key == String, Value == Any {
    func encodeResponse(for _: Request) async throws -> Response {
        let data = try JSONSerialization.data(withJSONObject: self)
        var headers = HTTPHeaders()
        headers.add(name: .contentType, value: "application/json")
        return Response(status: .ok, headers: headers, body: .init(data: data))
    }
}

// Helper for encoding arrays as JSON
extension Array where Element == [String: Any] {
    func encodeResponse(for _: Request) async throws -> Response {
        let data = try JSONSerialization.data(withJSONObject: self)
        var headers = HTTPHeaders()
        headers.add(name: .contentType, value: "application/json")
        return Response(status: .ok, headers: headers, body: .init(data: data))
    }
}

// Helper to decode dynamic JSON
struct AnyCodable: Codable {
    let value: Any

    init(_ value: Any) {
        self.value = value
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if let bool = try? container.decode(Bool.self) {
            value = bool
        } else if let int = try? container.decode(Int.self) {
            value = int
        } else if let double = try? container.decode(Double.self) {
            value = double
        } else if let string = try? container.decode(String.self) {
            value = string
        } else if let array = try? container.decode([AnyCodable].self) {
            value = array.map(\.value)
        } else if let dict = try? container.decode([String: AnyCodable].self) {
            value = dict.mapValues { $0.value }
        } else {
            value = NSNull()
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()

        switch value {
        case let bool as Bool:
            try container.encode(bool)
        case let int as Int:
            try container.encode(int)
        case let double as Double:
            try container.encode(double)
        case let string as String:
            try container.encode(string)
        case let array as [Any]:
            try container.encode(array.map { AnyCodable($0) })
        case let dict as [String: Any]:
            try container.encode(dict.mapValues { AnyCodable($0) })
        default:
            try container.encodeNil()
        }
    }
}

// Run the server
print("[ADAPTER] Starting server on port 8080...")
try await app.execute()
try await app.asyncShutdown()
