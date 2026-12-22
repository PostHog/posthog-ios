//
//  PostHogAiEventCapTest.swift
//  PostHogTests
//

import Foundation
import OHHTTPStubs
import OHHTTPStubsSwift
@testable import PostHog
import Testing

/// sdk-specs capture-ai: the AI event cap capture reports, and the refusal of an event for its size.
@Suite("AI event cap", .serialized, .resetsGlobalState)
final class PostHogAiEventCapTest {
    private let server: MockPostHogServer
    private let headroom = PostHogAiEventCap.headroomBytes

    init() {
        deleteSafely(applicationSupportDirectoryURL())
        server = MockPostHogServer()
        server.start(batchCount: 0)
    }

    deinit {
        server.aiResponseHandler = nil
        server.stop()
    }

    private struct Lane {
        let config: PostHogConfig
        let storage: PostHogStorage
        let api: PostHogApi
        let queue: PostHogQueue<PostHogEvent>

        var token: String { config.projectToken }
    }

    private func makeLane(token: String = "phc_ai_cap_\(UUID().uuidString)", configure: (PostHogConfig) -> Void = { _ in }) -> Lane {
        let config = PostHogConfig(projectToken: token, host: "http://localhost:9001")
        config.flushAt = 100
        configure(config)
        let storage = PostHogStorage(config)
        let api = PostHogApi(config, storage: storage)
        return Lane(config: config, storage: storage, api: api, queue: PostHogQueue(config, storage, .ai(api: api), nil))
    }

    private func tearDown(_ lane: Lane) {
        lane.queue.stop()
        lane.queue.clear()
        deleteSafely(lane.storage.appFolderUrl)
    }

    private func requests(_ lane: Lane) -> [URLRequest] {
        server.aiRequests.filter { $0.value(forHTTPHeaderField: "Authorization") == "Bearer \(lane.token)" }
    }

    private func uuids(_ request: URLRequest) -> [String] {
        server.parsePostHogEvents(request).map(\.uuid.postHogUuidString)
    }

    /// A response with a result per event: `result(uuid, requestNumber)` is the entry, `ok` by default.
    private func respond(
        status: Int = 200,
        headers: [String: String] = [:],
        result: @escaping (String, Int) -> [String: Any] = { _, _ in ["result": "ok"] }
    ) {
        let server = server
        server.aiResponseHandler = { request, index in
            let entries = (server.parseRequest(request)?["batch"] as? [[String: Any]] ?? [])
                .compactMap { $0["uuid"] as? String }
                .map { ($0, result($0, index)) }
            return HTTPStubsResponse(jsonObject: ["results": Dictionary(uniqueKeysWithValues: entries)], statusCode: Int32(status), headers: headers)
        }
    }

    private func send(_ lane: Lane, _ events: [PostHogEvent] = [PostHogEvent(event: "$ai_span", distinctId: "user")]) async {
        await withCheckedContinuation { continuation in
            lane.api.captureAi(events: events) { _ in continuation.resume() }
        }
    }

    private func storedEvents(_ lane: Lane) -> [PostHogEvent] {
        lane.queue.fileQueue.peekEntries(100).compactMap { PostHogEvent.fromJSON($0.data) }
    }

    private func generation(inputBytes: Int, uuid: UUID = UUID.v7()) -> PostHogEvent {
        PostHogEvent(
            event: "$ai_generation", distinctId: "user",
            properties: ["$ai_input": String(repeating: "a", count: inputBytes), "$ai_model": "gpt"], uuid: uuid
        )
    }

    // MARK: Learning the cap

    @Test("a cap above the starting value lets a larger event through with its content")
    func headerRaisesLimit() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond(headers: [PostHogAiEventCap.headerName: "13000000"])
        await send(lane)

        // At over 5 MiB the queue sends it by itself.
        let event = generation(inputBytes: 12_500_000)
        #expect(lane.queue.add(event))
        await waitUntil { self.requests(lane).count == 2 }

        let sent = requests(lane).last.flatMap { server.parsePostHogEvents($0).first }
        #expect(sent?.uuid == event.uuid)
        #expect(sent?.properties["$ai_input"] != nil)
    }

    @Test("a cap below the starting value removes the content of an event over it before sending")
    func headerLowersLimit() async throws {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond(headers: [PostHogAiEventCap.headerName: "5000000"])
        await send(lane)

        #expect(lane.queue.add(generation(inputBytes: 6_000_000)))
        let stored = try #require(storedEvents(lane).first)
        #expect(stored.properties["$ai_input"] == nil)
        #expect(stored.properties["$ai_content_removal_reason"] as? String == "event_too_large")
    }

    @Test("learns the cap from an error response and handles the error as before", arguments: [400, 402, 503])
    func headerOnErrorStatus(status: Int) async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond(status: status, headers: [PostHogAiEventCap.headerName: "5000000"])

        lane.queue.add(PostHogEvent(event: "$ai_span", distinctId: "user"))
        lane.queue.flush()
        await waitUntil { self.requests(lane).count == 1 && !lane.queue.isFlushingForTesting }

        #expect(lane.api.aiEventCap.limitBytes == 5_000_000 + headroom)
        // 503 keeps the event and backs off; 400 and 402 drop it.
        #expect(lane.queue.depth == (status == 503 ? 1 : 0))
        #expect(lane.queue.currentRetryCountForTesting == (status == 503 ? 1 : 0))
    }

    @Test("ignores a malformed header and keeps the last cap", arguments: ["", "12MB", "-1", "0", "999999", "48000001", "1e7"])
    func malformedHeaderIgnored(value: String) async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond(headers: [PostHogAiEventCap.headerName: "13000000"])
        await send(lane)
        respond(headers: [PostHogAiEventCap.headerName: value])
        await send(lane)

        #expect(lane.api.aiEventCap.limitBytes == 13_000_000 + headroom)
    }

    @Test("keeps the last cap when a response has no header")
    func missingHeaderKeepsCap() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond(headers: [PostHogAiEventCap.headerName: "13000000"])
        await send(lane)
        respond()
        await send(lane)

        #expect(lane.api.aiEventCap.limitBytes == 13_000_000 + headroom)
    }

    @Test("a lowered option wins over a larger cap")
    func optionBelowCap() {
        let cap = PostHogAiEventCap(configuredBytes: 2_000_000, storage: nil)
        cap.observe(header: "12000000")

        #expect(cap.limitBytes == 2_000_000 + headroom)
    }

    @Test("an option above the starting value applies until a cap is learned, then warns once naming both numbers")
    func optionAboveStartingValue() throws {
        let wasLogging = hedgeLogEnabled
        hedgeLogEnabled = true
        defer { hedgeLogEnabled = wasLogging }
        let cap = PostHogAiEventCap(configuredBytes: 30_000_000, storage: nil)
        #expect(cap.limitBytes == 30_000_000 + headroom)

        let output = try captureStdout {
            cap.observe(header: "12000000")
            cap.observe(header: "11000000")
        }

        #expect(cap.limitBytes == 11_000_000 + headroom)
        let warnings = output.components(separatedBy: "\n").filter { $0.contains("captureAiMaxEventBytes is 30000000 bytes") }
        #expect(warnings.count == 1)
        #expect(warnings.first?.contains("12000000") == true)
    }

    @Test("sizes a queued event against a cap learned after it was queued, and rewrites it in place")
    func queuedEventSizedAgainstNewCap() async throws {
        let lane = makeLane()
        defer { tearDown(lane) }
        let event = generation(inputBytes: 4_000_000)
        #expect(lane.queue.add(event))
        respond(headers: [PostHogAiEventCap.headerName: "3000000"])
        await send(lane)

        lane.queue.flush()
        await waitUntil { lane.queue.depth == 0 }

        let sent = try #require(requests(lane).last.flatMap { server.parsePostHogEvents($0).first })
        #expect(sent.uuid == event.uuid)
        #expect(sent.properties["$ai_input"] == nil)
        #expect(sent.properties["$ai_content_removal_reason"] as? String == "event_too_large")
    }

    @Test("drops a queued event with no content to remove when a learned cap is below its size, without sending it")
    func queuedEventWithoutContentOverNewCap() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        let event = PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["metadata": String(repeating: "a", count: 4_000_000)])
        #expect(lane.queue.add(event))
        respond(headers: [PostHogAiEventCap.headerName: "3000000"])
        await send(lane)

        lane.queue.flush()
        await waitUntil { lane.queue.depth == 0 }

        #expect(lane.queue.depth == 0)
        #expect(requests(lane).count == 1)
        #expect(requests(lane).flatMap { self.uuids($0) }.contains(event.uuid.postHogUuidString) == false)
    }

    @Test("ignores a persisted cap below the floor at launch")
    func persistedCapBelowFloorIgnored() {
        let lane = makeLane()
        defer { tearDown(lane) }
        lane.storage.setInt(forKey: .aiMaxEventBytes, contents: PostHogAiEventCap.learnedFloorBytes - 1)

        let relaunched = PostHogApi(lane.config, storage: PostHogStorage(lane.config))
        #expect(relaunched.aiEventCap.limitBytes == PostHogAiEventCap.startingBytes + headroom)

        lane.storage.setInt(forKey: .aiMaxEventBytes, contents: PostHogAiEventCap.learnedFloorBytes)
        let atFloor = PostHogApi(lane.config, storage: PostHogStorage(lane.config))
        #expect(atFloor.aiEventCap.limitBytes == PostHogAiEventCap.learnedFloorBytes + headroom)
    }

    @Test("keeps the learned cap across reset()")
    func resetKeepsCap() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond(headers: [PostHogAiEventCap.headerName: "5000000"])
        await send(lane)

        lane.storage.reset()

        let relaunched = PostHogApi(lane.config, storage: PostHogStorage(lane.config))
        #expect(relaunched.aiEventCap.limitBytes == 5_000_000 + headroom)
    }

    @Test("persists the cap per project token")
    func persistedCapKeyedByToken() async {
        let lane = makeLane()
        let other = makeLane()
        defer {
            tearDown(lane)
            tearDown(other)
        }
        respond(headers: [PostHogAiEventCap.headerName: "5000000"])
        await send(lane)

        let relaunched = PostHogApi(lane.config, storage: PostHogStorage(lane.config))
        let otherRelaunched = PostHogApi(other.config, storage: PostHogStorage(other.config))
        #expect(relaunched.aiEventCap.limitBytes == 5_000_000 + headroom)
        #expect(otherRelaunched.aiEventCap.limitBytes == PostHogAiEventCap.startingBytes + headroom)
    }

    // MARK: Refusal for size

    private static func tooBig(limit: Int = 12_000_000) -> [String: Any] {
        ["result": "drop", "details": "ai_event_too_big", "limit": limit, "size": limit + 1000]
    }

    /// The second request went as the next attempt of the first: same request ID and `created_at`.
    private func expectNextAttempt(_ sent: [URLRequest]) {
        #expect(sent.map { $0.value(forHTTPHeaderField: "PostHog-Attempt") } == ["1", "2"])
        #expect(sent[1].value(forHTTPHeaderField: "PostHog-Request-Id") == sent[0].value(forHTTPHeaderField: "PostHog-Request-Id"))
        #expect(server.parseRequest(sent[1])?["created_at"] as? String == server.parseRequest(sent[0])?["created_at"] as? String)
    }

    private static func entryId(of event: PostHogEvent, in queue: PostHogQueue<PostHogEvent>) -> String? {
        queue.fileQueue.peekEntries(100).first { PostHogEvent.fromJSON($0.data)?.uuid == event.uuid }?.id
    }

    @Test("counts an event refused for its size that can't go again without its content as dropped for ai_event_too_big")
    func unresentRefusalsCountAsDropped() throws {
        let wasLogging = hedgeLogEnabled
        hedgeLogEnabled = true
        defer { hedgeLogEnabled = wasLogging }
        let lane = makeLane()
        defer { tearDown(lane) }
        let resendable = generation(inputBytes: 2000)
        let alreadyStripped = try #require(generation(inputBytes: 2000).removingAiContent())
        let withoutContent = PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["$ai_model": "gpt"])
        let overLimitWithoutContent = PostHogEvent(
            event: "$ai_generation", distinctId: "user",
            properties: ["$ai_input": "prompt", "blob": String(repeating: "b", count: 1_100_000)]
        )
        let events = [resendable, alreadyStripped, withoutContent, overLimitWithoutContent]
        let uuids = events.map(\.uuid.postHogUuidString)
        let body = try JSONSerialization.data(withJSONObject: [
            "results": Dictionary(uniqueKeysWithValues: uuids.map { ($0, Self.tooBig(limit: 1_000_000)) }),
        ])
        let identity = CaptureV1RequestIdentity(uuids: Set(uuids), requestId: "request", attempt: 1, createdAt: "now")

        var result: PostHogUploadInfo?
        let output = try captureStdout {
            result = lane.api.captureV1Result(
                PostHogUploadInfo(statusCode: 200, error: nil), path: PostHogApi.captureV1AiPath, data: body,
                events: events, identity: identity
            )
        }

        #expect(result?.sizeRefusedRecordIds == [resendable.uuid.postHogUuidString])
        #expect(output.contains("Capture \(PostHogApi.captureV1AiPath) (status 200): 3 dropped (ai_event_too_big: 3), 0 duplicates dropped, 0 to retry."))
    }

    @Test("sends an event refused for its size again once without its content, and learns the limit")
    func resendsWithoutContent() async throws {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond { _, index in index == 1 ? Self.tooBig(limit: 9_000_000) : ["result": "ok"] }
        let event = generation(inputBytes: 2000)
        lane.queue.add(event)
        lane.queue.flush()
        await waitUntil { self.requests(lane).count == 2 && lane.queue.depth == 0 }

        let sent = requests(lane)
        try #require(sent.count == 2)
        let first = try #require(server.parsePostHogEvents(sent[0]).first)
        let resent = try #require(server.parsePostHogEvents(sent[1]).first)
        #expect(first.properties["$ai_input"] != nil)
        #expect(resent.uuid == event.uuid)
        for key in PostHogEvent.aiContentProperties {
            #expect(resent.properties[key] == nil)
        }
        #expect(resent.properties["$ai_model"] as? String == "gpt")
        #expect(resent.properties["$ai_content_removal_reason"] as? String == "event_too_large")
        #expect((resent.properties["$ai_event_bytes_before_removal"] as? Int ?? 0) > 2000)
        #expect(lane.queue.depth == 0)
        #expect(lane.queue.currentRetryCountForTesting == 0)
        #expect(lane.api.aiEventCap.limitBytes == 9_000_000 + headroom)
        #expect(sent[1].value(forHTTPHeaderField: "PostHog-Request-Id") == sent[0].value(forHTTPHeaderField: "PostHog-Request-Id"))
    }

    @Test("reports a stripped event refused again as dropped, after exactly two sends")
    func strippedResendRefusedAgain() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond { _, _ in Self.tooBig() }
        lane.queue.add(generation(inputBytes: 2000))
        lane.queue.flush()
        await waitUntil { lane.queue.depth == 0 && self.requests(lane).count == 2 }
        lane.queue.flush()
        await waitUntil(timeout: 0.3) { false }

        #expect(lane.queue.depth == 0)
        #expect(requests(lane).count == 2)
    }

    @Test("reports an event refused for its size as dropped when it has no content to remove")
    func refusedWithoutContentIsDropped() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond { _, _ in Self.tooBig() }
        lane.queue.add(PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["$ai_model": "gpt"]))
        lane.queue.flush()
        await waitUntil { lane.queue.depth == 0 }
        await waitUntil(timeout: 0.3) { false }

        #expect(requests(lane).count == 1)
    }

    @Test("keeps the stripped copy of a refused event queued, unsent, when the queue stopped during the upload")
    func refusedAfterStopIsKeptUnsent() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        let server = server
        server.aiResponseHandler = { request, _ in
            lane.queue.stop()
            let uuid = server.parsePostHogEvents(request).first?.uuid.postHogUuidString ?? ""
            return HTTPStubsResponse(jsonObject: ["results": [uuid: Self.tooBig()]], statusCode: 200, headers: nil)
        }
        lane.queue.add(generation(inputBytes: 2000))
        lane.queue.flush()
        await waitUntil { !lane.queue.isFlushingForTesting && self.requests(lane).count == 1 }
        await waitUntil(timeout: 0.3) { false }

        #expect(requests(lane).count == 1)
        #expect(lane.queue.depth == 1)
        #expect(storedEvents(lane).allSatisfy { $0.properties["$ai_input"] == nil })
    }

    @Test("doesn't send again an event refused for its size that is still over the limit without its content")
    func refusedStillOverLimitIsDropped() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        respond { _, _ in Self.tooBig(limit: 1_000_000) }
        lane.queue.add(PostHogEvent(
            event: "$ai_generation", distinctId: "user",
            properties: ["$ai_input": "prompt", "blob": String(repeating: "b", count: 1_100_000)]
        ))
        lane.queue.flush()
        await waitUntil { lane.queue.depth == 0 }
        await waitUntil(timeout: 0.3) { false }

        #expect(requests(lane).count == 1)
    }

    @Test("sends the stripped event of a refused one together with an event asked to retry, after the backoff")
    func resendWaitsWithRetryEvent() async throws {
        try await withMockedClock { clock in
            let lane = makeLane()
            defer { tearDown(lane) }
            let large = generation(inputBytes: 2000)
            let flaky = PostHogEvent(event: "$ai_span", distinctId: "user")
            respond { uuid, index in
                guard index == 1 else { return ["result": "ok"] }
                return uuid == large.uuid.postHogUuidString ? Self.tooBig() : ["result": "retry"]
            }
            lane.queue.add(large)
            lane.queue.add(flaky)
            lane.queue.flush()
            await waitUntil { lane.queue.currentRetryCountForTesting == 1 && !lane.queue.isFlushingForTesting }
            clock.date = clock.date.addingTimeInterval(maxRetryDelay + 1)
            lane.queue.flush()
            await waitUntil { lane.queue.depth == 0 }

            let sent = requests(lane)
            try #require(sent.count == 2)
            #expect(Set(uuids(sent[1])) == [large.uuid.postHogUuidString, flaky.uuid.postHogUuidString])
            #expect(sent.map { $0.value(forHTTPHeaderField: "PostHog-Attempt") } == ["1", "2"])
        }
    }

    @Test("retries an event asked to retry as the next attempt when an event refused beside it can't go again")
    func retryKeepsIdentityBesideUnresentRefusal() async throws {
        try await withMockedClock { clock in
            let lane = makeLane()
            defer { tearDown(lane) }
            let withoutContent = PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["$ai_model": "gpt"])
            let flaky = PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["$ai_model": "gpt"])
            respond { uuid, index in
                guard index == 1 else { return ["result": "ok"] }
                return uuid == withoutContent.uuid.postHogUuidString ? Self.tooBig() : ["result": "retry"]
            }
            lane.queue.add(withoutContent)
            lane.queue.add(flaky)
            lane.queue.flush()
            await waitUntil { lane.queue.currentRetryCountForTesting == 1 && !lane.queue.isFlushingForTesting }
            clock.date = clock.date.addingTimeInterval(maxRetryDelay + 1)
            lane.queue.flush()
            await waitUntil { lane.queue.depth == 0 }

            let sent = requests(lane)
            try #require(sent.count == 2)
            #expect(uuids(sent[1]) == [flaky.uuid.postHogUuidString])
            expectNextAttempt(sent)
        }
    }

    @Test("resends only the refused event that has content, as the next attempt, when two are refused for their size")
    func resendKeepsIdentityBesideUnresentRefusal() async throws {
        let lane = makeLane()
        defer { tearDown(lane) }
        let strippable = generation(inputBytes: 2000)
        let withoutContent = PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["$ai_model": "gpt"])
        respond { _, index in index == 1 ? Self.tooBig() : ["result": "ok"] }
        lane.queue.add(strippable)
        lane.queue.add(withoutContent)
        lane.queue.flush()
        await waitUntil { lane.queue.depth == 0 && self.requests(lane).count == 2 }

        let sent = requests(lane)
        try #require(sent.count == 2)
        #expect(uuids(sent[1]) == [strippable.uuid.postHogUuidString])
        expectNextAttempt(sent)
    }

    @Test("keeps the next attempt's identity when the stripped copy of a refused event can't be stored")
    func unstoredResendLeavesTheNextAttempt() async throws {
        try await withMockedClock { clock in
            let lane = makeLane()
            defer { tearDown(lane) }
            let large = generation(inputBytes: 2000)
            let flaky = PostHogEvent(event: "$ai_span", distinctId: "user")
            let server = self.server
            server.aiResponseHandler = { request, index in
                if index == 1, let id = Self.entryId(of: large, in: lane.queue) {
                    lane.queue.fileQueue.remove(ids: [id])
                }
                let results = server.parsePostHogEvents(request).map(\.uuid.postHogUuidString).map { uuid -> (String, [String: Any]) in
                    guard index == 1 else { return (uuid, ["result": "ok"]) }
                    return (uuid, uuid == large.uuid.postHogUuidString ? Self.tooBig() : ["result": "retry"])
                }
                return HTTPStubsResponse(jsonObject: ["results": Dictionary(uniqueKeysWithValues: results)], statusCode: 200, headers: nil)
            }
            lane.queue.add(large)
            lane.queue.add(flaky)
            lane.queue.flush()
            await waitUntil { lane.queue.currentRetryCountForTesting == 1 && !lane.queue.isFlushingForTesting }
            clock.date = clock.date.addingTimeInterval(maxRetryDelay + 1)
            lane.queue.flush()
            await waitUntil { lane.queue.depth == 0 }

            let sent = requests(lane)
            try #require(sent.count == 2)
            #expect(uuids(sent[1]) == [flaky.uuid.postHogUuidString])
            expectNextAttempt(sent)
        }
    }

    @Test("goes on with the rest of the flush after an immediate resend for size")
    func resendKeepsDrainingTheFlush() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        let first = generation(inputBytes: 3 * 1024 * 1024)
        let second = generation(inputBytes: 3 * 1024 * 1024)
        respond { uuid, index in
            index == 1 && uuid == first.uuid.postHogUuidString ? Self.tooBig() : ["result": "ok"]
        }
        // Over the byte threshold, the second add flushes both, in two requests.
        lane.queue.add(first)
        lane.queue.add(second)
        await waitUntil { lane.queue.depth == 0 && self.requests(lane).count == 3 }

        #expect(lane.queue.depth == 0)
        #expect(requests(lane).flatMap { self.uuids($0) } == [first, first, second].map(\.uuid.postHogUuidString))
    }

    @Test("removes a queued event dropped for a learned cap right away, even when the rest of its batch is retried")
    func droppedEntryRemovedDespiteRetry() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        lane.queue.add(PostHogEvent(event: "$ai_span", distinctId: "user"))
        lane.queue.add(PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["metadata": String(repeating: "a", count: 4_000_000)]))
        respond(headers: [PostHogAiEventCap.headerName: "3000000"])
        await send(lane)
        respond(status: 503)

        lane.queue.flush()
        await waitUntil { self.requests(lane).count == 2 && !lane.queue.isFlushingForTesting }

        #expect(lane.queue.depth == 1)
        #expect(lane.queue.currentRetryCountForTesting == 1)
    }

    @Test("retries the rest of a batch as the next attempt when a learned cap drops one of its events")
    func droppedEntryKeepsRetryIdentity() async throws {
        try await withMockedClock { clock in
            let lane = makeLane()
            defer { tearDown(lane) }
            let small = PostHogEvent(event: "$ai_span", distinctId: "user")
            lane.queue.add(small)
            lane.queue.add(PostHogEvent(event: "$ai_span", distinctId: "user", properties: ["metadata": String(repeating: "a", count: 4_000_000)]))
            respond(status: 503, headers: [PostHogAiEventCap.headerName: "3000000"])
            lane.queue.flush()
            await waitUntil { lane.queue.currentRetryCountForTesting == 1 && !lane.queue.isFlushingForTesting }
            respond()
            clock.date = clock.date.addingTimeInterval(maxRetryDelay + 1)
            lane.queue.flush()
            await waitUntil { lane.queue.depth == 0 }

            let sent = requests(lane)
            try #require(sent.count == 2)
            #expect(uuids(sent[0]).count == 2)
            #expect(uuids(sent[1]) == [small.uuid.postHogUuidString])
            expectNextAttempt(sent)
        }
    }

    @Test("strips and sends again an event alone in a request refused with a 413")
    func singleEvent413() async throws {
        let lane = makeLane()
        defer { tearDown(lane) }
        server.aiResponseHandler = { _, index in
            guard index == 1 else {
                return HTTPStubsResponse(jsonObject: ["results": [:]], statusCode: 200, headers: nil)
            }
            return HTTPStubsResponse(jsonObject: [:], statusCode: 413, headers: nil)
        }
        let event = generation(inputBytes: 2000)
        lane.queue.add(event)
        lane.queue.flush()
        await waitUntil { lane.queue.depth == 0 && self.requests(lane).count == 2 }

        let resent = try #require(requests(lane).last.flatMap { server.parsePostHogEvents($0).first })
        #expect(requests(lane).count == 2)
        #expect(resent.uuid == event.uuid)
        #expect(resent.properties["$ai_input"] == nil)
        #expect(lane.api.aiEventCap.limitBytes == PostHogAiEventCap.startingBytes + headroom)
    }

    @Test("halves a batch refused with a 413 instead of stripping its events")
    func multiEvent413() async {
        let lane = makeLane()
        defer { tearDown(lane) }
        server.aiResponseHandler = { _, _ in HTTPStubsResponse(jsonObject: [:], statusCode: 413, headers: nil) }
        lane.queue.add(generation(inputBytes: 2000))
        lane.queue.add(generation(inputBytes: 2000))
        lane.queue.flush()
        await waitUntil { lane.queue.currentBatchCapForTesting == 1 && !lane.queue.isFlushingForTesting }

        #expect(lane.queue.depth == 2)
        #expect(storedEvents(lane).allSatisfy { $0.properties["$ai_input"] != nil })
    }
}
