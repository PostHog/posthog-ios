import Foundation

/// Reserved keys the SDK owns on every step; caller-supplied values for these are stripped.
enum PostHogExceptionStepFields {
    static let message = "$message"
    static let timestamp = "$timestamp"
    /// The event property key under which steps are attached to a `$exception` event.
    static let stepsKey = "$exception_steps"
}

/// Thread-safe FIFO of exception steps bounded by a UTF-8 byte budget. When over budget the oldest
/// steps are evicted (keeping those closest to the exception); a step larger than `maxBytes` is
/// rejected.
///
/// Purely in-memory and crash-agnostic: it is the source for steps attached to non-fatal `$exception`
/// events, and on every change it publishes the current steps via `onStepsChanged`. Fatal-crash
/// durability is handled by a subscriber (the error-tracking integration), not here.
final class PostHogExceptionStepsBuffer {
    private struct Entry {
        let step: [String: Any]
        let bytes: Int
    }

    private let lock = NSLock()
    private var entries: [Entry] = []
    private var totalBytes = 0
    private let maxBytes: Int
    /// Called with the current steps (oldest → newest) on every change. Serialized by `notifyLock`
    /// (not `lock`) so the callback's work doesn't block readers and snapshots publish in change order;
    /// the callback must not call back into `add`/`clear`.
    private let onStepsChanged: (([[String: Any]]) -> Void)?
    /// Serializes snapshot-capture + callback so published steps stay ordered (incl. the `clear()` at
    /// close), while keeping the callback off `lock` so `getAttachable` isn't blocked behind it.
    private let notifyLock = NSLock()
    /// Set by `clear()` at end of run; further adds become no-ops so a record racing `close()` can't
    /// re-publish steps after teardown.
    private var closed = false

    init(maxBytes: Int, onStepsChanged: (([[String: Any]]) -> Void)? = nil) {
        self.maxBytes = max(0, maxBytes)
        self.onStepsChanged = onStepsChanged
    }

    /// Add a step. Returns `false` if it is invalid (empty message / bad timestamp) or larger than
    /// the whole budget.
    @discardableResult
    func add(_ step: [String: Any]) -> Bool {
        // Normalize to the JSON-safe wire form so the stored, measured, and sent step all match.
        guard let normalized = sanitizeDictionary(step) else {
            return false
        }

        guard let message = normalized[PostHogExceptionStepFields.message] as? String, !message.isEmpty else {
            return false
        }
        let timestamp = normalized[PostHogExceptionStepFields.timestamp]
        guard timestamp is String || timestamp is NSNumber else {
            return false
        }

        // Serialize once to measure the byte cost for the budget.
        guard let data = try? JSONSerialization.data(withJSONObject: normalized) else {
            return false
        }
        let bytes = data.count

        guard bytes <= maxBytes else {
            return false
        }

        return notifyLock.withLock {
            let snapshot: [[String: Any]]? = lock.withLock {
                guard !closed else { return nil }
                entries.append(Entry(step: normalized, bytes: bytes))
                totalBytes += bytes
                trimToMaxBytesLocked()
                return entries.map(\.step)
            }
            guard let snapshot else { return false }
            onStepsChanged?(snapshot)
            return true
        }
    }

    /// The buffered steps, ordered oldest → newest (for non-fatal `$exception` attach).
    func getAttachable() -> [[String: Any]] {
        lock.withLock { entries.map(\.step) }
    }

    var isEmpty: Bool {
        lock.withLock { entries.isEmpty }
    }

    /// Empty the buffer and close it to further recording (called at end of run; not reused after).
    func clear() {
        notifyLock.withLock {
            lock.withLock {
                closed = true
                entries.removeAll()
                totalBytes = 0
            }
            onStepsChanged?([])
        }
    }

    /// Evict oldest steps until within budget. Callers must hold `lock`.
    private func trimToMaxBytesLocked() {
        while totalBytes > maxBytes, !entries.isEmpty {
            totalBytes -= entries.removeFirst().bytes
        }
    }
}

/// Composes the crash reporter's `customData` as the cached context plus the current exception steps
/// (`{ …context, $exception_steps: [...] }`) and writes it synchronously, so a step recorded right
/// before a fatal crash is durable before the recording call returns. Session replay touches still waiting
/// to be sent are added under `replayTouchesKey`, in the crash reporter's copy only.
///
/// Owned by the error-tracking integration, which feeds it context and step updates. The vendored
/// `customData` setter is not safe for concurrent writers, so writes are serialized by a process-
/// global lock (covers the brief window where an old and new instance coexist during opt-out/opt-in).
final class PostHogCrashCustomDataWriter {
    /// Set in `customData` at opt-out; a crash report carrying it was recorded without consent.
    static let optedOutKey = "$opted_out"
    /// Session replay touches not yet sent at crash time: `distinct_id`, `$session_id`, `timestamp` (ms) and `records`.
    static let replayTouchesKey = "$replay_pending_touches"
    /// Set in `customData` while remote config has exception autocapture off; a crash report carrying it is dropped.
    static let crashReportsDisabledKey = "$crash_reports_disabled"

    private static let writeLock = NSLock()

    private let lock = NSLock()
    private let write: (Data) -> Void
    private let persist: ((Data) -> Void)?
    private var context: [String: Any] = [:]
    private var steps: [[String: Any]] = []
    private var memory: [String: Any]?
    private var crashReportsDisabled = false
    /// `context` + `steps`, encoded once per change so a touch update doesn't re-encode them.
    private var encodedContext: Data?
    private var encodedTouches: Data?
    /// Terminal: a context or steps update already in flight at opt-out must not overwrite the marker.
    private var optedOut = false

    /// - Parameters:
    ///   - write: Sets the crash reporter's in-memory `customData`.
    ///   - persist: Saves the context and steps to disk, without touches, on context and step changes only.
    init(write: @escaping (Data) -> Void, persist: ((Data) -> Void)? = nil) {
        self.write = write
        self.persist = persist
    }

    /// Update the cached crash context and rewrite `customData` (steps unchanged).
    func setContext(_ context: [String: Any]) {
        lock.withLock {
            guard !optedOut else { return }
            self.context = context
            writeLocked(contextChanged: true)
        }
    }

    /// Update the cached steps and rewrite `customData` (context unchanged).
    func setSteps(_ steps: [[String: Any]]) {
        lock.withLock {
            guard !optedOut else { return }
            self.steps = steps
            writeLocked(contextChanged: true)
        }
    }

    /// Sets whether crash reports recorded from now on are dropped instead of sent, because remote config
    /// turned exception autocapture off.
    func setCrashReportsDisabled(_ disabled: Bool) {
        lock.withLock {
            guard !optedOut, crashReportsDisabled != disabled else { return }
            crashReportsDisabled = disabled
            writeLocked(contextChanged: true)
        }
    }

    /// Update the memory state at the last memory warning, saved under `PostHogTerminationReport.memoryKey`.
    func setMemory(_ memory: [String: Any]) {
        lock.withLock {
            guard !optedOut else { return }
            self.memory = memory
            writeLocked(contextChanged: true)
        }
    }

    /// Replace the pending replay touches, or remove them with `nil`. Rewrites only the in-memory `customData`, never
    /// the disk copy, and encodes only the touches.
    func setReplayTouches(_ touches: [String: Any]?) {
        lock.withLock {
            guard !optedOut else { return }
            let encoded = touches.flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            guard encoded != encodedTouches else { return }
            encodedTouches = encoded
            writeLocked(contextChanged: false)
        }
    }

    /// Replaces the context and steps with only the opted-out marker, so a later crash carries no identity
    /// or properties. Further updates are ignored; a new writer is created on opt-in.
    func markOptedOut() {
        lock.withLock {
            optedOut = true
            context = [Self.optedOutKey: true]
            steps = []
            memory = nil
            encodedTouches = nil
            writeLocked(contextChanged: true)
        }
    }

    /// Rewrite `customData` = context + steps (+ touches). Callers must hold `lock`.
    private func writeLocked(contextChanged: Bool) {
        if contextChanged || encodedContext == nil {
            var payload = context
            payload[PostHogExceptionStepFields.stepsKey] = steps
            payload[PostHogTerminationReport.memoryKey] = memory
            payload[PostHogProcessContextStore.launchIdKey] = PostHogRunStateTracker.processLaunchId
            if crashReportsDisabled {
                payload[Self.crashReportsDisabledKey] = true
            }
            guard let encoded = try? JSONSerialization.data(withJSONObject: payload) else {
                hedgeLog("Failed to serialize exception steps customData")
                return
            }
            encodedContext = encoded
        }
        guard let encodedContext else { return }

        // Splice the touches into the encoded object, which always holds the steps key, so the context isn't re-encoded.
        var blob = encodedContext
        if let encodedTouches, blob.last == UInt8(ascii: "}") {
            blob.removeLast()
            blob.append(contentsOf: Array(",\"\(Self.replayTouchesKey)\":".utf8))
            blob.append(encodedTouches)
            blob.append(UInt8(ascii: "}"))
        }
        Self.writeLock.withLock {
            write(blob)
            if contextChanged {
                persist?(encodedContext)
            }
        }
    }
}
