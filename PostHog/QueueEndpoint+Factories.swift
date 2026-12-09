//
//  QueueEndpoint+Factories.swift
//  PostHog
//

import Foundation

/// `/snapshot` (replay) retry policy: 408, 429, the listed 5xx, plus 3xx redirects.
private func isSnapshotRetriableStatusCode(_ code: Int) -> Bool {
    [408, 429, 500, 502, 503, 504].contains(code)
        || (300 ... 399).contains(code)
}

/// Documented maximum for honoring `Retry-After` on `/i/v1/logs`, matching posthog-js.
/// The queue also caps every `Retry-After` at its 30-second backoff ceiling, which is
/// lower, so in practice the logs queue pauses for at most 30 seconds.
let logsMaxRetryAfterSeconds: TimeInterval = 5 * 60

/// Capture V1 retry policy: 404, 408, 429 and the listed 5xx. Everything else,
/// including 3xx, is terminal; 413 is handled by the queue's batch halving.
func isCaptureV1RetriableStatusCode(_ code: Int) -> Bool {
    [404, 408, 429, 500, 502, 503, 504].contains(code)
}

/// Size limit for a whole serialized AI event at the default `captureAiMaxEventBytes`.
let aiMaxEventBytes = PostHogConfig.Defaults.captureAiMaxEventBytes
/// Soft request size for the capture V1 analytics and AI endpoints, matching
/// the other PostHog SDKs and well under capture V1's 10 MiB request limit.
let captureV1MaxBatchBytes = 5 * 1024 * 1024
/// Soft request size for the `/s` replay endpoint, matching posthog-js's 0.9 MiB
/// replay buffer. Measured on the uncompressed JSON, since capture checks the
/// request size after decompression.
let snapshotMaxBatchBytes = Int(0.9 * 1024 * 1024)
/// Disk budget for queued AI events; the oldest are dropped first.
let aiMaxQueueBytes = 50 * 1024 * 1024

extension QueueEndpoint where Record == PostHogEvent {
    /// Analytics events endpoint: capture V1 (`/i/v1/analytics/events`).
    /// Batches by bytes as well as count, so a batch of large events stays
    /// under the request limit.
    static func batch(api: PostHogApi) -> QueueEndpoint<PostHogEvent> {
        QueueEndpoint<PostHogEvent>(
            storageKey: .queue,
            oldStorageKeys: [.oldQueueFolder, .oldQueuePlist],
            dispatchQueueLabel: "com.posthog.Queue",
            initialCap: { $0.maxBatchSize },
            initialFlushAt: { $0.flushAt },
            maxQueueSize: { $0.maxQueueSize },
            flushIntervalSeconds: { $0.flushIntervalSeconds },
            rateCapMax: { _ in 0 },
            rateCapWindowSeconds: { _ in 0 },
            encode: { event in toJSONData(event.toJSON(droppingNullProperties: true)) },
            decode: { data in PostHogEvent.fromJSON(data) },
            describe: { event in "event '\(event.event)'" },
            recordId: { event in event.uuid.postHogUuidString },
            maxBatchBytes: captureV1MaxBatchBytes,
            send: { events, completion in
                api.captureV1(events: events, completion: completion)
            },
            isRetriableStatusCode: isCaptureV1RetriableStatusCode
        )
    }

    /// Capture V1 AI endpoint (`/i/v1/ai/events`) for events sent with
    /// `captureAi`. Same retry policy as capture V1.
    /// Batches by bytes as well as count, since AI events can be megabytes.
    static func ai(api: PostHogApi) -> QueueEndpoint<PostHogEvent> {
        let maxEventBytes = api.config.effectiveCaptureAiMaxEventBytes
        // Read once per SDK setup, so this warns once.
        if api.config.captureAiMaxEventBytes > maxEventBytes {
            hedgeLog("Warning: captureAiMaxEventBytes \(api.config.captureAiMaxEventBytes) is over the \(maxEventBytes) byte ceiling, using \(maxEventBytes).")
        }
        return QueueEndpoint<PostHogEvent>(
            storageKey: .aiQueue,
            oldStorageKeys: [],
            dispatchQueueLabel: "com.posthog.AiQueue",
            initialCap: { $0.maxBatchSize },
            initialFlushAt: { $0.flushAt },
            maxQueueSize: { $0.effectiveCaptureAiMaxQueueSize },
            flushIntervalSeconds: { $0.flushIntervalSeconds },
            rateCapMax: { _ in 0 },
            rateCapWindowSeconds: { _ in 0 },
            encode: { event in toJSONData(event.toJSON(droppingNullProperties: true)) },
            decode: { data in PostHogEvent.fromJSON(data) },
            describe: { event in "AI event '\(event.event)'" },
            recordId: { event in event.uuid.postHogUuidString },
            maxBatchBytes: captureV1MaxBatchBytes,
            maxRecordBytes: maxEventBytes,
            maxQueueBytes: aiMaxQueueBytes,
            send: { events, completion in
                api.captureAi(events: events, completion: completion)
            },
            isRetriableStatusCode: isCaptureV1RetriableStatusCode
        )
    }

    /// `/snapshot` endpoint for session-replay snapshots.
    /// Batches by bytes as well as count, since screenshots are large.
    static func snapshot(api: PostHogApi) -> QueueEndpoint<PostHogEvent> {
        QueueEndpoint<PostHogEvent>(
            storageKey: .replayQeueue,
            oldStorageKeys: [.oldReplayQueue],
            dispatchQueueLabel: "com.posthog.ReplayQueue",
            initialCap: { $0.maxBatchSize },
            initialFlushAt: { $0.flushAt },
            maxQueueSize: { $0.maxQueueSize },
            flushIntervalSeconds: { $0.flushIntervalSeconds },
            rateCapMax: { _ in 0 },
            rateCapWindowSeconds: { _ in 0 },
            encode: { event in toJSONData(event.toJSON()) },
            decode: { data in PostHogEvent.fromJSON(data) },
            describe: { _ in "snapshot" },
            canBatchTogether: { first, next in
                // Capture attributes the entire request to the first snapshot.
                first.distinctId == next.distinctId
                    && (first.properties["$session_id"] as? String) == (next.properties["$session_id"] as? String)
            },
            // No `maxRecordBytes`: a snapshot over the limit is still sent, alone.
            maxBatchBytes: snapshotMaxBatchBytes,
            send: { events, completion in
                api.snapshot(events: events, completion: completion)
            },
            isRetriableStatusCode: isSnapshotRetriableStatusCode
        )
    }
}

extension QueueEndpoint where Record == PostHogLogRecord {
    /// `/i/v1/logs` OTLP/JSON endpoint. Retries `408`, `429`, and all 5xx;
    /// 3xx redirects are not retriable.
    ///
    /// `resourceAttributes` is taken by value — the caller snapshots
    /// `config.logs` once at SDK setup and passes the merged dict here, so
    /// post-setup mutations of `config.logs.resourceAttributes` are not
    /// honored (matches the doc contract on `PostHogLogsConfig`).
    static func logs(
        api: PostHogApi,
        resourceAttributes: [String: Any]
    ) -> QueueEndpoint<PostHogLogRecord> {
        // Snapshot the SDK version once so it can't disagree with the
        // `telemetry.sdk.version` we baked into `resourceAttributes`.
        let scopeVersion = postHogVersion
        return QueueEndpoint<PostHogLogRecord>(
            storageKey: .logsQueue,
            oldStorageKeys: [],
            dispatchQueueLabel: "com.posthog.LogsQueue",
            initialCap: { $0.logs.maxBatchSize },
            initialFlushAt: { $0.logs.flushAt },
            maxQueueSize: { $0.logs.maxBufferSize },
            flushIntervalSeconds: { $0.logs.flushIntervalSeconds },
            // Clamp to 0; a negative window would make `elapsed >= window`
            // trivially true and reset the counter on every call.
            rateCapMax: { max(0, $0.logs.rateCapMaxLogs) },
            rateCapWindowSeconds: { max(0, $0.logs.rateCapWindowSeconds) },
            encode: { record in toJSONData(record.toStorageJSON()) },
            decode: { data in
                guard let json = fromJSONData(data) else { return nil }
                return PostHogLogRecord.fromStorageJSON(json)
            },
            describe: { _ in "log" },
            send: { records, completion in
                let payload = PostHogLogsOTLP.buildPayload(
                    records: records,
                    resourceAttributes: resourceAttributes,
                    scopeVersion: scopeVersion
                )
                api.logs(payload: payload, completion: completion)
            },
            isRetriableStatusCode: { code in
                code == 408 || code == 429 || (500 ... 599).contains(code)
            },
            maxRetryAfterSeconds: logsMaxRetryAfterSeconds
        )
    }
}

extension PostHogConfig {
    /// `captureAiMaxQueueSize`, or its default when it isn't positive.
    var effectiveCaptureAiMaxQueueSize: Int {
        captureAiMaxQueueSize > 0 ? captureAiMaxQueueSize : Defaults.captureAiMaxQueueSize
    }

    /// `captureAiTimeout`, or its default when it isn't positive.
    var effectiveCaptureAiTimeout: TimeInterval {
        captureAiTimeout > 0 ? captureAiTimeout : Defaults.captureAiTimeout
    }

    /// `captureAiMaxEventBytes`, capped at its default, or the default when it isn't positive.
    var effectiveCaptureAiMaxEventBytes: Int {
        let limit = Defaults.captureAiMaxEventBytes
        return captureAiMaxEventBytes > 0 ? min(captureAiMaxEventBytes, limit) : limit
    }
}
