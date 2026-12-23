#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation

    /// Snapshot of native session replay network capture state exposed to first-party wrapper SDKs.
    ///
    /// SPI, not public API: no stability guarantees.
    @_spi(PostHogInternal)
    public struct PostHogSessionReplayNetworkCaptureState: Equatable, Sendable {
        /// Whether session replay is currently active and eligible to record.
        public let replayActive: Bool
        /// Whether replay was explicitly stopped via `stopSessionRecording()` and has not yet been restarted.
        public let explicitlyStopped: Bool
        /// Monotonically incremented on each inactive-to-active replay transition within a setup.
        public let replayActivationGeneration: Int
        /// Monotonically incremented on each replay stop or explicit `stopSessionRecording()` call within a setup.
        public let stopGeneration: Int
        /// Monotonically incremented on setup, close, reset, opt-out, and opt-in transitions.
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
        ///   - explicitlyStopped: Whether replay is currently held by an explicit stop.
        ///   - replayActivationGeneration: Current activation generation within this setup.
        ///   - stopGeneration: Current stop generation within this setup.
        ///   - lifecycleGeneration: Current lifecycle generation across SDK transitions.
        ///   - remoteNetworkTimingEnabled: Whether remote config enables network timing capture.
        ///   - remoteRecordHeaders: Whether remote config enables network header capture.
        ///   - remoteRecordBody: Whether remote config enables network body capture.
        public init(
            replayActive: Bool,
            explicitlyStopped: Bool,
            replayActivationGeneration: Int,
            stopGeneration: Int,
            lifecycleGeneration: Int,
            remoteNetworkTimingEnabled: Bool,
            remoteRecordHeaders: Bool,
            remoteRecordBody: Bool
        ) {
            self.replayActive = replayActive
            self.explicitlyStopped = explicitlyStopped
            self.replayActivationGeneration = replayActivationGeneration
            self.stopGeneration = stopGeneration
            self.lifecycleGeneration = lifecycleGeneration
            self.remoteNetworkTimingEnabled = remoteNetworkTimingEnabled
            self.remoteRecordHeaders = remoteRecordHeaders
            self.remoteRecordBody = remoteRecordBody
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
        let requestBodyInput: PostHogNetworkBodyInput
        let response: URLResponse?
        let responseBodyInput: PostHogNetworkBodyInput
        let sawResponseBodyBytes: Bool
        let error: Error?

        var copiedBodyBytes: Int {
            requestBodyInput.copiedByteCount + responseBodyInput.copiedByteCount
        }
    }

    final class PostHogReplayNetworkLifecycle: @unchecked Sendable {
        static let maxPendingRecords = 32
        static let maxPendingBodyBytes = 16_000_000

        typealias StateListener = @Sendable (PostHogSessionReplayNetworkCaptureState) -> Void
        typealias StopHandler = @Sendable () -> Void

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
                for handler in stopHandlers {
                    handler()
                }
                guard let owner, let state else { return }
                let listeners = owner.claimListenersIfLatest(sequence: sequence)
                for listener in listeners {
                    listener(state)
                }
            }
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
        private var explicitlyStopped = false
        private var replayActivationGeneration = 0
        private var stopGeneration = 0
        private var lifecycleGeneration = 0
        private var lastEmittedState: PostHogSessionReplayNetworkCaptureState?
        private var stateSequence: UInt64 = 0
        private var lastDeliveredSequence: UInt64 = 0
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

        func recordSetup(remoteConfig: [String: Any]?, isReplayActive: Bool) -> PendingNotification {
            maskLogLock.withLock { hasLoggedMaskFailure = false }
            clearPendingQueue()

            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                wasReplayActive = isReplayActive
                explicitlyStopped = false
                replayActivationGeneration = isReplayActive ? 1 : 0
                stopGeneration = 0
                lifecycleGeneration += 1
                let state = makeStateLocked(flags: flags)
                let changed = updateLastEmittedLocked(state)
                return PendingNotification(
                    owner: self,
                    stopHandlers: [],
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
            }
        }

        func recordClose() -> PendingNotification {
            clearPendingQueue()

            return stateLock.withLock {
                lifecycleGeneration += 1
                if wasReplayActive {
                    wasReplayActive = false
                    stopGeneration += 1
                }
                explicitlyStopped = false
                let state = makeStateLocked(flags: .disabled)
                let changed = updateLastEmittedLocked(state)
                return PendingNotification(
                    owner: self,
                    stopHandlers: Array(stopHandlers.values),
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
            }
        }

        func onReset(postHog: PostHogSDK) {
            clearPendingQueue()

            let rawRemoteConfig = postHog.remoteConfig?.getRemoteConfig()
            let currentlyActive = postHog.isSetUp && !postHog.isOptOut() && postHog.isSessionReplayActive()
            let flags = Self.parseRemoteFlags(from: rawRemoteConfig)

            let notification = stateLock.withLock { () -> PendingNotification in
                lifecycleGeneration += 1
                if wasReplayActive {
                    wasReplayActive = false
                    stopGeneration += 1
                }
                if currentlyActive {
                    wasReplayActive = true
                    explicitlyStopped = false
                    replayActivationGeneration += 1
                }
                let state = makeStateLocked(flags: flags)
                let changed = updateLastEmittedLocked(state)
                return PendingNotification(
                    owner: self,
                    stopHandlers: Array(stopHandlers.values),
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
            }
            notification.deliver()
        }

        func recordOptOut(remoteConfig: [String: Any]?) -> PendingNotification {
            clearPendingQueue()

            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                lifecycleGeneration += 1
                if wasReplayActive {
                    wasReplayActive = false
                    stopGeneration += 1
                }
                let state = makeStateLocked(flags: flags)
                let changed = updateLastEmittedLocked(state)
                return PendingNotification(
                    owner: self,
                    stopHandlers: Array(stopHandlers.values),
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
            }
        }

        func recordOptIn(remoteConfig: [String: Any]?, isReplayActive: Bool) -> PendingNotification {
            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                lifecycleGeneration += 1
                if !wasReplayActive, isReplayActive {
                    wasReplayActive = true
                    explicitlyStopped = false
                    replayActivationGeneration += 1
                } else if wasReplayActive, !isReplayActive {
                    wasReplayActive = false
                    stopGeneration += 1
                }
                let state = makeStateLocked(flags: flags)
                let changed = updateLastEmittedLocked(state)
                return PendingNotification(
                    owner: self,
                    stopHandlers: [],
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
            }
        }

        func recordExplicitStop(remoteConfig: [String: Any]?) -> PendingNotification {
            clearPendingQueue()

            let flags = Self.parseRemoteFlags(from: remoteConfig)
            return stateLock.withLock {
                explicitlyStopped = true
                wasReplayActive = false
                stopGeneration += 1
                let state = makeStateLocked(flags: flags)
                let changed = updateLastEmittedLocked(state)
                return PendingNotification(
                    owner: self,
                    stopHandlers: Array(stopHandlers.values),
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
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
                let state = makeStateLocked(flags: flags)
                let changed = updateLastEmittedLocked(state)
                return PendingNotification(
                    owner: self,
                    stopHandlers: [],
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
            }
        }

        @discardableResult
        func reconcile(postHog: PostHogSDK) -> PostHogSessionReplayNetworkCaptureState {
            let isSetUp = postHog.isSetUp
            let isOptOut = isSetUp ? postHog.isOptOut() : true
            let rawRemoteConfig = isSetUp ? postHog.remoteConfig?.getRemoteConfig() : nil
            let currentlyActive = isSetUp && !isOptOut && postHog.isSessionReplayActive()
            let flags = Self.parseRemoteFlags(from: rawRemoteConfig)

            let outcome = stateLock.withLock { () -> ReconcileOutcome in
                let didStop: Bool
                if !wasReplayActive, currentlyActive {
                    wasReplayActive = true
                    explicitlyStopped = false
                    replayActivationGeneration += 1
                    didStop = false
                } else if wasReplayActive, !currentlyActive {
                    wasReplayActive = false
                    stopGeneration += 1
                    didStop = true
                } else {
                    didStop = false
                }
                let state = makeStateLocked(flags: flags)
                let changed = updateLastEmittedLocked(state)
                let notification = PendingNotification(
                    owner: self,
                    stopHandlers: didStop ? Array(stopHandlers.values) : [],
                    state: changed ? state : nil,
                    sequence: stateSequence
                )
                return ReconcileOutcome(state: state, didStop: didStop, notification: notification)
            }

            if outcome.didStop {
                clearPendingQueue()
            }
            outcome.notification.deliver()
            return outcome.state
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

            if let startLifecycleGeneration, startLifecycleGeneration != state.lifecycleGeneration {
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
                currentState: state
            ) else {
                return false
            }

            let payloadData: [String: Any] = ["requests": [item]]
            let pluginData: [String: Any] = ["plugin": "rrweb/network@1", "payload": payloadData]
            let record: [String: Any] = ["type": 6, "data": pluginData, "timestamp": timestamp.toMillis()]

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
            let preCaptureHeaders = record.startState.replayActive
                && preConfig.captureNetworkHeaders
                && preState.remoteRecordHeaders
            let preCaptureBodies = record.startState.replayActive
                && preConfig.captureNetworkBodies
                && preState.remoteRecordBody

            guard var cleanedSample = PostHogNetworkPayloadCleaner.apply(
                to: record.sample,
                requestURL: record.requestURL,
                rawRequestHeaders: record.rawRequestHeaders,
                requestBodyInput: record.requestBodyInput,
                response: record.response,
                responseBodyInput: record.responseBodyInput,
                sawResponseBodyBytes: record.sawResponseBodyBytes,
                error: record.error,
                captureHeaders: preCaptureHeaders,
                captureBodies: preCaptureBodies,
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

            let postConfig = postHog.config.sessionReplayConfig
            let postCaptureHeaders = record.startState.replayActive
                && postConfig.captureNetworkHeaders
                && postState.remoteRecordHeaders
            let postCaptureBodies = record.startState.replayActive
                && postConfig.captureNetworkBodies
                && postState.remoteRecordBody

            if !postCaptureHeaders {
                cleanedSample.requestHeaders = nil
                cleanedSample.responseHeaders = nil
            }
            if !postCaptureBodies {
                cleanedSample.requestBody = nil
                cleanedSample.responseBody = nil
            }

            let timestamp = cleanedSample.timeOrigin
            let payloadData: [String: Any] = ["requests": [cleanedSample.toDict()]]
            let pluginData: [String: Any] = ["plugin": "rrweb/network@1", "payload": payloadData]
            let rrwebRecord: [String: Any] = ["type": 6, "data": pluginData, "timestamp": timestamp.toMillis()]

            postHog.captureReplayEvents([rrwebRecord], sessionId: cleanedSample.sessionId, date: timestamp)
        }

        private func isRecordStillEligible(
            record: PostHogPendingNetworkRecord,
            currentState: PostHogSessionReplayNetworkCaptureState,
            postHog: PostHogSDK
        ) -> Bool {
            guard postHog.isSetUp,
                  !postHog.isOptOut(),
                  postHog.config.sessionReplayConfig.captureNetworkTelemetry,
                  currentState.remoteNetworkTimingEnabled,
                  currentState.replayActive,
                  !currentState.explicitlyStopped,
                  !record.startState.explicitlyStopped,
                  currentState.lifecycleGeneration == record.startState.lifecycleGeneration,
                  currentState.stopGeneration == record.startState.stopGeneration
            else {
                return false
            }
            if record.startState.replayActive {
                return currentState.replayActivationGeneration == record.startState.replayActivationGeneration
            }
            return true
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

        private func claimListenersIfLatest(sequence: UInt64) -> [StateListener] {
            stateLock.withLock {
                guard sequence > lastDeliveredSequence else { return [] }
                lastDeliveredSequence = sequence
                return Array(stateListeners.values)
            }
        }

        private func makeStateLocked(flags: RemoteNetworkFlags) -> PostHogSessionReplayNetworkCaptureState {
            PostHogSessionReplayNetworkCaptureState(
                replayActive: wasReplayActive,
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

        private static func filteredWrapperRequestItem(
            _ requestItem: [String: Any],
            startMirrorState: PostHogWrapperNetworkStartMirrorState,
            startReplayActivationGeneration: Int?,
            startStopGeneration: Int?,
            currentState: PostHogSessionReplayNetworkCaptureState
        ) -> [String: Any]? {
            var item = requestItem
            switch startMirrorState {
            case .active:
                guard let startAct = startReplayActivationGeneration,
                      let startStop = startStopGeneration,
                      startAct == currentState.replayActivationGeneration,
                      startStop == currentState.stopGeneration
                else {
                    return nil
                }
                if !currentState.remoteRecordHeaders {
                    item.removeValue(forKey: "requestHeaders")
                    item.removeValue(forKey: "responseHeaders")
                }
                if !currentState.remoteRecordBody {
                    item.removeValue(forKey: "requestBody")
                    item.removeValue(forKey: "responseBody")
                }
            case .knownInactive:
                if let startStop = startStopGeneration {
                    guard startStop == currentState.stopGeneration else { return nil }
                } else if currentState.stopGeneration > 0 {
                    return nil
                }
                stripPayloadKeys(from: &item)
            case .unknown:
                guard currentState.stopGeneration == 0 else { return nil }
                stripPayloadKeys(from: &item)
            }
            return item
        }

        private static func parseRemoteFlags(from remoteConfig: [String: Any]?) -> RemoteNetworkFlags {
            let timing = PostHogSessionReplayNetworkPlugin.isEnabledRemotely(remoteConfig: remoteConfig)
            let payload = PostHogRemoteNetworkPayloadCapture.parse(from: remoteConfig)
            return RemoteNetworkFlags(timing: timing, headers: payload.recordHeaders, body: payload.recordBody)
        }

        private static func stripPayloadKeys(from item: inout [String: Any]) {
            item.removeValue(forKey: "requestHeaders")
            item.removeValue(forKey: "responseHeaders")
            item.removeValue(forKey: "requestBody")
            item.removeValue(forKey: "responseBody")
        }
    }
#endif
