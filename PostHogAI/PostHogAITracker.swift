//
//  PostHogAITracker.swift
//  PostHogAI
//

#if canImport(FoundationModels, _version: 2.0) && compiler(>=6.4) && !os(tvOS)
    import Foundation
    import FoundationModels
    import Observation
    import PostHog

    /// Watches one session and captures each turn as an `$ai_generation` event and each tool call as
    /// an `$ai_span` event.
    ///
    /// The session's transcript and usage give a turn's messages, tool calls and tokens. The wrapped
    /// model adds what the transcript can't: when a turn's first model call started, and the error
    /// when a model call fails, since the framework removes a failed turn's entries from the
    /// transcript. Tools aren't wrapped, so the errors the session throws are exactly the
    /// framework's own.
    ///
    /// The session owns this tracker through its wrapped model, and the tracker's observation holds
    /// the session weakly, so both go away together.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    final class PostHogAITracker: @unchecked Sendable {
        private let postHog: PostHogSDK
        private let privacyMode: Bool
        private let properties: [String: Any]
        let sessionId: String
        private let modelName: String
        private let provider: String?

        // Shared with the wrapped model and tools, which run on the framework's threads.
        private let lock = NSLock()
        private var turnSpans: [String: TurnSpan] = [:]
        /// Model errors by the prompt of the turn they ended, so a turn can't take another's.
        private var errors: [String: Error] = [:]
        /// An error from before a model call knew its prompt, such as when creating the executor.
        private var unattributedError: Error?
        /// Model calls that haven't returned yet. A turn isn't over while one is running,
        /// even if the session briefly reports it isn't responding.
        private var callsInFlight = 0
        private var followId = 0
        /// Holds the session while a turn runs. An app often lets go of a session as soon as its
        /// call returns, before the session's last change reaches the tracker; without this, that
        /// turn would never be captured.
        private var activeSession: LanguageModelSession?

        private weak var session: LanguageModelSession?

        private var observation: ObservationTracking.Token?
        /// Keeps each copy of the session's state queued in the order it was read, and numbers it.
        private let stateLock = NSLock()
        private var stateVersion = 0

        // Only used on `queue`.
        private let queue = DispatchQueue(label: "com.posthog.ai.session")
        private var scanned = 0
        /// The IDs of the entries scanned so far, to tell entries removed or replaced from new ones.
        private var seenIds: [String] = []
        private var tokenBaseline = TokenCounts()
        private var turn: Turn?
        /// Counts deferred finishes, so only the latest one runs, and finishing a turn cancels it.
        private var deferral = 0
        /// The session's state as of its most recent change.
        private var state: SessionState?
        /// Prompts the session rejected because a turn was still running. Some framework versions
        /// add one to the transcript before removing it again.
        private var rejectedPrompts: Set<String> = []
        /// The session's token counts when each prompt was taken as rejected, to finish the
        /// previous turn with if the model is called for that prompt after all.
        private var tokensAtRejection: [String: TokenCounts] = [:]

        /// A copy of the session's state, taken when it changed.
        private struct SessionState {
            let responding: Bool
            let entries: [Transcript.Entry]
            let tokens: TokenCounts
            let time: ContinuousClock.Instant
            let version: Int
        }

        private struct Turn {
            let promptIndex: Int
            let promptId: String
            let observedStart: ContinuousClock.Instant
            var firstOutput: ContinuousClock.Instant?
            /// The transcript as last seen while the turn ran, kept when the framework removes a
            /// failed turn's entries.
            var entries: [Transcript.Entry]
            var failed = false
            /// Whether entries arrived while the session said it wasn't responding.
            var respondingUnreliable = false
            /// When each tool call, by its ID, and its output were first seen in the transcript.
            var toolCallSeen: [String: ContinuousClock.Instant] = [:]
            var toolOutputSeen: [String: ContinuousClock.Instant] = [:]

            /// Whether the turn hasn't answered yet: a turn ends with a response, and until then holds
            /// only tool calls and their outputs.
            var awaitsResponse: Bool {
                guard promptIndex < entries.count - 1, case .response = entries[entries.count - 1] else { return true }
                return false
            }

            mutating func saw(_ entry: Transcript.Entry, at now: ContinuousClock.Instant) {
                switch entry {
                case let .toolCalls(calls):
                    for call in calls {
                        toolCallSeen[call.id] = now
                    }
                case let .toolOutput(output):
                    toolOutputSeen[output.id] = now
                default:
                    break
                }
                if firstOutput == nil, PostHogAITracker.isOutput(entry) { firstOutput = now }
            }
        }

        /// A turn's trace and generation span, known from its first model call.
        struct TurnSpan {
            let traceId = UUID().uuidString
            let spanId = UUID().uuidString
            let start = ContinuousClock.now
            /// The user when the turn started, and whether they had opted out. If either has changed
            /// when the turn ends, its events are dropped: they'd mix two users' data, or send data
            /// from while the user was opted out. An opt-out and opt-in again within one turn isn't
            /// seen, and the turn is sent. `nil` when the turn's start wasn't seen.
            var startedAs: (distinctId: String, optedOut: Bool)?
        }

        init(model: some LanguageModel, postHog: PostHogSDK, privacyMode: Bool, properties: [String: Any]?,
             sessionId: String?, modelOverride: String?, providerOverride: String?)
        {
            let names = Self.defaultNames(for: model)
            self.postHog = postHog
            self.privacyMode = privacyMode
            self.properties = properties ?? [:]
            self.sessionId = sessionId ?? UUID().uuidString
            modelName = modelOverride ?? names.model
            provider = providerOverride ?? names.provider
        }

        /// The names PostHog shows for a model, and uses to look up pricing.
        static func defaultNames(for model: some LanguageModel) -> (model: String, provider: String?) {
            switch model as Any {
            case is SystemLanguageModel: ("apple-foundation-model", "apple")
            case is PrivateCloudComputeLanguageModel: ("apple-private-cloud-compute", "apple")
            default: (String(describing: type(of: model)), nil)
            }
        }

        /// Starts watching `session`. Whatever it already holds, such as a restored transcript, is
        /// not captured.
        func watch(_ session: LanguageModelSession) {
            begin(session)
            observe(session)
        }

        /// Takes what `session` holds now as already captured.
        func begin(_ session: LanguageModelSession) {
            // Read synchronously, so a prompt sent right after init counts as new.
            let ids = session.transcript.map(\.id)
            let tokens = TokenCounts(session.usage)
            queue.async {
                self.scanned = ids.count
                self.seenIds = ids
                self.tokenBaseline = tokens
            }
            self.session = session
        }

        private func observe(_ session: LanguageModelSession) {
            // Called after changes, which the framework can report together and late, even after the
            // next turn has ended: the copies taken around each model call tell turns apart then.
            // Reading the properties here keeps them observed.
            observation = withContinuousObservation(options: .didSet) { [weak self, weak session] _ in
                guard let self, let session else { return }
                self.copy(session)
            }
        }

        /// Copies the session's state and queues it, numbered in the order copies are taken.
        private func copy(_ session: LanguageModelSession) {
            stateLock.withLock {
                stateVersion += 1
                let state = SessionState(responding: session.isResponding, entries: Array(session.transcript),
                                         tokens: TokenCounts(session.usage), time: .now, version: stateVersion)
                queue.async {
                    self.state = state
                    self.apply(state, now: state.time)
                }
            }
        }

        /// Copies the session on each change, as it's made, until the next model call or the end of
        /// the turn. A tool that fails at once has its call removed from the transcript before
        /// ``observe(_:)`` may see it.
        private func followChanges(of session: LanguageModelSession) {
            let id = lock.withLock { () -> Int in
                followId += 1
                return followId
            }
            withObservationTracking(options: .didSet) {
                _ = (session.transcript, session.usage, session.isResponding)
            } onChange: { [weak self, weak session] _ in
                guard let self, let session else { return }
                guard self.lock.withLock({ id == self.followId && self.callsInFlight == 0 }) else { return }
                if session.isResponding { self.followChanges(of: session) }
                self.copy(session)
            }
        }

        /// Finishes the turn after `delay` with the session's state by then, unless it finishes
        /// first or this is deferred again.
        private func deferFinish(after delay: DispatchTimeInterval) {
            deferral += 1
            let id = deferral
            queue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, id == self.deferral, let state = self.state else { return }
                self.apply(state, now: .now, force: true)
            }
        }

        /// Applies a copy of the session's state. Only the latest copy, matching the session as it is
        /// now, can end a turn: what the wrapped model reports, such as calls still running, is about
        /// the session now. An older copy only adds its entries, and a later one ends the turn.
        ///
        /// The session doesn't always report its last change, such as when it stops responding just
        /// as a copy is taken. So the latest copy reads whether it's responding again, and if the
        /// session has stopped but moved on from the copy, it's copied again.
        private func apply(_ state: SessionState, now: ContinuousClock.Instant, force: Bool = false) {
            guard stateLock.withLock({ stateVersion }) == state.version else {
                update(responding: true, entries: state.entries, tokens: state.tokens, now: now)
                return
            }
            guard let session else {
                update(responding: state.responding, entries: state.entries, tokens: state.tokens, now: now, force: force)
                return
            }
            // Read in this order: a session that had stopped and still matches the copy is done. The
            // other way round, a whole turn could run between the two reads.
            let responding = session.isResponding
            let unchanged = session.transcript.count == state.entries.count && TokenCounts(session.usage) == state.tokens
            update(responding: unchanged ? responding : true, entries: state.entries, tokens: state.tokens, now: now, force: force)
            if !unchanged, !responding { copy(session) }
        }

        // MARK: - Called by the wrapped model

        /// Spans and errors join the queue in order with the copies of the session, so an older copy
        /// can't end a turn that started after it.
        /// - Parameter promptId: The turn's prompt, if this is its first model call.
        func callStarted(promptId: String?) {
            let session = lock.withLock { () -> LanguageModelSession? in
                callsInFlight += 1
                if activeSession == nil { activeSession = self.session }
                return activeSession
            }
            if let promptId {
                let span = TurnSpan(startedAs: (distinctId: postHog.getDistinctId(), optedOut: postHog.isOptOut()))
                queue.async {
                    self.lock.withLock {
                        if self.turnSpans[promptId] == nil { self.turnSpans[promptId] = span }
                    }
                }
            }
            // The session holds this turn's prompt here, and only the previous turns' tokens.
            if let session { copy(session) }
        }

        func callFinished() {
            let session = lock.withLock { () -> LanguageModelSession? in
                callsInFlight -= 1
                return activeSession
            }
            guard let session else { return }
            followChanges(of: session)
            // The session may report its last change before this call returns.
            copy(session)
        }

        func recordError(_ error: Error, promptId: String?) {
            queue.async {
                self.lock.withLock {
                    if let promptId { self.errors[promptId] = error } else { self.unattributedError = error }
                }
            }
        }

        /// Returns once everything queued so far has run. Internal so tests can wait for `recordError` and `callStarted`.
        func waitForQueuedWork() {
            queue.sync {}
        }

        // MARK: - Watching the session

        /// Applies the session's state. Internal so tests can replay a framework's exact sequence.
        func update(responding: Bool, entries: [Transcript.Entry], tokens: TokenCounts, now: ContinuousClock.Instant,
                    force: Bool = false)
        {
            let ids = entries.map(\.id)
            noteChangedEntries(ids)
            reclaimAcceptedPrompt(in: entries)
            let added = scanned < entries.count
            for index in scanned ..< entries.count {
                let entry = entries[index]
                if case .prompt = entry {
                    if skipsPrompt(at: index, in: entries, tokens: tokens) { continue }
                    // A new prompt ends the previous turn, even if the session never stopped responding
                    // in between.
                    if let previous = turn {
                        let tokens = tokensAtRejection.removeValue(forKey: entry.id) ?? tokens
                        finish(previous, entries: previous.failed ? previous.entries : Array(entries[..<index]), tokens: tokens, now: now)
                    }
                    turn = Turn(promptIndex: index, promptId: entry.id, observedStart: now, entries: entries)
                } else {
                    turn?.saw(entry, at: now)
                }
            }
            scanned = entries.count
            seenIds = ids
            if turn?.failed == false { turn?.entries = entries }
            if added, !responding, turn?.awaitsResponse == true { turn?.respondingUnreliable = true }

            guard !responding, lock.withLock({ callsInFlight }) == 0 else { return }
            if !force, deferFinishIfUnsettled(tokens: tokens) { return }
            if let current = turn {
                finish(current, entries: current.entries, tokens: tokens, now: now)
                turn = nil
            } else {
                finishUnseenTurn(tokens: tokens, now: now)
            }
            lock.withLock { if callsInFlight == 0 { activeSession = nil } }
        }

        /// Handles entries removed or replaced since the last scan.
        private func noteChangedEntries(_ ids: [String]) {
            let kept = zip(seenIds, ids).prefix { $0.0 == $0.1 }.count
            guard kept < seenIds.count else { return }
            if turn != nil {
                // The framework removed a failed turn's entries, or only a rejected prompt.
                if !seenIds[kept...].allSatisfy(rejectedPrompts.contains) { turn?.failed = true }
                scanned = kept
            } else {
                // Between turns, the app replaced the transcript: what it holds now isn't new turns.
                scanned = ids.count
            }
        }

        /// Defers finishing the turn when it may not be over, or its usage may not have arrived.
        private func deferFinishIfUnsettled(tokens: TokenCounts) -> Bool {
            if let current = turn, !current.failed, current.awaitsResponse,
               lock.withLock({ errors[current.promptId] == nil && unattributedError == nil })
            {
                // The turn may still be running a tool or about to call the model again: the session
                // reports it isn't responding then if it rejects a second prompt. A tool that failed
                // while the app keeps the transcript on errors looks the same, so wait a little.
                deferFinish(after: .seconds(2))
                return true
            }
            if let current = turn, current.respondingUnreliable {
                // The session said it wasn't responding while the turn went on, so it can say so
                // before the turn's last usage arrives. Finish once its state settles.
                deferFinish(after: .milliseconds(500))
                return true
            }
            if let current = turn, tokens == tokenBaseline,
               lock.withLock({
                   errors[current.promptId] == nil && unattributedError == nil && turnSpans[current.promptId] != nil
               })
            {
                // The model ran without error, but its usage hasn't reached the session yet, as when
                // the session rejects a second prompt mid-turn and reports it isn't responding.
                // Wait for the next change, or finish without tokens if none comes.
                deferFinish(after: .milliseconds(500))
                return true
            }
            return false
        }

        /// Whether a prompt isn't a new turn: it was restored from history, or rejected.
        private func skipsPrompt(at index: Int, in entries: [Transcript.Entry], tokens: TokenCounts) -> Bool {
            if isRestored(promptAt: index, in: entries) { return true }
            guard isRejected(promptAt: index, in: entries) else { return false }
            rejectedPrompts.insert(entries[index].id)
            tokensAtRejection[entries[index].id] = tokens
            return true
        }

        /// Whether a prompt came from history the app put in the transcript, not from a call to
        /// respond: it's already answered, but the model was never called for it.
        private func isRestored(promptAt index: Int, in entries: [Transcript.Entry]) -> Bool {
            guard turn == nil, lock.withLock({ turnSpans[entries[index].id] == nil }) else { return false }
            return entries[(index + 1)...].contains { if case .response = $0 { true } else { false } }
        }

        /// A prompt taken as rejected that the model was called for after all, as when it was sent
        /// right after a tool error the app kept in the transcript, is a new turn: scans again from it.
        private func reclaimAcceptedPrompt(in entries: [Transcript.Entry]) {
            let accepted = { (entry: Transcript.Entry) in
                self.rejectedPrompts.contains(entry.id) && self.lock.withLock { self.turnSpans[entry.id] != nil }
            }
            guard let index = entries[..<scanned].firstIndex(where: accepted) else { return }
            rejectedPrompts.remove(entries[index].id)
            scanned = index
        }

        /// Whether a prompt sent while a turn is running may be one the session rejects: until the
        /// model is called for it, which ``reclaimAcceptedPrompt(in:)`` notices. Even after a
        /// response, as one still streaming can be followed by a rejected prompt.
        private func isRejected(promptAt index: Int, in entries: [Transcript.Entry]) -> Bool {
            guard let previous = turn, !previous.failed, previous.promptIndex < index else { return false }
            return lock.withLock { turnSpans[entries[index].id] == nil }
        }

        private func finish(_ turn: Turn, entries: [Transcript.Entry], tokens: TokenCounts, now: ContinuousClock.Instant) {
            deferral += 1
            tokensAtRejection.removeAll()
            let (seenSpan, error) = lock.withLock { () -> (TurnSpan?, Error?) in
                let span = turnSpans.removeValue(forKey: turn.promptId)
                let error = errors.removeValue(forKey: turn.promptId) ?? unattributedError
                unattributedError = nil
                return (span, error)
            }
            let start = seenSpan?.start ?? turn.observedStart
            let span = seenSpan ?? TurnSpan()
            var props = generationProperties(span: span, start: start, now: now, tokens: takeTurnTokens(tokens))
            if let firstOutput = turn.firstOutput {
                props["$ai_time_to_first_token"] = Self.seconds(max(firstOutput - start, .zero))
            }

            var toolFailed = false
            if turn.promptIndex < entries.count, case let .prompt(prompt) = entries[turn.promptIndex] {
                let added = ArraySlice(entries[(turn.promptIndex + 1)...].filter { !rejectedPrompts.contains($0.id) })
                if let tools = Self.toolDefinitions(in: entries), !tools.isEmpty {
                    props["$ai_tools"] = tools.map(Self.tool)
                }
                let toolsCalled = added.flatMap { entry -> [String] in
                    if case let .toolCalls(calls) = entry { return calls.map(\.toolName) }
                    return []
                }
                if !toolsCalled.isEmpty {
                    props["$ai_tools_called"] = toolsCalled.joined(separator: ",")
                    props["$ai_tool_call_count"] = toolsCalled.count
                }
                let params = Self.modelParameters(prompt)
                if !params.isEmpty { props["$ai_model_parameters"] = params }
                if !privacyMode {
                    props["$ai_input"] = entries[...turn.promptIndex].compactMap(Self.message)
                    props["$ai_output_choices"] = added.compactMap(Self.message)
                }
                toolFailed = captureToolSpans(in: added, of: turn, span: span)
            }

            if turn.failed || error != nil || toolFailed {
                props["$ai_is_error"] = true
                if let error { props["$ai_error"] = describe(error) }
            }
            capture(props, of: span)
        }

        /// Captures each tool call in a turn's entries as an `$ai_span` event, timed from when the call
        /// and its output appeared in the transcript. A call with no output when the turn ends is
        /// marked as an error: it failed, or never ran because another call failed. The error itself
        /// only reaches the app. Returns whether any call is marked so.
        private func captureToolSpans(in entries: ArraySlice<Transcript.Entry>, of turn: Turn, span: TurnSpan) -> Bool {
            var anyFailed = false
            var outputs: [String: Transcript.ToolOutput] = [:]
            for case let .toolOutput(output) in entries {
                outputs[output.id] = output
            }
            for case let .toolCalls(calls) in entries {
                for call in calls {
                    let output = outputs[call.id]
                    var props: [String: Any] = [
                        "$ai_trace_id": span.traceId,
                        "$ai_session_id": sessionId,
                        "$ai_span_id": UUID().uuidString,
                        "$ai_parent_id": span.spanId,
                        "$ai_span_name": call.toolName,
                        "$ai_span_type": "tool",
                    ]
                    if let start = turn.toolCallSeen[call.id], let end = turn.toolOutputSeen[call.id] {
                        props["$ai_latency"] = Self.seconds(max(end - start, .zero))
                    }
                    if !privacyMode {
                        props["$ai_input_state"] = call.arguments.jsonString
                        if let output { props["$ai_output_state"] = Self.text(output.segments) }
                    }
                    if output == nil {
                        props["$ai_is_error"] = true
                        anyFailed = true
                    }
                    capture(props, of: span, as: "$ai_span")
                }
            }
            return anyFailed
        }

        /// Captures a turn that failed before the watcher saw its prompt, which is known from its
        /// tokens, its first model call or its error.
        private func finishUnseenTurn(tokens: TokenCounts, now: ContinuousClock.Instant) {
            let (spans, error) = lock.withLock { () -> ([TurnSpan], Error?) in
                let spans = Array(turnSpans.values)
                let error = errors.values.first ?? unattributedError
                turnSpans.removeAll()
                errors.removeAll()
                unattributedError = nil
                return (spans, error)
            }
            guard tokens != tokenBaseline || !spans.isEmpty || error != nil else { return }
            let span = spans.min { $0.start < $1.start }
            var props = generationProperties(span: span ?? TurnSpan(), start: span?.start ?? now, now: now,
                                             tokens: takeTurnTokens(tokens))
            props["$ai_is_error"] = true
            if let error { props["$ai_error"] = describe(error) }
            capture(props, of: span ?? TurnSpan())
        }

        /// The tokens used since the last captured turn. Session usage is cumulative and covers every
        /// model call, including tool-loop calls.
        private func takeTurnTokens(_ tokens: TokenCounts) -> TokenCounts {
            defer { tokenBaseline = tokens }
            return tokens - tokenBaseline
        }

        private func generationProperties(span: TurnSpan, start: ContinuousClock.Instant, now: ContinuousClock.Instant,
                                          tokens turnTokens: TokenCounts) -> [String: Any]
        {
            var props: [String: Any] = [
                "$ai_trace_id": span.traceId,
                "$ai_session_id": sessionId,
                "$ai_span_id": span.spanId,
                "$ai_model": modelName,
                "$ai_latency": Self.seconds(now - start),
            ]
            if let provider { props["$ai_provider"] = provider }

            props["$ai_input_tokens"] = turnTokens.input
            props["$ai_output_tokens"] = turnTokens.output
            if turnTokens.cached > 0 {
                props["$ai_cache_read_input_tokens"] = turnTokens.cached
                // The framework's input total already includes cached tokens, whatever the provider.
                props["$ai_cache_reporting_exclusive"] = false
            }
            if turnTokens.reasoning > 0 { props["$ai_reasoning_tokens"] = turnTokens.reasoning }
            return props
        }

        private func capture(_ props: [String: Any], of span: TurnSpan, as event: String = "$ai_generation") {
            // Identifying an anonymous user keeps their anonymous ID, so a turn that started before
            // they logged in is still theirs. Resetting rotates it.
            if let startedAs = span.startedAs, startedAs.optedOut
                || (startedAs.distinctId != postHog.getDistinctId() && startedAs.distinctId != postHog.getAnonymousId())
            {
                return
            }
            postHog.captureAi(event, properties: props.merging(properties) { _, theirs in theirs })
        }

        private func describe(_ error: Error) -> String {
            privacyMode ? Self.privateErrorSummary(error) : String(describing: error)
        }

        // MARK: - Helpers

        struct TokenCounts: Equatable {
            var input = 0
            var output = 0
            var cached = 0
            var reasoning = 0

            init() {}

            init(_ usage: LanguageModelSession.Usage) {
                input = usage.input.totalTokenCount
                output = usage.output.totalTokenCount
                cached = usage.input.cachedTokenCount
                reasoning = usage.output.reasoningTokenCount
            }

            static func - (lhs: Self, rhs: Self) -> Self {
                var result = Self()
                result.input = lhs.input - rhs.input
                result.output = lhs.output - rhs.output
                result.cached = lhs.cached - rhs.cached
                result.reasoning = lhs.reasoning - rhs.reasoning
                return result
            }
        }

        private static func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }

        static func isOutput(_ entry: Transcript.Entry) -> Bool {
            switch entry {
            case .response, .toolCalls, .reasoning: true
            default: false
            }
        }

        /// Names an error without its description or associated values, which can echo the prompt:
        /// the type, plus the enum case when it has a payload, such as
        /// `GenerationError.exceededContextWindowSize`. An `NSError`, as the framework raises when
        /// the model fails to load, is named by its domain and code, and those of the error at the
        /// bottom of its underlying errors, which say what failed.
        static func privateErrorSummary(_ error: Error) -> String {
            if Swift.type(of: error) is NSError.Type {
                let outer = error as NSError
                var inner = outer
                while let next = (inner.userInfo[NSUnderlyingErrorKey] as? NSError)
                    ?? (inner.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError])?.first
                {
                    inner = next
                }
                let summary = "\(outer.domain) \(outer.code)"
                return inner === outer ? summary : "\(summary) (\(inner.domain) \(inner.code))"
            }
            let type = String(describing: Swift.type(of: error))
            let mirror = Mirror(reflecting: error)
            if mirror.displayStyle == .enum, let caseName = mirror.children.first?.label {
                return "\(type).\(caseName)"
            }
            return type
        }

        private static func toolDefinitions(in entries: [Transcript.Entry]) -> [Transcript.ToolDefinition]? {
            for case let .instructions(instructions) in entries {
                return instructions.toolDefinitions
            }
            return nil
        }

        /// Converts a tool definition to the OpenAI function format, with its argument schema.
        private static func tool(_ definition: Transcript.ToolDefinition) -> [String: Any] {
            var function: [String: Any] = ["name": definition.name, "description": definition.description]
            if let data = try? JSONEncoder().encode(definition.parameters),
               let schema = try? JSONSerialization.jsonObject(with: data)
            {
                function["parameters"] = schema
            }
            return ["type": "function", "function": function]
        }

        private static func modelParameters(_ prompt: Transcript.Prompt) -> [String: Any] {
            var params: [String: Any] = [:]
            if let temperature = prompt.options.temperature { params["temperature"] = temperature }
            if let maxTokens = prompt.options.maximumResponseTokens { params["max_tokens"] = maxTokens }
            if let level = prompt.contextOptions.reasoningLevel { params["reasoning_level"] = String(describing: level) }
            return params
        }

        /// Converts a transcript entry to the OpenAI-style message PostHog displays.
        private static func message(_ entry: Transcript.Entry) -> [String: Any]? {
            switch entry {
            case let .instructions(instructions):
                return ["role": "system", "content": text(instructions.segments)]
            case let .prompt(prompt):
                return ["role": "user", "content": text(prompt.segments)]
            case let .response(response):
                return ["role": "assistant", "content": text(response.segments)]
            case let .toolCalls(calls):
                return ["role": "assistant", "tool_calls": calls.map { call in
                    ["id": call.id, "type": "function",
                     "function": ["name": call.toolName, "arguments": call.arguments.jsonString]]
                }]
            case let .toolOutput(output):
                // The output's id is the id of the tool call it answers.
                return ["role": "tool", "tool_call_id": output.id, "name": output.toolName, "content": text(output.segments)]
            case .reasoning:
                return nil
            @unknown default:
                return nil
            }
        }

        private static func text(_ segments: [Transcript.Segment]) -> String {
            segments.map { segment in
                switch segment {
                case let .text(text): text.content
                case let .structure(structure): structure.content.jsonString
                case .attachment: "[attachment]"
                @unknown default: ""
                }
            }.joined(separator: "\n")
        }
    }
#endif
