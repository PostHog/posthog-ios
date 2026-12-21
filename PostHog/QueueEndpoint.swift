//
//  QueueEndpoint.swift
//  PostHog
//

import Foundation

/// Per-wire spec consumed by the generic `PostHogQueue<Record>`.
///
/// Encapsulates everything that differs between the events `/i/v1/analytics/events`, replay
/// `/snapshot`, and logs `/i/v1/logs` endpoints — disk codec, payload assembly,
/// retriable status set — so the queue itself stays record-type-agnostic.
/// Implemented as a struct of closures rather than a protocol with
/// `associatedtype` to avoid existential / `Self`-requirement friction at SDK
/// construction sites and to keep factory methods composable.
///
/// Adaptive batch-cap policy is uniform across all three endpoints (halve on
/// 413, stay put otherwise), so `PostHogQueue.handleResult` hardcodes it
/// rather than parameterising.
struct QueueEndpoint<Record> {
    // MARK: Storage / threading

    let storageKey: PostHogStorage.StorageKey
    let oldStorageKeys: [PostHogStorage.StorageKey]
    let dispatchQueueLabel: String

    // MARK: Per-config runtime knobs

    /// Reads the initial cap from `PostHogConfig`. Events: `maxBatchSize`.
    /// Logs: `logs.maxBatchSize`.
    let initialCap: (PostHogConfig) -> Int
    /// Reads the initial flush threshold. Events: `flushAt`. Logs: same as cap
    /// since the logs queue uses the cap as its single threshold.
    let initialFlushAt: (PostHogConfig) -> Int
    /// FIFO eviction limit on `add()`. Events: `maxQueueSize`. Logs:
    /// `logs.maxBufferSize`.
    let maxQueueSize: (PostHogConfig) -> Int
    /// Periodic flush interval for the queue's timer.
    let flushIntervalSeconds: (PostHogConfig) -> TimeInterval

    // MARK: Rate cap

    /// Records accepted per `rateCapWindowSeconds` before `add(_:)` starts
    /// dropping. Return `0` to disable the cap entirely; events and replay
    /// disable it, logs reads `config.logs.rateCapMaxLogs`.
    let rateCapMax: (PostHogConfig) -> Int
    /// Tumbling-window length used by the rate cap. Ignored when
    /// `rateCapMax` is `0`.
    let rateCapWindowSeconds: (PostHogConfig) -> TimeInterval

    // MARK: Codec

    /// Serialize a record for disk persistence. Returns `nil` if the record
    /// can't be encoded (e.g. NaN attributes); the queue drops it at `add()`.
    let encode: (Record) -> Data?
    /// Deserialize a record from disk. Returns `nil` for unreadable items;
    /// the queue skips them.
    let decode: (Data) -> Record?
    /// Short label for this record used in queue debug logs. Events return
    /// the event name; snapshots / logs return a generic label.
    let describe: (Record) -> String
    /// Stable ID that a response can use to name a record, so a partial
    /// result can keep just that record queued. Events: the event UUID.
    var recordId: ((Record) -> String)?

    /// Whether a later record can share a request with the first record.
    /// When set, the queue sends only a compatible FIFO prefix.
    var canBatchTogether: ((Record, Record) -> Bool)?

    /// Soft byte limit for one request, measured on the encoded records. A
    /// record that doesn't fit starts the next request; a record larger than
    /// the limit goes alone. `nil` batches by count only.
    var maxBatchBytes: Int?

    /// Largest encoded record the queue keeps, read each time it's checked so a limit learned
    /// later applies to queued records too. A larger record loses its content through
    /// `removeContent` when that makes it fit; otherwise it's dropped with a size log. `nil`
    /// accepts any size.
    var maxRecordBytes: (() -> Int)?

    /// The record without its content, or `nil` when it has none to remove.
    var removeContent: ((Record) -> Record?)?

    /// Told the IDs of records a response asked to send again that the queue drops instead, such as a
    /// record whose copy without its content couldn't be stored, so the next attempt counts only the records it sends.
    var dropFromNextAttempt: ((Set<String>) -> Void)?

    /// FIFO limit on the total size of queued records on disk, on top of
    /// `maxQueueSize`. `nil` limits by count only.
    var maxQueueBytes: Int?

    // MARK: Send

    /// Build the wire payload from a list of records and POST it. The queue
    /// passes its `handleResult` continuation as `completion`.
    let send: ([Record], @escaping (PostHogUploadInfo) -> Void) -> Void

    // MARK: Retry policy

    /// Returns `true` if the given HTTP status code should trigger an
    /// exponential-backoff retry of the same batch. Each endpoint owns its
    /// retry policy — the queue handles `-1` (network error) separately,
    /// since that case is universal.
    let isRetriableStatusCode: (Int) -> Bool
    /// Upper bound applied to a parsed `Retry-After` header before it floors
    /// the jittered backoff: the wait is `max(backoff, min(retryAfter, maximum))`.
    /// The queue never lets `maximum` exceed `maxRetryDelay`; `nil` means that
    /// ceiling alone applies. Events and replay keep `nil`, logs sets
    /// `logsMaxRetryAfterSeconds`.
    var maxRetryAfterSeconds: TimeInterval?
}
