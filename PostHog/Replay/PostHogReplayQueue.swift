import Foundation

/// A replay queue that wraps a `PostHogQueue` (for actual API sends) and a
/// `PostHogReplayBufferQueue` (for buffering snapshots until minimum session
/// duration is met).
///
/// The queue is passive — it delegates all buffering decisions to a
/// `PostHogReplayBufferDelegate`: `add()` routes a snapshot to the buffer when
/// `delegate.shouldBufferSnapshot()` is true, and `flush()` is suppressed while `delegate.isBuffering` is.
class PostHogReplayQueue {
    private let innerQueue: PostHogQueue<PostHogEvent>
    private let bufferQueue: PostHogReplayBufferQueue
    private let bufferIOQueue = DispatchQueue(label: "com.posthog.ReplayBufferIO",
                                              target: .global(qos: .utility))

    private let bufferLock = NSLock()
    private var bufferedMaskingGeneration: Int?
    private var epoch = PostHogReplayQueue.nextEpoch()

    // Shared by every queue, so a replacement queue (after close() and setup()) never repeats an earlier epoch.
    private static let epochLock = NSLock()
    private static var lastEpoch = 0
    private static func nextEpoch() -> Int {
        epochLock.withLock {
            lastEpoch += 1
            return lastEpoch
        }
    }

    // Uninstall clears the delegate on another thread while flushes and adds read it, so it has its own lock;
    // bufferLock can't guard it because the delegate is read while bufferLock is held.
    private let delegateLock = NSLock()
    private weak var _bufferDelegate: PostHogReplayBufferDelegate?
    var bufferDelegate: PostHogReplayBufferDelegate? {
        get { delegateLock.withLock { _bufferDelegate } }
        set {
            delegateLock.withLock { _bufferDelegate = newValue }
            // A generation only means something to the delegate that issued it.
            bufferLock.withLock { bufferedMaskingGeneration = nil }
        }
    }

    #if TESTING
        /// Runs after `add` routes a snapshot to the real queue and before it writes it.
        var onDirectRouteForTesting: (() -> Void)?
    #endif

    /// The time span of buffered snapshots (oldest to newest).
    var bufferDuration: TimeInterval? {
        bufferQueue.bufferDuration
    }

    /// Changes each time the buffer is cleared and differs between queues, so events held elsewhere can tell their
    /// recording window was discarded or belongs to another setup.
    var bufferEpoch: Int {
        bufferLock.withLock { epoch }
    }

    /// Number of events currently in the buffer.
    var bufferDepth: Int {
        bufferQueue.depth
    }

    /// Number of events in the inner (real) replay queue.
    var depth: Int {
        innerQueue.depth
    }

    #if !os(watchOS)
        init(_ config: PostHogConfig,
             _ storage: PostHogStorage,
             _ api: PostHogApi,
             _ reachability: Reachability?)
        {
            innerQueue = PostHogQueue(config, storage, .snapshot(api: api), reachability)
            bufferQueue = PostHogReplayBufferQueue(queue: storage.url(forKey: .replayBufferQueue))
        }
    #else
        init(_ config: PostHogConfig,
             _ storage: PostHogStorage,
             _ api: PostHogApi)
        {
            innerQueue = PostHogQueue(config, storage, .snapshot(api: api))
            bufferQueue = PostHogReplayBufferQueue(queue: storage.url(forKey: .replayBufferQueue))
        }
    #endif

    func start(disableReachabilityForTesting: Bool,
               disableQueueTimerForTesting: Bool)
    {
        innerQueue.start(disableReachabilityForTesting: disableReachabilityForTesting,
                         disableQueueTimerForTesting: disableQueueTimerForTesting)
        // no need to start/stop buffer queue
    }

    func stop() {
        innerQueue.stop()
        // no need to start/stop buffer queue
    }

    /// - Parameter bypassBuffer: Queues the event even while snapshots are being held, for one whose recording
    ///   already passed the gates in an earlier run.
    func add(_ event: PostHogEvent, bypassBuffer: Bool = false) {
        let frameGeneration = bufferDelegate?.currentCaptureMaskingGeneration
        func isStale() -> Bool {
            frameGeneration != nil && frameGeneration != bufferDelegate?.currentMaskingGeneration
        }
        func logStale() {
            hedgeLog("Dropped replay event '\(event.event)': a mask flag turned on after it was captured")
        }

        if !bypassBuffer, bufferDelegate?.shouldBufferSnapshot() == true {
            guard let data = toJSONData(event.toJSON()) else {
                hedgeLog("Tried to buffer unserialisable PostHogEvent")
                return
            }
            let depth: Int? = bufferLock.withLock {
                if isStale() { return nil }
                bufferQueue.add(data)
                // Keep the oldest, taken from the frame's own stamp: the live generation can move after the
                // stale check, and a fresh label would let a stale window migrate.
                bufferedMaskingGeneration = bufferedMaskingGeneration ?? frameGeneration ?? bufferDelegate?.currentMaskingGeneration
                return bufferQueue.depth
            }
            guard let depth else {
                logStale()
                return
            }
            hedgeLog("Buffered replay event '\(event.event)'. Buffer depth: \(depth)")
            bufferDelegate?.replayQueueDidBufferSnapshot(self)
        } else {
            #if TESTING
                onDirectRouteForTesting?()
            #endif
            if isStale() {
                logStale()
                return
            }
            innerQueue.add(event)
        }
    }

    func flush() {
        if bufferDelegate?.isBuffering == true {
            hedgeLog("Replay queue flush suppressed — still buffering")
            return
        }
        innerQueue.flush()
    }

    /// Migrates all buffered items to the inner (real) replay queue.
    /// Both on-disk files and in-memory items are transferred. The items are taken now, so a
    /// later `clearBuffer()` can't discard them and a snapshot added after this call stays buffered.
    ///
    /// If called from the main thread, the files are moved on a utility queue
    /// to avoid blocking rendering. On background threads they are moved inline.
    ///
    /// - Returns: false when skipped because a mask flag turned on after the buffer's frames were captured.
    @discardableResult
    func migrateBufferToQueue() -> Bool {
        let batch: [String]? = bufferLock.withLock {
            if let buffered = bufferedMaskingGeneration,
               let delegate = bufferDelegate,
               buffered != delegate.currentMaskingGeneration
            {
                return nil
            }
            bufferedMaskingGeneration = nil
            return bufferQueue.removeAll()
        }
        guard let batch else {
            hedgeLog("Replay buffer migration skipped: a mask flag turned on and the buffer is about to be cleared")
            return false
        }
        guard !batch.isEmpty else {
            hedgeLog("No buffered replay events to migrate")
            return true
        }
        performBufferOperation { [bufferQueue, innerQueue] in
            bufferQueue.migrate(batch, to: innerQueue.fileQueue)
            hedgeLog("Migrated \(batch.count) buffered replay events to replay queue. Queue depth: \(innerQueue.depth)")
            innerQueue.flushIfOverThreshold()
        }
        return true
    }

    /// Discards all buffered replay events. A snapshot added after this call is kept, so a new
    /// session's first snapshots can't be lost to the previous session's clear.
    ///
    /// If called from the main thread, the files are deleted on a utility queue to
    /// avoid blocking rendering. On background threads they are deleted inline.
    func clearBuffer() {
        let removed: [String] = bufferLock.withLock {
            bufferedMaskingGeneration = nil
            epoch = Self.nextEpoch()
            return bufferQueue.removeAll()
        }
        performBufferOperation { [bufferQueue] in
            bufferQueue.delete(removed)
            hedgeLog("Replay buffer cleared")
        }
    }

    private func performBufferOperation(_ operation: @escaping () -> Void) {
        if Thread.isMainThread {
            bufferIOQueue.async(execute: operation)
            return
        }

        operation()
    }

    /// Internal, used for testing
    func clear() {
        innerQueue.clear()
        bufferLock.withLock {
            bufferQueue.clear()
            bufferedMaskingGeneration = nil
            epoch = Self.nextEpoch()
        }
    }
}
