#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation

    /// Snapshot of native session replay network capture state exposed to first-party wrapper SDKs.
    ///
    /// SPI, not public API: no stability guarantees.
    @_spi(PostHogInternal)
    public struct PostHogSessionReplayNetworkCaptureState: Equatable, Sendable {
        /// Whether session replay is currently active and eligible to record.
        public let replayActive: Bool
        /// Whether the SDK is currently opted out (or not yet set up / closed).
        public let optedOut: Bool
        /// Whether replay was explicitly stopped via `stopSessionRecording()` and has not yet been restarted.
        public let explicitlyStopped: Bool
        /// Monotonic across the instance's lifetime and never reset; incremented on each inactive-to-active replay transition.
        public let replayActivationGeneration: Int
        /// Monotonic across the instance's lifetime and never reset; incremented on each replay stop or explicit `stopSessionRecording()` call.
        public let stopGeneration: Int
        /// `0` on the first `setup()`, incremented on every `reset()`, `optOut()`, `optIn()`, `close()`, and subsequent `setup()`, and never reset to `0`.
        public let lifecycleGeneration: Int
        /// Whether remote config enables `capturePerformance.network_timing`.
        public let remoteNetworkTimingEnabled: Bool
        /// Whether remote config enables `sessionRecording.networkPayloadCapture.recordHeaders`.
        public let remoteRecordHeaders: Bool
        /// Whether remote config enables `sessionRecording.networkPayloadCapture.recordBody`.
        public let remoteRecordBody: Bool

        /// Creates a network capture state snapshot.
        ///
        /// - Parameters:
        ///   - replayActive: Whether session replay is currently active.
        ///   - optedOut: Whether the SDK is currently opted out (or not yet set up / closed).
        ///   - explicitlyStopped: Whether replay is currently held by an explicit stop.
        ///   - replayActivationGeneration: Monotonic activation generation across the instance's lifetime.
        ///   - stopGeneration: Monotonic stop generation across the instance's lifetime.
        ///   - lifecycleGeneration: Monotonic lifecycle generation (`0` on first `setup()`).
        ///   - remoteNetworkTimingEnabled: Whether remote config enables network timing capture.
        ///   - remoteRecordHeaders: Whether remote config enables network header capture.
        ///   - remoteRecordBody: Whether remote config enables network body capture.
        public init(
            replayActive: Bool,
            optedOut: Bool = false,
            explicitlyStopped: Bool,
            replayActivationGeneration: Int,
            stopGeneration: Int,
            lifecycleGeneration: Int,
            remoteNetworkTimingEnabled: Bool,
            remoteRecordHeaders: Bool,
            remoteRecordBody: Bool
        ) {
            self.replayActive = replayActive
            self.optedOut = optedOut
            self.explicitlyStopped = explicitlyStopped
            self.replayActivationGeneration = replayActivationGeneration
            self.stopGeneration = stopGeneration
            self.lifecycleGeneration = lifecycleGeneration
            self.remoteNetworkTimingEnabled = remoteNetworkTimingEnabled
            self.remoteRecordHeaders = remoteRecordHeaders
            self.remoteRecordBody = remoteRecordBody
        }

        func matchesGeneration(of start: PostHogSessionReplayNetworkCaptureState) -> Bool {
            lifecycleGeneration == start.lifecycleGeneration
                && stopGeneration == start.stopGeneration
                && (!start.replayActive || replayActivationGeneration == start.replayActivationGeneration)
        }
    }

    /// Wrapper-side mirror state captured when a network request started.
    ///
    /// SPI, not public API: no stability guarantees.
    @_spi(PostHogInternal)
    public enum PostHogWrapperNetworkStartMirrorState: String, Sendable {
        /// The wrapper had not yet received an authoritative replay state snapshot when the request began.
        case unknown
        /// The wrapper knew replay was inactive when the request began.
        case knownInactive = "known-inactive"
        /// The wrapper knew replay was active when the request began.
        case active
    }

    struct PostHogPendingNetworkRecord {
        var sample: NetworkSample
        let startState: PostHogSessionReplayNetworkCaptureState
        let requestURL: URL?
        let rawRequestHeaders: [AnyHashable: Any]?
        var requestContentType: String?
        let requestBodyInput: PostHogNetworkBodyInput
        let response: URLResponse?
        let responseBodyInput: PostHogNetworkBodyInput
        let sawResponseBodyBytes: Bool
        let error: Error?
        var requiresTimingGatesForRecord: Bool = true

        var copiedBodyBytes: Int {
            requestBodyInput.copiedByteCount + responseBodyInput.copiedByteCount
        }
    }

    final class PostHogReplayNetworkLifecycle: @unchecked Sendable {
        static let maxPendingRecords = 32
        static let maxPendingBodyBytes = 16_000_000

        typealias StateListener = @Sendable (PostHogSessionReplayNetworkCaptureState) -> Void
        typealias StopHandler = @Sendable () -> Void

        private final class DeferredNotificationBox {
            var items: [PendingNotification] = []
        }

        private static let deferredNotificationsThreadKey = "com.posthog.replayNetworkDeferredNotifications"
        private static let suppressedReconcileThreadKey = "com.posthog.replayNetworkSuppressedReconcile"

        struct PendingNotification {
            private weak var owner: PostHogReplayNetworkLifecycle?
            private let stopHandlers: [StopHandler]
            private let state: PostHogSessionReplayNetworkCaptureState?
            private let sequence: UInt64

            fileprivate init(
                owner: PostHogReplayNetworkLifecycle,
                stopHandlers: [StopHandler],
                state: PostHogSessionReplayNetworkCaptureState?,
                sequence: UInt64
            ) {
                self.owner = owner
                self.stopHandlers = stopHandlers
                self.state = state
                self.sequence = sequence
            }

            func deliver() {
                let threadKey = PostHogReplayNetworkLifecycle.deferredNotificationsThreadKey
                if let owner,
                   let boxes = Thread.current.threadDictionary[threadKey] as? [ObjectIdentifier: DeferredNotificationBox],
                   let box = boxes[ObjectIdentifier(owner)]
                {
                    box.items.append(self)
                    return
                }
                for handler in stopHandlers {
                    handler()
                }
                guard let owner, let state else { return }
                owner.deliverStateIfLatest(state: state, sequence: sequence)
            }
        }

        /// Collects notifications produced on the current thread while `body` runs and delivers them
        /// in order after `body` returns, so callers holding `setupLock` never invoke handlers or
        /// state listeners under the lock. Other threads are unaffected.
        func withDeferredNotifications<T>(_ body: () -> T) -> T {
            let dictionary = Thread.current.threadDictionary
            let ownerKey = ObjectIdentifier(self)
            var boxes = dictionary[Self.deferredNotificationsThreadKey] as? [ObjectIdentifier: DeferredNotificationBox] ?? [:]
            if boxes[ownerKey] != nil {
                return body()
            }
            let box = DeferredNotificationBox()
            boxes[ownerKey] = box
            dictionary[Self.deferredNotificationsThreadKey] = boxes
            defer {
                var updatedBoxes = dictionary[Self.deferredNotificationsThreadKey] as? [ObjectIdentifier: DeferredNotificationBox] ?? [:]
                updatedBoxes.removeValue(forKey: ownerKey)
                if updatedBoxes.isEmpty {
                    dictionary.removeObject(forKey: Self.deferredNotificationsThreadKey)
                } else {
                    dictionary[Self.deferredNotificationsThreadKey] = updatedBoxes
                }
                for notification in box.items {
                    notification.deliver()
                }
            }
            return body()
        }

        /// Suppresses `reconcileNotification(postHog:)` mutations on the current thread while `body`
        /// runs (for example, while `optIn()` installs and immediately stops replay after an earlier
        /// `stopSessionRecording()`). Other threads are unaffected.
        func withReconcileSuppressed<T>(_ body: () -> T) -> T {
            let dictionary = Thread.current.threadDictionary
            let ownerKey = ObjectIdentifier(self)
            var suppressed = dictionary[Self.suppressedReconcileThreadKey] as? Set<ObjectIdentifier> ?? []
            if suppressed.contains(ownerKey) {
                return body()
            }
            suppressed.insert(ownerKey)
            dictionary[Self.suppressedReconcileThreadKey] = suppressed
            defer {
                var updated = dictionary[Self.suppressedReconcileThreadKey] as? Set<ObjectIdentifier> ?? []
                updated.remove(ownerKey)
                if updated.isEmpty {
                    dictionary.removeObject(forKey: Self.suppressedReconcileThreadKey)
                } else {
                    dictionary[Self.suppressedReconcileThreadKey] = updated
                }
            }
            return body()
        }

        private var isReconcileSuppressedOnCurrentThread: Bool {
            let suppressed = Thread.current.threadDictionary[Self.suppressedReconcileThreadKey] as? Set<ObjectIdentifier>
            return suppressed?.contains(ObjectIdentifier(self)) == true
        }

        private struct RemoteNetworkFlags {
            let timing: Bool
            let headers: Bool
            let body: Bool

            static let disabled = RemoteNetworkFlags(timing: false, headers: false, body: false)
        }

        private struct ReconcileOutcome {
            let state: PostHogSessionReplayNetworkCaptureState
            let didStop: Bool
            let notification: PendingNotification
        }

        private let stateLock = NSLock()
        private var wasReplayActive = false
        private var optedOut = true
        private var explicitlyStopped = false
        private var hasCompletedInitialSetup = false
        private var replayActivationGeneration = 0
        private var stopGeneration = 0
        private var lifecycleGeneration = 0
        private var lastEmittedState: PostHogSessionReplayNetworkCaptureState?
        private var stateSequence: UInt64 = 0
        private var lastDeliveredSequence: UInt64 = 0
        private var isDeliveringListeners = false
        private var pendingListenerDelivery: (state: PostHogSessionReplayNetworkCaptureState, sequence: UInt64)?
        private var stateListeners: [UUID: StateListener] = [:]
        private var stopHandlers: [UUID: StopHandler] = [:]

        private let maskLogLock = NSLock()
        private var hasLoggedMaskFailure = false

        private let queueLock = NSLock()
        private var waitingRecords: [(record: PostHogPendingNetworkRecord, clearGen: UInt64)] = []
        private var waitingBytes = 0
        private var inFlightRecords = 0
        private var inFlightBytes = 0
        private var isWorkerScheduled = false
        private var clearGeneration: UInt64 = 0
        private let postCopyQueue = DispatchQueue(
            label: "com.posthog.NetworkPayloadPostCopy",
            target: .global(qos: .utility)
        )

        // MARK: - Lifecycle transitions

        func recordSetup(remoteConfig: [String: Any]?, isOptOut: Bool, isReplayActive: Bool) -> PendingNotification {
            maskLogLock.withLock { hasLoggedMaskFailure = false }
            clearPendingQueue()

            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                optedOut = isOptOut
                explicitlyStopped = false
                if wasReplayActive, !isReplayActive {
                    wasReplayActive = false
                    stopGeneration += 1
                } else if !wasReplayActive, isReplayActive {
                    wasReplayActive = true
                    replayActivationGeneration += 1
                }
                if hasCompletedInitialSetup {
                    lifecycleGeneration += 1
                } else {
                    hasCompletedInitialSetup = true
                }
                return makeNotificationLocked(flags: flags, includeStopHandlers: false)
            }
        }

        func recordClose() -> PendingNotification {
            clearPendingQueue()

            return stateLock.withLock {
                optedOut = true
                lifecycleGeneration += 1
                stopActiveReplayLocked()
                explicitlyStopped = false
                return makeNotificationLocked(flags: .disabled, includeStopHandlers: true)
            }
        }

        func onReset(postHog: PostHogSDK) {
            clearPendingQueue()

            let inputs = postHog.snapshotReplayNetworkInputs()
            let currentlyActive = inputs.isSetUp && !inputs.isOptOut && inputs.isReplayActive
            let flags = Self.parseRemoteFlags(from: inputs.remoteConfig)

            let notification = stateLock.withLock { () -> PendingNotification in
                optedOut = inputs.isOptOut
                lifecycleGeneration += 1
                stopActiveReplayLocked()
                if currentlyActive {
                    wasReplayActive = true
                    explicitlyStopped = false
                    replayActivationGeneration += 1
                }
                return makeNotificationLocked(flags: flags, includeStopHandlers: true)
            }
            notification.deliver()
        }

        func recordOptOut(remoteConfig: [String: Any]?) -> PendingNotification {
            clearPendingQueue()

            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                optedOut = true
                lifecycleGeneration += 1
                stopActiveReplayLocked()
                return makeNotificationLocked(flags: flags, includeStopHandlers: true)
            }
        }

        func recordOptIn(remoteConfig: [String: Any]?, isReplayActive: Bool) -> PendingNotification {
            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                optedOut = false
                lifecycleGeneration += 1
                if !wasReplayActive, isReplayActive {
                    wasReplayActive = true
                    explicitlyStopped = false
                    replayActivationGeneration += 1
                } else if !isReplayActive {
                    stopActiveReplayLocked()
                }
                return makeNotificationLocked(flags: flags, includeStopHandlers: false)
            }
        }

        func recordExplicitStop(remoteConfig: [String: Any]?) -> PendingNotification {
            clearPendingQueue()

            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                explicitlyStopped = true
                wasReplayActive = false
                stopGeneration += 1
                return makeNotificationLocked(flags: flags, includeStopHandlers: true)
            }
        }

        func recordExplicitStart(remoteConfig: [String: Any]?, isReplayActive: Bool) -> PendingNotification {
            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                explicitlyStopped = false
                if !wasReplayActive, isReplayActive {
                    wasReplayActive = true
                    replayActivationGeneration += 1
                }
                return makeNotificationLocked(flags: flags, includeStopHandlers: false)
            }
        }

        func reconcileNotification(
            postHog: PostHogSDK
        ) -> (state: PostHogSessionReplayNetworkCaptureState, notification: PendingNotification) {
            if isReconcileSuppressedOnCurrentThread {
                return stateLock.withLock {
                    let snapshot = lastEmittedState ?? makeStateLocked(flags: .disabled)
                    let emptyNotification = PendingNotification(
                        owner: self,
                        stopHandlers: [],
                        state: nil,
                        sequence: stateSequence
                    )
                    return (state: snapshot, notification: emptyNotification)
                }
            }

            let inputs = postHog.snapshotReplayNetworkInputs()
            let currentlyActive = inputs.isSetUp && !inputs.isOptOut && inputs.isReplayActive
            let flags = Self.parseRemoteFlags(from: inputs.remoteConfig)

            let outcome = stateLock.withLock { () -> ReconcileOutcome in
                optedOut = !inputs.isSetUp || inputs.isOptOut
                let didStop: Bool
                if !wasReplayActive, currentlyActive {
                    wasReplayActive = true
                    explicitlyStopped = false
                    replayActivationGeneration += 1
                    didStop = false
                } else if !currentlyActive {
                    didStop = stopActiveReplayLocked()
                } else {
                    didStop = false
                }
                let notification = makeNotificationLocked(flags: flags, includeStopHandlers: didStop)
                return ReconcileOutcome(
                    state: makeStateLocked(flags: flags),
                    didStop: didStop,
                    notification: notification
                )
            }

            if outcome.didStop {
                clearPendingQueue()
            }
            return (state: outcome.state, notification: outcome.notification)
        }

        @discardableResult
        func reconcile(postHog: PostHogSDK) -> PostHogSessionReplayNetworkCaptureState {
            let result = reconcileNotification(postHog: postHog)
            result.notification.deliver()
            return result.state
        }

        // MARK: - Subscriptions

        func subscribeToStateChanges(_ listener: @escaping StateListener) -> (@Sendable () -> Void) {
            let id = UUID()
            stateLock.withLock {
                stateListeners[id] = listener
            }
            return { [weak self] in
                _ = self?.stateLock.withLock {
                    self?.stateListeners.removeValue(forKey: id)
                }
            }
        }

        func subscribeToStops(_ handler: @escaping StopHandler) -> UUID {
            let id = UUID()
            stateLock.withLock {
                stopHandlers[id] = handler
            }
            return id
        }

        func unsubscribeFromStops(_ token: UUID) {
            _ = stateLock.withLock {
                stopHandlers.removeValue(forKey: token)
            }
        }

        // MARK: - Off-path serial post-copy queue

        @discardableResult
        func enqueue(_ record: PostHogPendingNetworkRecord, postHog: PostHogSDK) -> Bool {
            let currentState = reconcile(postHog: postHog)
            guard isRecordStillEligible(record: record, currentState: currentState, postHog: postHog) else {
                return false
            }

            let bytes = record.copiedBodyBytes
            let shouldSchedule = queueLock.withLock { () -> Bool? in
                guard inFlightRecords + waitingRecords.count + 1 <= Self.maxPendingRecords else {
                    return nil
                }
                let usedBytes = inFlightBytes + waitingBytes
                guard usedBytes <= Self.maxPendingBodyBytes,
                      bytes >= 0,
                      bytes <= Self.maxPendingBodyBytes - usedBytes
                else {
                    return nil
                }

                waitingRecords.append((record: record, clearGen: clearGeneration))
                waitingBytes += bytes
                guard !isWorkerScheduled else { return false }
                isWorkerScheduled = true
                return true
            }

            guard let shouldSchedule else {
                return false
            }

            if shouldSchedule {
                postCopyQueue.async { [weak self, weak postHog] in
                    self?.drainQueue(postHog: postHog)
                }
            }
            return true
        }

        func clearPendingQueue() {
            queueLock.withLock {
                clearGeneration &+= 1
                waitingRecords.removeAll()
                waitingBytes = 0
            }
        }

        #if TESTING
            func drainForTesting() async {
                await withCheckedContinuation { continuation in
                    postCopyQueue.async {
                        continuation.resume()
                    }
                }
            }
        #endif

        // MARK: - Wrapper synchronous gate & emission

        // swiftlint:disable:next function_parameter_count
        func validateAndCaptureWrapperRecord(
            _ requestItem: [String: Any],
            timestamp: Date,
            sessionId: String?,
            startMirrorState: PostHogWrapperNetworkStartMirrorState,
            startReplayActivationGeneration: Int?,
            startStopGeneration: Int?,
            startLifecycleGeneration: Int?,
            postHog: PostHogSDK
        ) -> Bool {
            let state = reconcile(postHog: postHog)
            guard postHog.isSetUp,
                  !postHog.isOptOut(),
                  state.replayActive,
                  state.remoteNetworkTimingEnabled,
                  !state.explicitlyStopped
            else {
                return false
            }

            let currentSessionId = postHog.sessionManager.getSessionId(readOnly: true)
            guard let targetSessionId = sessionId ?? currentSessionId,
                  !targetSessionId.isEmpty,
                  currentSessionId == targetSessionId
            else {
                return false
            }

            guard let item = Self.filteredWrapperRequestItem(
                requestItem,
                startMirrorState: startMirrorState,
                startReplayActivationGeneration: startReplayActivationGeneration,
                startStopGeneration: startStopGeneration,
                startLifecycleGeneration: startLifecycleGeneration,
                currentState: state
            ) else {
                return false
            }

            let record = Self.makeNetworkRecord(requestItem: item, timestamp: timestamp)

            postHog.captureReplayEvents([record], sessionId: targetSessionId, date: timestamp)
            return true
        }

        // MARK: - Private helpers

        private func drainQueue(postHog: PostHogSDK?) {
            while true {
                let popped = queueLock.withLock { () -> (record: PostHogPendingNetworkRecord, clearGen: UInt64)? in
                    guard !waitingRecords.isEmpty else {
                        isWorkerScheduled = false
                        return nil
                    }
                    let next = waitingRecords.removeFirst()
                    let bytes = next.record.copiedBodyBytes
                    waitingBytes -= bytes
                    inFlightRecords = 1
                    inFlightBytes = bytes
                    return next
                }

                guard let popped else { return }

                autoreleasepool {
                    if let postHog {
                        processItem(popped.record, enqueuedClearGen: popped.clearGen, postHog: postHog)
                    }
                }

                queueLock.withLock {
                    inFlightRecords = 0
                    inFlightBytes = 0
                }
            }
        }

        private func processItem(
            _ record: PostHogPendingNetworkRecord,
            enqueuedClearGen: UInt64,
            postHog: PostHogSDK
        ) {
            let preState = reconcile(postHog: postHog)
            guard queueLock.withLock({ clearGeneration == enqueuedClearGen }),
                  isRecordStillEligible(record: record, currentState: preState, postHog: postHog)
            else {
                return
            }

            let preConfig = postHog.config.sessionReplayConfig
            let preCapture = Self.shouldCapturePayloads(
                startState: record.startState,
                currentState: preState,
                config: preConfig
            )

            guard var cleanedSample = PostHogNetworkPayloadCleaner.apply(
                to: record.sample,
                requestURL: record.requestURL,
                rawRequestHeaders: record.rawRequestHeaders,
                requestContentType: record.requestContentType,
                requestBodyInput: record.requestBodyInput,
                response: record.response,
                responseBodyInput: record.responseBodyInput,
                sawResponseBodyBytes: record.sawResponseBodyBytes,
                error: record.error,
                captureHeaders: preCapture.headers,
                captureBodies: preCapture.bodies,
                maskCallback: preConfig.maskCapturedNetworkRequest,
                onMaskException: { [weak self] exception in
                    self?.logMaskFailureOnce(exception)
                }
            ) else {
                return
            }

            let postState = reconcile(postHog: postHog)
            guard queueLock.withLock({ clearGeneration == enqueuedClearGen }),
                  isRecordStillEligible(record: record, currentState: postState, postHog: postHog)
            else {
                return
            }

            let postCapture = Self.shouldCapturePayloads(
                startState: record.startState,
                currentState: postState,
                config: postHog.config.sessionReplayConfig
            )

            if !postCapture.headers {
                cleanedSample.requestHeaders = nil
                cleanedSample.responseHeaders = nil
            }
            if !postCapture.bodies {
                cleanedSample.requestBody = nil
                cleanedSample.responseBody = nil
            }

            let timestamp = cleanedSample.timeOrigin
            let rrwebRecord = Self.makeNetworkRecord(requestItem: cleanedSample.toDict(), timestamp: timestamp)

            postHog.captureReplayEvents([rrwebRecord], sessionId: cleanedSample.sessionId, date: timestamp)
        }

        private func isRecordStillEligible(
            record: PostHogPendingNetworkRecord,
            currentState: PostHogSessionReplayNetworkCaptureState,
            postHog: PostHogSDK
        ) -> Bool {
            let timingGatesOpen = !record.requiresTimingGatesForRecord
                || (postHog.config.sessionReplayConfig.captureNetworkTelemetry && currentState.remoteNetworkTimingEnabled)
            return postHog.isSetUp
                && !postHog.isOptOut()
                && timingGatesOpen
                && currentState.replayActive
                && !currentState.explicitlyStopped
                && !record.startState.explicitlyStopped
                && currentState.matchesGeneration(of: record.startState)
        }

        private func logMaskFailureOnce(_ exception: NSException) {
            let shouldLog = maskLogLock.withLock { () -> Bool in
                guard !hasLoggedMaskFailure else { return false }
                hasLoggedMaskFailure = true
                return true
            }
            if shouldLog {
                hedgeLog("[Session Replay] maskCapturedNetworkRequest failed (\(exception.name.rawValue)); dropping network record.")
            }
        }

        /// Serializes listener delivery in strictly increasing sequence order without holding a lock
        /// across listener callbacks, avoiding both same-thread re-entrancy deadlocks and AB-BA
        /// lock inversion with caller locks held across state-transition methods.
        private func deliverStateIfLatest(state: PostHogSessionReplayNetworkCaptureState, sequence: UInt64) {
            var next = stateLock.withLock { () -> (state: PostHogSessionReplayNetworkCaptureState, listeners: [StateListener])? in
                if isDeliveringListeners {
                    if sequence > lastDeliveredSequence,
                       sequence > (pendingListenerDelivery?.sequence ?? 0)
                    {
                        pendingListenerDelivery = (state: state, sequence: sequence)
                    }
                    return nil
                }
                guard sequence > lastDeliveredSequence else { return nil }
                lastDeliveredSequence = sequence
                isDeliveringListeners = true
                return (state: state, listeners: Array(stateListeners.values))
            }

            while let current = next {
                for listener in current.listeners {
                    listener(current.state)
                }
                next = stateLock.withLock { () -> (state: PostHogSessionReplayNetworkCaptureState, listeners: [StateListener])? in
                    guard let pending = pendingListenerDelivery else {
                        isDeliveringListeners = false
                        return nil
                    }
                    pendingListenerDelivery = nil
                    guard pending.sequence > lastDeliveredSequence else {
                        isDeliveringListeners = false
                        return nil
                    }
                    lastDeliveredSequence = pending.sequence
                    return (state: pending.state, listeners: Array(stateListeners.values))
                }
            }
        }

        @discardableResult
        private func stopActiveReplayLocked() -> Bool {
            guard wasReplayActive else { return false }
            wasReplayActive = false
            stopGeneration += 1
            return true
        }

        private func makeNotificationLocked(flags: RemoteNetworkFlags, includeStopHandlers: Bool) -> PendingNotification {
            let state = makeStateLocked(flags: flags)
            let changed = updateLastEmittedLocked(state)
            return PendingNotification(
                owner: self,
                stopHandlers: includeStopHandlers ? Array(stopHandlers.values) : [],
                state: changed ? state : nil,
                sequence: stateSequence
            )
        }

        private func makeStateLocked(flags: RemoteNetworkFlags) -> PostHogSessionReplayNetworkCaptureState {
            PostHogSessionReplayNetworkCaptureState(
                replayActive: wasReplayActive,
                optedOut: optedOut,
                explicitlyStopped: explicitlyStopped,
                replayActivationGeneration: replayActivationGeneration,
                stopGeneration: stopGeneration,
                lifecycleGeneration: lifecycleGeneration,
                remoteNetworkTimingEnabled: flags.timing,
                remoteRecordHeaders: flags.headers,
                remoteRecordBody: flags.body
            )
        }

        private func updateLastEmittedLocked(_ state: PostHogSessionReplayNetworkCaptureState) -> Bool {
            guard state != lastEmittedState else { return false }
            lastEmittedState = state
            stateSequence &+= 1
            return true
        }

        // swiftlint:disable:next function_parameter_count
        private static func filteredWrapperRequestItem(
            _ requestItem: [String: Any],
            startMirrorState: PostHogWrapperNetworkStartMirrorState,
            startReplayActivationGeneration: Int?,
            startStopGeneration: Int?,
            startLifecycleGeneration: Int?,
            currentState: PostHogSessionReplayNetworkCaptureState
        ) -> [String: Any]? {
            var item = requestItem
            switch startMirrorState {
            case .active:
                guard let startLifecycle = startLifecycleGeneration,
                      let startAct = startReplayActivationGeneration,
                      let startStop = startStopGeneration,
                      startLifecycle == currentState.lifecycleGeneration,
                      startAct == currentState.replayActivationGeneration,
                      startStop == currentState.stopGeneration
                else {
                    return nil
                }
                if !currentState.remoteRecordHeaders {
                    stripHeaderKeys(from: &item)
                }
                if !currentState.remoteRecordBody {
                    stripBodyKeys(from: &item)
                }
            case .knownInactive:
                guard let startLifecycle = startLifecycleGeneration,
                      let startStop = startStopGeneration,
                      startLifecycle == currentState.lifecycleGeneration,
                      startStop == currentState.stopGeneration
                else {
                    return nil
                }
                stripPayloadKeys(from: &item)
            case .unknown:
                guard !currentState.explicitlyStopped,
                      currentState.stopGeneration == 0,
                      currentState.lifecycleGeneration == 0
                else {
                    return nil
                }
                stripPayloadKeys(from: &item)
            }
            return item
        }

        private static func parseRemoteFlags(from remoteConfig: [String: Any]?) -> RemoteNetworkFlags {
            let timing = PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: remoteConfig)
            let payload = PostHogRemoteNetworkPayloadCapture.parse(from: remoteConfig)
            return RemoteNetworkFlags(timing: timing, headers: payload.recordHeaders, body: payload.recordBody)
        }

        private static func makeNetworkRecord(requestItem: [String: Any], timestamp: Date) -> [String: Any] {
            let payloadData: [String: Any] = ["requests": [requestItem]]
            let pluginData: [String: Any] = ["plugin": "rrweb/network@1", "payload": payloadData]
            return ["type": 6, "data": pluginData, "timestamp": timestamp.toMillis()]
        }

        private static func shouldCapturePayloads(
            startState: PostHogSessionReplayNetworkCaptureState,
            currentState: PostHogSessionReplayNetworkCaptureState,
            config: PostHogSessionReplayConfig
        ) -> (headers: Bool, bodies: Bool) {
            guard config.captureNetworkTelemetry,
                  startState.remoteNetworkTimingEnabled,
                  currentState.remoteNetworkTimingEnabled,
                  startState.replayActive
            else {
                return (headers: false, bodies: false)
            }
            let resolved = PostHogRemoteNetworkPayloadCapture.resolve(
                local: (headers: config.captureNetworkHeaders, bodies: config.captureNetworkBodies),
                remote: PostHogRemoteNetworkPayloadCapture(
                    recordHeaders: startState.remoteRecordHeaders && currentState.remoteRecordHeaders,
                    recordBody: startState.remoteRecordBody && currentState.remoteRecordBody
                )
            )
            return (headers: resolved.recordHeaders, bodies: resolved.recordBody)
        }

        private static func stripPayloadKeys(from item: inout [String: Any]) {
            stripHeaderKeys(from: &item)
            stripBodyKeys(from: &item)
        }

        private static func stripHeaderKeys(from item: inout [String: Any]) {
            item.removeValue(forKey: "requestHeaders")
            item.removeValue(forKey: "responseHeaders")
        }

        private static func stripBodyKeys(from item: inout [String: Any]) {
            item.removeValue(forKey: "requestBody")
            item.removeValue(forKey: "responseBody")
        }
    }
#endif
