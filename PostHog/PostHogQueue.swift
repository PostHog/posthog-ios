//
//  PostHogQueue.swift
//  PostHog
//
//  Created by Ben White on 06.02.23.
//

import Foundation

private func clamped(_ value: Int) -> Int {
    max(1, value)
}

/// Largest fraction a retry wait moves either way, so devices refused together
/// don't all come back at the same moment. Matches the capture V1 server SDKs
/// (a factor drawn from `[0.75, 1.25)`).
let retryJitter = 0.25

/// Number of consecutive failures after which the exponential backoff reaches
/// `maxRetryDelay`. The retry counter stops there; it only ramps the delay.
let maxRetryBackoffStep = 1 + Int(ceil(log2(maxRetryDelay / retryDelay)))

/// Wait before the queue sends again after its `attempt`-th consecutive failure.
///
/// The delay doubles from `retryDelay` and is capped at `maxRetryDelay`, then
/// scaled by a jitter factor in `[1 - retryJitter, 1 + retryJitter)` and capped
/// again. A server `Retry-After`, clamped to `retryAfterCap`, is a floor applied
/// after jitter, so jitter never retries earlier than the server asked.
///
/// - Parameter jitterUnit: A uniform value in `[0, 1)`. A value outside that
///   range (e.g. no randomness available) falls back to the unjittered delay.
func queueRetryDelay(attempt: Int,
                     jitterUnit: Double,
                     retryAfter: TimeInterval?,
                     retryAfterCap: TimeInterval) -> TimeInterval
{
    let step = min(max(attempt, 1), maxRetryBackoffStep)
    let computed = min(retryDelay * pow(2, Double(step - 1)), maxRetryDelay)
    let factor = (0 ..< 1).contains(jitterUnit) ? 1 - retryJitter + 2 * retryJitter * jitterUnit : 1
    let jittered = min(computed * factor, maxRetryDelay)
    let retryAfterFloor = min(max(retryAfter ?? 0, 0), retryAfterCap)
    return max(jittered, retryAfterFloor)
}

/// Adaptive limits stored privately on the queue rather than mutating
/// `config.maxBatchSize` / `config.flushAt` so user-supplied config fields
/// aren't silently changed. Both `cap` and `flushAt` are halved together on
/// HTTP 413.
private struct BatchLimits {
    var cap: Int
    var flushAt: Int

    static func initial(cap: Int, flushAt: Int) -> BatchLimits {
        BatchLimits(cap: clamped(cap), flushAt: clamped(flushAt))
    }

    /// Halves both `cap` and `flushAt`, returning the new cap. The cap is
    /// bounded by the actual batch size that triggered the halving — partial
    /// batches (queue depth below cap) shouldn't waste a halving step since
    /// the server only saw `actualBatchSize` records anyway. `flushAt` is
    /// clamped to the new `cap` so we never buffer more events than a single
    /// batch can drain.
    @discardableResult
    mutating func halve(actualBatchSize: Int) -> Int {
        cap = clamped(min(cap, actualBatchSize) / 2)
        flushAt = clamped(min(flushAt / 2, cap))
        return cap
    }
}

/**
 # Queue

 The queue uses File persistence. This allows us to
 1. Only send events when we have a network connection
 2. Ensure that we can survive app closing or offline situations
 3. Not hold too much in memory

 Generic over `Record` so the same infrastructure can ship analytics events,
 replay snapshots, and OTLP log records — see `QueueEndpoint<Record>` for the
 per-wire codec, send, and retry/cap policy that varies between them.
 */

class PostHogQueue<Record> {
    private let config: PostHogConfig
    private let endpoint: QueueEndpoint<Record>
    private let configuredMaxQueueSize: Int
    private let timerInterval: TimeInterval
    /// Source of the backoff jitter: a uniform value in `[0, 1)`.
    private let jitterUnit: () -> Double

    /// Guards `paused`, `pausedUntil`, and `retryCount`. These are touched from
    /// the URLSession completion queue (handleResult), the timer's main-thread
    /// callback (canFlush), and the reachability callbacks (onReachable /
    /// onUnreachable) — all without coordination — so a single state lock keeps
    /// the trio consistent against ThreadSanitizer.
    private let stateLock = NSLock()
    private var paused: Bool = false
    private var pausedUntil: Date?
    private var retryCount: Int = 0
    #if !os(watchOS)
        private let reachability: Reachability?
        private var reachableToken: RegistrationToken?
        private var unreachableToken: RegistrationToken?
    #endif

    private var isFlushing = false
    private let isFlushingLock = NSLock()
    /// Entries of the last request that failed or came back with records to retry.
    /// The next flush resends exactly these, so the request keeps its ID and
    /// counts the attempt. In memory only. Guarded by `isFlushingLock`.
    private var retryEntryIds: [String] = []
    /// Run with whether it sent everything it took when the flush in flight ends.
    /// Guarded by `isFlushingLock`.
    private var flushEndWaiters: [(Bool) -> Void] = []
    /// Guards `timer` and `stopped`. The flag is set by `stop()` so a `start()`
    /// whose main-thread block hasn't fired yet can short-circuit instead of
    /// scheduling a timer that escapes invalidation.
    private let timerLock = NSLock()
    private var timer: Timer?
    private var stopped: Bool = false
    private let dispatchQueue: DispatchQueue

    private var batchLimits: BatchLimits
    private let batchLimitsLock = NSLock()

    /// Records accepted per `rateCapWindowSeconds`. `0` disables the cap and
    /// is the default for endpoints that don't opt in.
    private let rateCapMax: Int
    private let rateCapWindowSeconds: TimeInterval

    /// Guards the tumbling-window state below. Separate from `stateLock` so a
    /// hot-path `add(_:)` doesn't contend with reachability / retry traffic.
    private let rateCapLock = NSLock()
    private var rateCapWindowStart: Date?
    private var rateCapCount: Int = 0
    /// Flips to `true` the first time we drop a record in the current window;
    /// reset when the window rolls. Used to emit one warning per window
    /// instead of one per dropped record.
    private var rateCapDropWarned = false

    var depth: Int {
        fileQueue.depth
    }

    /// The depth once the queue has reached its flush threshold, else nil: below it the queue is
    /// ordinary batching, not a backlog worth reporting.
    var backedUpDepth: Int? {
        let threshold = batchLimitsLock.withLock { batchLimits.flushAt }
        let depth = fileQueue.depth
        return depth > 0 && depth >= threshold ? depth : nil
    }

    let fileQueue: PostHogFileBackedQueue

    #if !os(watchOS)
        init(_ config: PostHogConfig, _ storage: PostHogStorage, _ endpoint: QueueEndpoint<Record>, _ reachability: Reachability?,
             jitterUnit: @escaping () -> Double = { Double.random(in: 0 ..< 1) })
        {
            self.config = config
            self.endpoint = endpoint
            self.reachability = reachability
            self.jitterUnit = jitterUnit
            configuredMaxQueueSize = endpoint.maxQueueSize(config)
            timerInterval = endpoint.flushIntervalSeconds(config)
            batchLimits = .initial(cap: endpoint.initialCap(config), flushAt: endpoint.initialFlushAt(config))
            rateCapMax = endpoint.rateCapMax(config)
            rateCapWindowSeconds = endpoint.rateCapWindowSeconds(config)
            fileQueue = PostHogFileBackedQueue(
                queue: storage.url(forKey: endpoint.storageKey),
                oldQueues: endpoint.oldStorageKeys.map { storage.url(forKey: $0) },
                maxSize: configuredMaxQueueSize,
                maxBytes: endpoint.maxQueueBytes,
                // `flushIfOverThreshold` reads `byteCount` for the batch byte threshold.
                trackBytes: endpoint.maxBatchBytes != nil
            )
            dispatchQueue = DispatchQueue(label: endpoint.dispatchQueueLabel, target: .global(qos: .utility))
        }
    #else
        init(_ config: PostHogConfig, _ storage: PostHogStorage, _ endpoint: QueueEndpoint<Record>,
             jitterUnit: @escaping () -> Double = { Double.random(in: 0 ..< 1) })
        {
            self.config = config
            self.endpoint = endpoint
            self.jitterUnit = jitterUnit
            configuredMaxQueueSize = endpoint.maxQueueSize(config)
            timerInterval = endpoint.flushIntervalSeconds(config)
            batchLimits = .initial(cap: endpoint.initialCap(config), flushAt: endpoint.initialFlushAt(config))
            rateCapMax = endpoint.rateCapMax(config)
            rateCapWindowSeconds = endpoint.rateCapWindowSeconds(config)
            fileQueue = PostHogFileBackedQueue(
                queue: storage.url(forKey: endpoint.storageKey),
                oldQueues: endpoint.oldStorageKeys.map { storage.url(forKey: $0) },
                maxSize: configuredMaxQueueSize,
                maxBytes: endpoint.maxQueueBytes,
                // `flushIfOverThreshold` reads `byteCount` for the batch byte threshold.
                trackBytes: endpoint.maxBatchBytes != nil
            )
            dispatchQueue = DispatchQueue(label: endpoint.dispatchQueueLabel, target: .global(qos: .utility))
        }
    #endif

    private func sendBatch(_ payload: PostHogConsumerPayload<Record>) {
        hedgeLog("Sending batch of \(payload.records.count) records to PostHog")
        endpoint.send(payload.records) { [weak self] result in
            self?.handleResult(result, payload)
        }
    }

    private func handleResult(_ result: PostHogUploadInfo, _ payload: PostHogConsumerPayload<Record>) {
        // A missing response means no terminal delivery outcome is known, so
        // the exact durable entries must remain eligible for a later flush.
        let statusCode = result.statusCode ?? -1
        let isRetriable = statusCode == -1 || endpoint.isRetriableStatusCode(statusCode)

        if isRetriable {
            pauseForBackoff(retryAfter: result.retryAfter)
            payload.completeRetrying()
            return
        }

        // A record the server refused for its size goes again once without its content, so its
        // metadata survives. The send reports only records whose copy without content fits.
        if let refused = result.sizeRefusedRecordIds, !refused.isEmpty {
            let rewritten = recordsWithoutContent(refused, in: payload)
            if !rewritten.isEmpty {
                resend(rewritten, result, payload)
                return
            }
        }

        // A multi-record 413 is resolved by progressively shrinking the batch.
        // Once a singleton still receives 413, only that poison entry is
        // acknowledged for removal. Neither path clears unrelated records.
        if statusCode == 413 {
            let canHalve = batchLimitsLock.withLock { batchLimits.cap > 1 && payload.records.count > 1 }

            if canHalve {
                let actualBatchSize = payload.records.count
                let halvedCap = batchLimitsLock.withLock {
                    batchLimits.halve(actualBatchSize: actualBatchSize)
                }
                hedgeLog("Queue: HTTP 413, halved batch cap to \(halvedCap)")
                payload.completion(false)
                return
            }

            hedgeLog("Queue: dropping singleton batch after HTTP 413")
            resetRetryState()
            payload.completion(true)
            return
        }

        // A 2xx that asks to retry some records (capture V1) removes the rest
        // and backs off before resending the kept ones.
        if let retryRecordIds = result.retryRecordIds, !retryRecordIds.isEmpty {
            pauseForBackoff(retryAfter: result.retryAfter)
            payload.completeKeeping(retryRecordIds, [:])
            return
        }

        // 2xx success or a terminal response removes the exact snapshotted
        // entries. The adaptive cap stays where it is.
        resetRetryState()
        payload.completion(true)
    }

    /// The encoded form of each refused record without its content, by record ID.
    private func recordsWithoutContent(_ refused: Set<String>, in payload: PostHogConsumerPayload<Record>) -> [String: Data] {
        var rewritten: [String: Data] = [:]
        for record in payload.records {
            guard let id = endpoint.recordId?(record), refused.contains(id), rewritten[id] == nil,
                  let smaller = endpoint.removeContent?(record), let data = endpoint.encode(smaller)
            else { continue }
            rewritten[id] = data
        }
        return rewritten
    }

    /// Keeps `rewritten` together with any records the server asked to retry, so they go as the next
    /// attempt of the same request. Only a retry delays it; otherwise the flush sends them right away.
    private func resend(_ rewritten: [String: Data], _ result: PostHogUploadInfo, _ payload: PostHogConsumerPayload<Record>) {
        let retryIds = result.retryRecordIds ?? []
        if retryIds.isEmpty {
            resetRetryState()
            payload.resendKeeping(Set(rewritten.keys), rewritten)
        } else {
            pauseForBackoff(retryAfter: result.retryAfter)
            payload.completeKeeping(retryIds.union(rewritten.keys), rewritten)
        }
    }

    private func pauseForBackoff(retryAfter: TimeInterval?) {
        let newCount = nextRetryCount()
        // A server's Retry-After can't hold the queue longer than the backoff ceiling
        // or the endpoint's documented maximum, whichever is lower.
        let retryAfterCap = min(maxRetryDelay, endpoint.maxRetryAfterSeconds ?? maxRetryDelay)
        let delay = queueRetryDelay(attempt: newCount, jitterUnit: jitterUnit(),
                                    retryAfter: retryAfter, retryAfterCap: retryAfterCap)
        pauseFor(seconds: delay)
        hedgeLog("Pausing queue consumption for \(delay) seconds due to \(newCount) API failure(s).")
    }

    private func nextRetryCount() -> Int {
        stateLock.withLock {
            if retryCount < maxRetryBackoffStep {
                retryCount += 1
            }
            return retryCount
        }
    }

    private func resetRetryState() {
        stateLock.withLock {
            retryCount = 0
            pausedUntil = nil
        }
    }

    func start(disableReachabilityForTesting: Bool,
               disableQueueTimerForTesting: Bool)
    {
        if !disableReachabilityForTesting {
            #if !os(watchOS)
                // Subscribe via the multicast so events, replay, and logs queues
                // can all receive notifications without overwriting each other.
                reachableToken = reachability?.onReachable.subscribe { [weak self] reachability in
                    guard let self else { return }
                    if self.updatePauseState(for: reachability) {
                        self.flush()
                    }
                }

                unreachableToken = reachability?.onUnreachable.subscribe { [weak self] _ in
                    guard let self else { return }
                    self.stateLock.withLock {
                        hedgeLog("Queue is paused because network is unreachable")
                        self.paused = true
                    }
                }

                if let reachability {
                    // A shared notifier may already be running, so late queue
                    // subscribers must synchronously adopt its current state
                    // rather than waiting for a transition that may never come.
                    _ = updatePauseState(for: reachability)
                }

                reachability?.startNotifier()
            #endif
        }

        if !disableQueueTimerForTesting {
            // Schedule on the main runloop so the Timer fires in a default
            // mode. The lock is re-acquired *inside* the dispatched block so a
            // concurrent `stop()` (which sets `stopped = true`) can short-
            // circuit and prevent a leaked timer.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.timerLock.withLock {
                    guard !self.stopped else { return }
                    self.timer = Timer.scheduledTimer(withTimeInterval: self.timerInterval, repeats: true, block: { [weak self] _ in
                        self?.timerFired()
                    })
                }
            }
        }
    }

    private func timerFired() {
        flush()
    }

    /// Internal, used for testing
    func clear() {
        fileQueue.clear()
        rateCapLock.withLock {
            rateCapWindowStart = nil
            rateCapCount = 0
            rateCapDropWarned = false
        }
    }

    func stop() {
        // Snapshot the timer under the lock, then invalidate on the main
        // thread (Timer requires invalidation on the runloop it was scheduled
        // on). Setting `stopped = true` blocks any in-flight `start()` whose
        // main-thread block has not yet fired from creating a new timer.
        let timerToInvalidate: Timer? = timerLock.withLock {
            stopped = true
            let snapshot = timer
            timer = nil
            return snapshot
        }
        if let timerToInvalidate {
            if Thread.isMainThread {
                timerToInvalidate.invalidate()
            } else {
                DispatchQueue.main.async {
                    timerToInvalidate.invalidate()
                }
            }
        }

        #if !os(watchOS)
            // Releases the multicast tokens; new subscriber callbacks won't be
            // dispatched after this. Callbacks already past the multicast
            // snapshot can still complete — the `[weak self]` capture on each
            // subscription neutralises them once the queue is also nilled.
            reachableToken = nil
            unreachableToken = nil
        #endif
    }

    func flush() {
        flush(fatal: false, onFinish: nil)
    }

    /// `fatal` sends despite a retry backoff and drops the request waiting to be retried, so the
    /// request takes a FIFO window that can include a just-added fatal record. `onFinish` runs once,
    /// when the flush ends or doesn't start, with whether it sent everything it took.
    private func flush(fatal: Bool, onFinish: ((Bool) -> Void)?) {
        if !canFlush(ignoringBackoff: fatal) {
            onFinish?(false)
            return
        }

        let cap = batchLimitsLock.withLock { batchLimits.cap }
        take(cap, fatal: fatal, onFinish: onFinish) { payload in
            if !payload.records.isEmpty {
                self.sendBatch(payload)
            } else {
                // there's nothing to be sent
                payload.completion(true)
            }
        }
    }

    func flushIfOverThreshold() {
        if isOverThreshold() {
            flush()
        }
    }

    /// Flushes like `flushIfOverThreshold()` for a process that is about to exit, and blocks the
    /// caller until the records queued before the call are sent or `timeout` passes. Matches
    /// posthog-android, whose queue sends a fatal `$exception` synchronously: the record leaves the
    /// disk queue before the exit, so the next launch doesn't send it again. Returns `false` only on
    /// timeout; a failed request ends the wait with `true` and keeps its records queued for a later
    /// flush, which honors the backoff.
    ///
    /// Don't call it on the main thread: the wait lasts as long as the requests.
    @discardableResult
    func flushIfOverThresholdBeforeExit(timeout: TimeInterval) -> Bool {
        let deadline = DispatchTime.now() + timeout
        // Read before the wait: the flush in flight may have emptied the queue but not yet
        // deleted the files, and records added during the wait don't extend it.
        let target = fileQueue.newestId

        // Exiting before a flush in flight is acknowledged would resend its records on the next
        // launch, even below `flushAt`. Its window may exclude `target`, so it doesn't end the wait.
        let flushWasInFlight: Bool
        switch waitForFlushInFlight(until: deadline) {
        case .timedOut: return false
        case .ended(succeeded: false): return true
        case .ended(succeeded: true): flushWasInFlight = true
        case .none: flushWasInFlight = false
        }
        guard let target, flushWasInFlight || isOverThreshold() else { return true }

        // One request can stop short of `target`: another flush may own the claim, or the backlog
        // exceeds the batch cap. Send until `target` leaves the queue.
        while fileQueue.contains(target) {
            let oldest = fileQueue.oldestId
            guard let succeeded = flushAndWait(until: deadline) else { return false }
            // An unchanged oldest record means nothing was sent, e.g. the queue couldn't be read.
            if !succeeded || fileQueue.oldestId == oldest { return true }
        }
        return true
    }

    private enum FlushInFlightWait { case none, ended(succeeded: Bool), timedOut }

    /// Checked on `dispatchQueue`, so a flush dispatched before the call counts as in flight.
    private func waitForFlushInFlight(until deadline: DispatchTime) -> FlushInFlightWait {
        let result = FlushResult()
        dispatchQueue.async { [weak self] in
            guard let self else { return result.finish(nil) }
            let inFlight: Bool = self.isFlushingLock.withLock {
                if self.isFlushing { self.flushEndWaiters.append { result.finish($0) } }
                return self.isFlushing
            }
            if !inFlight { result.finish(nil) }
        }
        guard result.wait(until: deadline) else { return .timedOut }
        return result.succeeded.map { .ended(succeeded: $0) } ?? .none
    }

    /// Returns whether the fatal flush sent everything it took, or `nil` on timeout.
    private func flushAndWait(until deadline: DispatchTime) -> Bool? {
        let result = FlushResult()
        flush(fatal: true, onFinish: { result.finish($0) })
        guard result.wait(until: deadline) else { return nil }
        return result.succeeded
    }

    private func isOverThreshold() -> Bool {
        let threshold = batchLimitsLock.withLock { batchLimits.flushAt }
        // A full byte-sized batch also flushes, so large records go out before
        // the queue's byte cap starts evicting them.
        let overByteThreshold = endpoint.maxBatchBytes.map { fileQueue.byteCount >= $0 } == true
        return fileQueue.depth >= threshold || overByteThreshold
    }

    /// Enqueues a record on the caller's thread. Encoding plus the
    /// `fileQueue.add` disk write are synchronous — sized in microseconds for
    /// a healthy filesystem but technically blocking. We keep it sync to
    /// preserve crash durability: a process kill between `add()` returning and
    /// a deferred write would lose the record. Callers on hot paths (main
    /// thread, frame loops) should be aware.
    ///
    /// Rate cap drops happen *before* the FIFO eviction check so a new record
    /// over the cap doesn't displace an older queued one — the rate cap is a
    /// caller-side throttle, not a buffer policy.
    @discardableResult
    func add(_ record: Record) -> Bool {
        if !consumeRateCap() {
            noteRateCapDropped()
            return false
        }

        guard let encoded = endpoint.encode(record) else {
            hedgeLog("Tried to queue unserialisable record")
            return false
        }
        guard let data = fittingLimit(record, encoded: encoded)?.data else { return false }

        let result = fileQueue.add(data, maxSize: configuredMaxQueueSize)
        guard result.success else { return false }
        if !result.evicted.isEmpty {
            hedgeLog("Queue is full, dropped \(result.evicted.count) oldest record(s)")
        }
        flushIfOverThreshold()
        return true
    }

    /// The record and its encoding as they fit the endpoint's current size limit: unchanged when they fit,
    /// without the record's content when that makes them fit, else `nil` after logging the drop.
    private func fittingLimit(_ record: Record, encoded: Data) -> (record: Record, data: Data)? {
        guard let limit = endpoint.maxRecordBytes?(), encoded.count > limit else { return (record, encoded) }
        if let smaller = endpoint.removeContent?(record), let data = endpoint.encode(smaller), data.count <= limit {
            hedgeLog("Removed the content of \(endpoint.describe(record)) of \(encoded.count) bytes, over the \(limit) byte limit.")
            return (smaller, data)
        }
        // Name and size only: AI properties can hold prompts and media.
        hedgeLog("Dropping \(endpoint.describe(record)) of \(encoded.count) bytes, over the \(limit) byte limit.")
        return nil
    }

    /// Returns `true` if the record can be enqueued, `false` if the per-window
    /// cap has been reached. Re-anchors the window on negative elapsed so
    /// wall-clock jumps don't strand the counter.
    private func consumeRateCap() -> Bool {
        if rateCapMax <= 0 {
            return true
        }
        return rateCapLock.withLock {
            rollRateCapWindowIfNeeded()
            if rateCapCount >= rateCapMax {
                return false
            }
            rateCapCount += 1
            return true
        }
    }

    /// Caller must hold `rateCapLock`.
    private func rollRateCapWindowIfNeeded() {
        let current = now()
        guard let start = rateCapWindowStart else {
            rateCapWindowStart = current
            rateCapCount = 0
            rateCapDropWarned = false
            return
        }
        let elapsed = current.timeIntervalSince(start)
        if elapsed < 0 || elapsed >= rateCapWindowSeconds {
            rateCapWindowStart = current
            rateCapCount = 0
            rateCapDropWarned = false
        }
    }

    /// Logs the first rate-cap drop in each window and silences subsequent
    /// ones, to avoid spamming console at high record rates.
    private func noteRateCapDropped() {
        rateCapLock.withLock {
            guard !rateCapDropWarned else { return }
            rateCapDropWarned = true
            hedgeLog("Queue rate cap exceeded (\(rateCapMax) per \(rateCapWindowSeconds)s), dropping records this window")
        }
    }

    private func take(_ count: Int, fatal: Bool, onFinish: ((Bool) -> Void)?,
                      completion: @escaping (PostHogConsumerPayload<Record>) -> Void)
    {
        dispatchQueue.async { [weak self] in
            guard let self else {
                onFinish?(false)
                return
            }

            // Re-check pause state on the dispatch queue: the synchronous
            // `canFlush()` snapshot can lie if reachability flipped or
            // `pausedUntil` was set between the caller's check and now.
            if self.pauseReason(ignoringBackoff: fatal) != nil {
                onFinish?(false)
                return
            }

            // Atomically test-and-set the flushing flag. `withLock` returns
            // the closure value, so a `false` here means another flush is
            // already in flight and we bail out of the function — not just
            // the closure. `onFinish` then runs when the flush in flight ends.
            let acquired: Bool = self.isFlushingLock.withLock {
                if let onFinish { self.flushEndWaiters.append(onFinish) }
                if self.isFlushing { return false }
                self.isFlushing = true
                return true
            }
            if !acquired {
                hedgeLog("Already flushing")
                return
            }

            // A request to retry goes again on its own first. If any of its entries
            // was dropped since (queue full, cleared), the request starts over.
            let retryIds = self.isFlushingLock.withLock { self.retryEntryIds }
            if !retryIds.isEmpty {
                if !fatal, let retry = self.fileQueue.peekEntries(ids: retryIds) {
                    self.consume(retry, from: 0, window: nil, fatal: fatal, completion: completion)
                    return
                }
                self.isFlushingLock.withLock { self.retryEntryIds = [] }
            }

            // Bound this flush to its original FIFO window, including across
            // replay boundaries. Concurrent appends belong to a later flush.
            let window = self.fileQueue.peekIds(count)
            self.consume(self.readWindow(window), from: 0, window: window, fatal: fatal, completion: completion)
        }
    }

    /// Reads the window's entries that are still queued. A byte-limited endpoint reads
    /// about one batch, not the whole window, so large records aren't all held in memory.
    private func readWindow(_ window: [String]) -> [PostHogFileBackedQueue.Entry] {
        fileQueue.peekEntries(window.count, maxBytes: endpoint.maxBatchBytes, among: Set(window))
    }

    /// Called on `dispatchQueue`, with the flush claimed for the entire window. `window` is the
    /// flush's FIFO window, read again after `entries` are sent; `nil` sends only `entries`.
    private func consume(_ entries: [PostHogFileBackedQueue.Entry], from start: Int,
                         window: [String]?, continuing: Bool = false,
                         fatal: Bool,
                         completion: @escaping (PostHogConsumerPayload<Record>) -> Void)
    {
        // `stop()` allows the already in-flight request to finish, but a
        // completed prefix must not start another upload after SDK shutdown.
        let stoppedBetweenPrefixes = (start > 0 || continuing) && timerLock.withLock { stopped }
        guard !stoppedBetweenPrefixes, pauseReason(ignoringBackoff: fatal) == nil else {
            endFlush(retryIds: nil, succeeded: false)
            return
        }

        var processing: [Record] = []
        var selectedIds: [String] = []
        var droppedIds: [String] = []
        // Entry ID -> `endpoint.recordId`, for removing all but retried records.
        var recordIds: [String: String] = [:]
        var droppedRecordIds: [String: String] = [:]
        var batchBytes = 0
        var next = start
        while next < entries.count {
            let entry = entries[next]
            if let decoded = endpoint.decode(entry.data) {
                // A limit learned since the record was queued applies now: its stored copy shrinks,
                // or it's removed right away when it can't fit, so a retried batch doesn't read it again.
                guard let (record, data) = fittingLimit(decoded, encoded: entry.data) else {
                    droppedIds.append(entry.id)
                    droppedRecordIds[entry.id] = endpoint.recordId?(decoded)
                    next += 1
                    continue
                }
                let entrySize = data.count
                if entrySize != entry.data.count {
                    fileQueue.replace(id: entry.id, with: data)
                }
                if let first = processing.first,
                   let canBatchTogether = endpoint.canBatchTogether,
                   !canBatchTogether(first, record)
                {
                    break
                }
                if !processing.isEmpty, let maxBatchBytes = endpoint.maxBatchBytes,
                   batchBytes + entrySize > maxBatchBytes
                {
                    break
                }
                batchBytes += entrySize
                processing.append(record)
                recordIds[entry.id] = endpoint.recordId?(record)
            }
            selectedIds.append(entry.id)
            next += 1
        }
        let nextIndex = next
        if !droppedIds.isEmpty {
            fileQueue.remove(ids: droppedIds)
            // A dropped record's duplicate in this batch is still sent, so it stays in the next attempt.
            dropFromNextAttempt(Set(droppedRecordIds.values).subtracting(recordIds.values))
        }

        let finishFlush: (_ retryIds: [String], _ succeeded: Bool) -> Void = { [weak self] retryIds, succeeded in
            self?.endFlush(retryIds: retryIds, succeeded: succeeded)
        }

        completion(PostHogConsumerPayload(records: processing, completion: { [weak self] success in
            guard let self else { return }
            if success, !selectedIds.isEmpty || !droppedIds.isEmpty {
                if !selectedIds.isEmpty {
                    self.fileQueue.remove(ids: selectedIds)
                    hedgeLog("Completed!")
                }
                self.dispatchQueue.async { [weak self] in
                    self?.consumeNext(entries, from: nextIndex, window: window, fatal: fatal, completion: completion)
                }
            } else {
                finishFlush([], success)
            }
        }, completeKeeping: { [weak self] keepRecordIds, rewritten in
            guard let self else { return }
            finishFlush(self.keep(keepRecordIds, rewritten, of: selectedIds, recordIds: recordIds), false)
        }, resendKeeping: { [weak self] keepRecordIds, rewritten in
            guard let self else { return }
            let kept = self.keep(keepRecordIds, rewritten, of: selectedIds, recordIds: recordIds)
            self.dispatchQueue.async { [weak self] in
                self?.sendKept(kept, after: entries, from: nextIndex, window: window, fatal: fatal, completion: completion)
            }
        }, completeRetrying: {
            finishFlush(selectedIds, false)
        }))
    }

    /// Removes the `selectedIds` entries except the first per record ID in `keepRecordIds`, storing the
    /// `rewritten` copy of each kept one, and returns the IDs of the entries kept.
    private func keep(_ keepRecordIds: Set<String>, _ rewritten: [String: Data],
                      of selectedIds: [String], recordIds: [String: String]) -> [String]
    {
        // Keep only the first entry per kept id: later entries with that uuid were
        // reported as duplicates (`duplicates_dropped`), which are terminal.
        var keptRecordIds = Set<String>()
        var delivered = selectedIds.filter { id in
            guard let recordId = recordIds[id], keepRecordIds.contains(recordId) else { return true }
            return !keptRecordIds.insert(recordId).inserted
        }
        var deliveredIds = Set(delivered)
        var unstored = Set<String>()
        for id in selectedIds where !deliveredIds.contains(id) {
            // Sent again unchanged, a record whose stripped copy can't be stored would be refused for
            // its size again, so its refusal stands.
            if let recordId = recordIds[id], let data = rewritten[recordId], !fileQueue.replace(id: id, with: data) {
                delivered.append(id)
                deliveredIds.insert(id)
                unstored.insert(recordId)
            }
        }
        dropFromNextAttempt(unstored)
        if !delivered.isEmpty {
            fileQueue.remove(ids: delivered)
        }
        hedgeLog("Completed \(delivered.count) of \(selectedIds.count) records, keeping the rest for retry.")
        return selectedIds.filter { !deliveredIds.contains($0) }
    }

    private func dropFromNextAttempt(_ recordIds: Set<String>) {
        if !recordIds.isEmpty {
            endpoint.dropFromNextAttempt?(recordIds)
        }
    }

    /// Called on `dispatchQueue`: sends the `kept` entries as the flush's next request, then goes on
    /// with the flush like `consumeNext`.
    private func sendKept(_ kept: [String], after entries: [PostHogFileBackedQueue.Entry], from next: Int,
                          window: [String]?, fatal: Bool,
                          completion: @escaping (PostHogConsumerPayload<Record>) -> Void)
    {
        guard !kept.isEmpty else {
            return consumeNext(entries, from: next, window: window, fatal: fatal, completion: completion)
        }
        // A stopped or paused queue keeps them as the request to retry instead of sending them now.
        guard !timerLock.withLock({ stopped }), pauseReason(ignoringBackoff: fatal) == nil,
              let resent = fileQueue.peekEntries(ids: kept)
        else {
            return endFlush(retryIds: kept, succeeded: false)
        }
        consume(resent, from: 0, window: window, continuing: true, fatal: fatal, completion: completion)
    }

    /// Called on `dispatchQueue` after a request succeeds: sends the rest of `entries`, or reads
    /// the rest of `window`, about one batch at a time.
    private func consumeNext(_ entries: [PostHogFileBackedQueue.Entry], from next: Int,
                             window: [String]?, fatal: Bool,
                             completion: @escaping (PostHogConsumerPayload<Record>) -> Void)
    {
        // A byte-limited read ends past the batch it was sized for, so it reads the window
        // again rather than send what's left of the read on its own.
        if next < entries.count, window == nil || endpoint.maxBatchBytes == nil {
            consume(entries, from: next, window: window, fatal: fatal, completion: completion)
        } else if let window, case let rest = readWindow(window), !rest.isEmpty {
            consume(rest, from: 0, window: window, continuing: true, fatal: fatal, completion: completion)
        } else {
            endFlush(retryIds: [], succeeded: true)
        }
    }

    /// Releases the flush claim and runs the waiters. `retryIds` replaces the request to retry;
    /// `nil` keeps it.
    private func endFlush(retryIds: [String]?, succeeded: Bool) {
        let waiters: [(Bool) -> Void] = isFlushingLock.withLock {
            if let retryIds { retryEntryIds = retryIds }
            isFlushing = false
            defer { flushEndWaiters = [] }
            return flushEndWaiters
        }
        waiters.forEach { $0(succeeded) }
    }

    #if !os(watchOS)
        /// Applies the latest shared reachability snapshot and returns whether
        /// this queue may send under its configured data mode.
        ///
        /// Doesn't wait for the first path. While the connection is unknown, `.any`
        /// stays unpaused (a failed send is kept and retried) and `.wifi` stays paused;
        /// the first path's `onReachable`/`onUnreachable` notification then sets the
        /// real state. Reading inside `stateLock` keeps that notification, if it races
        /// with `start()`, from being overwritten by this stale unknown.
        private func updatePauseState(for reachability: Reachability) -> Bool {
            stateLock.withLock {
                let connection = reachability.connectionIfKnown
                if connection == .unavailable {
                    hedgeLog("Queue is paused because network is unreachable")
                    paused = true
                } else if config.dataMode == .wifi, connection != .wifi {
                    hedgeLog("Queue is paused because its not in WiFi mode")
                    paused = true
                } else {
                    paused = false
                }
                return !paused
            }
        }
    #endif

    private func pauseFor(seconds: TimeInterval) {
        let until = now().addingTimeInterval(seconds)
        stateLock.withLock { pausedUntil = until }
    }

    /// Returns a human-readable pause reason if the queue is currently
    /// paused, or `nil` if it can flush. Used by both the synchronous
    /// pre-check in `flush()` and the re-check inside `take()`.
    /// `ignoringBackoff` keeps only the reachability pause.
    private func pauseReason(ignoringBackoff: Bool = false) -> String? {
        let (isPaused, until) = stateLock.withLock { (paused, pausedUntil) }
        if isPaused { return "paused due to the reachability check" }
        if !ignoringBackoff, let until, until > now() { return "paused until `\(until)`" }
        return nil
    }

    private func canFlush(ignoringBackoff: Bool = false) -> Bool {
        if let reason = pauseReason(ignoringBackoff: ignoringBackoff) {
            hedgeLog("The queue is \(reason)")
            return false
        }
        return true
    }
}

#if TESTING
    extension PostHogQueue {
        var currentBatchCapForTesting: Int {
            batchLimitsLock.withLock { batchLimits.cap }
        }

        var currentFlushAtForTesting: Int {
            batchLimitsLock.withLock { batchLimits.flushAt }
        }

        var currentRetryCountForTesting: Int {
            stateLock.withLock { retryCount }
        }

        var pausedUntilForTesting: Date? {
            stateLock.withLock { pausedUntil }
        }

        var isFlushingForTesting: Bool {
            isFlushingLock.withLock { isFlushing }
        }
    }
#endif

/// The outcome of one flush, handed from the queue's callback to a blocked caller.
private final class FlushResult {
    private let done = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var value: Bool?

    /// `nil` when there was no flush to wait for.
    var succeeded: Bool? {
        lock.withLock { value }
    }

    func finish(_ succeeded: Bool?) {
        lock.withLock { value = succeeded }
        done.signal()
    }

    func wait(until deadline: DispatchTime) -> Bool {
        done.wait(timeout: deadline) == .success
    }
}
