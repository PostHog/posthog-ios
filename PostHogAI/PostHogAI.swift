//
//  PostHogAI.swift
//  PostHogAI
//

// Needs the iOS 27 SDK (Swift 6.4): LanguageModel and session usage are new there.
#if canImport(FoundationModels) && compiler(>=6.4) && !os(tvOS)
    import Foundation
    import FoundationModels
    import PostHog

    /// Captures Apple Foundation Models calls as PostHog AI observability events.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    public enum PostHogAI {
        /// Runs one turn of `session` and captures it as an `$ai_generation` event.
        ///
        /// Make exactly one call on `session` inside `body`, such as `respond(to:)`. For streaming,
        /// create the stream inside `body` too, and iterate it there:
        ///
        /// ```swift
        /// let session = LanguageModelSession()
        /// let reply = try await PostHogAI.capture(session, model: "apple-foundation-model", provider: "apple") {
        ///     try await session.respond(to: prompt)
        /// }
        /// ```
        ///
        /// Don't overlap captures on the same session. The turn's tokens and messages are what the
        /// session gained while `body` ran, so overlapping turns would count each other's.
        ///
        /// The event carries the token counts the model reported for the whole turn, including any
        /// tool calls, plus latency, tools, the names of the tools it called, model parameters and,
        /// when the turn fails, the error. Every turn of a session shares one `$ai_trace_id`, so a
        /// conversation shows as one trace. It's sent with `PostHogSDK.captureAi`, so it goes through your `beforeSend` hooks.
        /// `body`'s result and errors pass through unchanged.
        ///
        /// - Parameters:
        ///   - session: The session `body` calls.
        ///   - model: The model name to report, for example `"apple-foundation-model"` for Apple's
        ///     on-device model. For a paid model, use the provider's model name: PostHog uses it to
        ///     look up pricing.
        ///   - provider: The provider to report, for example `"apple"`.
        ///   - privacyMode: When `true` (the default), prompts and responses are left out of the
        ///     event, and a failed turn's `$ai_error` names only the error's type and case, because
        ///     an error's description can contain the prompt. Set to `false` to send the prompts and
        ///     responses as `$ai_input` and `$ai_output_choices`, and the full error description.
        ///   - properties: Extra properties to add to the event. They override the built-in ones, so
        ///     pass your own `$ai_trace_id` to group turns differently, for example a conversation
        ///     that spans several sessions.
        ///   - postHog: The SDK instance that captures the event.
        ///   - body: The session call to run.
        /// - Returns: Whatever `body` returns.
        public nonisolated(nonsending) static func capture<T>(
            _ session: LanguageModelSession,
            model: String,
            provider: String,
            privacyMode: Bool = true,
            properties: [String: Any]? = nil,
            postHog: PostHogSDK = .shared,
            _ body: () async throws -> T
        ) async rethrows -> T {
            let turn = AIGenerationTurn(session: session, model: model, provider: provider,
                                        privacyMode: privacyMode, extra: properties)
            do {
                let result = try await body()
                postHog.captureAi("$ai_generation", properties: turn.properties(session: session, error: nil))
                return result
            } catch {
                postHog.captureAi("$ai_generation", properties: turn.properties(session: session, error: error))
                throw error
            }
        }
    }

    /// One trace ID per session, so all of a conversation's turns group into one trace. Sessions are
    /// held weakly, so a session's ID goes away with it.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    enum SessionTraceIds {
        private static let lock = NSLock()
        private nonisolated(unsafe) static let ids = NSMapTable<LanguageModelSession, NSString>.weakToStrongObjects()

        static func id(for session: LanguageModelSession) -> String {
            lock.withLock {
                if let id = ids.object(forKey: session) { return id as String }
                let id = UUID().uuidString
                ids.setObject(id as NSString, forKey: session)
                return id
            }
        }
    }

    /// Snapshot of a session taken before a turn, used to work out what the turn added.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    struct AIGenerationTurn {
        let model: String
        let provider: String
        let privacyMode: Bool
        let extra: [String: Any]?
        let traceId: String
        let entriesBefore: Int
        let usageBefore: LanguageModelSession.Usage
        let start = ContinuousClock.now

        init(session: LanguageModelSession, model: String, provider: String, privacyMode: Bool, extra: [String: Any]?) {
            self.model = model
            self.provider = provider
            self.privacyMode = privacyMode
            self.extra = extra
            traceId = SessionTraceIds.id(for: session)
            entriesBefore = session.transcript.count
            usageBefore = session.usage
        }

        func properties(session: LanguageModelSession, error: Error?) -> [String: Any] {
            let latency = ContinuousClock.now - start
            let entries = Array(session.transcript)
            let added = entries.dropFirst(entriesBefore)
            // The prompt that started this turn; everything after it is the model's output.
            let promptIndex = added.firstIndex { if case .prompt = $0 { true } else { false } }

            var props: [String: Any] = [
                "$ai_trace_id": traceId,
                "$ai_model": model,
                "$ai_provider": provider,
                "$ai_latency": Double(latency.components.seconds) + Double(latency.components.attoseconds) / 1e18,
            ]

            // Session usage is cumulative, so the turn's usage is the difference. It covers every
            // model call in the turn, including tool-loop calls that `Response.usage` leaves out.
            let usage = session.usage
            props["$ai_input_tokens"] = usage.input.totalTokenCount - usageBefore.input.totalTokenCount
            props["$ai_output_tokens"] = usage.output.totalTokenCount - usageBefore.output.totalTokenCount
            let cached = usage.input.cachedTokenCount - usageBefore.input.cachedTokenCount
            if cached > 0 {
                props["$ai_cache_read_input_tokens"] = cached
                // Apple's input total already includes cached tokens, whatever the provider.
                props["$ai_cache_reporting_exclusive"] = false
            }
            let reasoning = usage.output.reasoningTokenCount - usageBefore.output.reasoningTokenCount
            if reasoning > 0 { props["$ai_reasoning_tokens"] = reasoning }

            if let tools = Self.toolDefinitions(in: entries), !tools.isEmpty {
                props["$ai_tools"] = tools.map(Self.tool)
            }
            // Only the names, so PostHog can show tool use even when privacy mode leaves out the output.
            let toolsCalled = added.flatMap { entry -> [String] in
                if case let .toolCalls(calls) = entry { return calls.map(\.toolName) }
                return []
            }
            if !toolsCalled.isEmpty {
                props["$ai_tools_called"] = toolsCalled.joined(separator: ",")
                props["$ai_tool_call_count"] = toolsCalled.count
            }
            if let promptIndex, case let .prompt(prompt) = entries[promptIndex] {
                let params = Self.modelParameters(prompt)
                if !params.isEmpty { props["$ai_model_parameters"] = params }
            }

            if !privacyMode, let promptIndex {
                props["$ai_input"] = entries[...promptIndex].compactMap(Self.message)
                props["$ai_output_choices"] = entries[(promptIndex + 1)...].compactMap(Self.message)
            }

            if let error {
                props["$ai_is_error"] = true
                props["$ai_error"] = privacyMode ? Self.privateErrorSummary(error) : String(describing: error)
            }

            return props.merging(extra ?? [:]) { _, theirs in theirs }
        }

        /// Names an error without its description or associated values, which can echo the prompt:
        /// the type, plus the enum case when it has a payload, such as
        /// `GenerationError.exceededContextWindowSize`.
        static func privateErrorSummary(_ error: Error) -> String {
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
