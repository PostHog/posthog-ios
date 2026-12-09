//
//  LanguageModelSession+PostHog.swift
//  PostHogAI
//

// Needs the iOS 27 SDK (FoundationModels 2.0, Swift 6.4): LanguageModel and session usage are new
// there. The compiler check alone isn't enough: Swift 6.4 can be paired with an older SDK.
#if canImport(FoundationModels, _version: 2.0) && compiler(>=6.4) && !os(tvOS)
    import FoundationModels
    import PostHog

    /// Initializers that capture a session's turns and tool calls as PostHog AI observability events.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    public extension LanguageModelSession {
        /// Creates a session whose turns are captured as PostHog AI observability events.
        ///
        /// Pass `postHog:` to an initializer you'd use anyway, then use the session as usual:
        ///
        /// ```swift
        /// let session = LanguageModelSession(tools: [WeatherTool()], instructions: "Be brief.", postHog: .shared)
        /// let reply = try await session.respond(to: prompt)
        /// ```
        ///
        /// Each turn, from a prompt to the model's answer, is sent as one `$ai_generation` event with
        /// the turn's tokens (including every model call in a tool loop), latency, time to first token,
        /// the tools it called and, when it fails, the error. Each tool call is also sent as an
        /// `$ai_span` event with its arguments, result and latency, and marked as an error when it
        /// fails; the tool's error itself is thrown to your app unchanged. Tools are passed to the
        /// session as they are, so a `ToolCallError` names your own tool. Each turn is its own trace, and all of a
        /// session's events share one `$ai_session_id`, so a conversation shows as one session in
        /// LLM analytics. Events are sent with
        /// `PostHogSDK.captureAi`, so they go through your `beforeSend` hooks.
        ///
        /// Events are captured shortly after each turn ends. Don't send a new prompt while the session
        /// is still responding: the framework rejects it.
        ///
        /// - Parameters:
        ///   - model: The model to use. Defaults to Apple's on-device model.
        ///   - tools: Tools the model can call.
        ///   - instructions: Instructions for the model.
        ///   - postHog: The SDK instance that captures the events, usually `.shared`.
        ///   - postHogPrivacyMode: When `true`, prompts, responses, tool arguments and tool results are
        ///     left out, and an error is reported without its description, which can contain the
        ///     prompt: by its type and enum case, or an `NSError` by its domain and code. Defaults to
        ///     `false`: send them only with your users' consent.
        ///   - postHogProperties: Properties to add to every event from this session, such as
        ///     `["feature": "chat"]`. They override the built-in ones.
        ///   - postHogSessionId: The `$ai_session_id` that groups this session's turns. Defaults to a
        ///     new ID for each session. Pass the same ID to several sessions, such as one restored from
        ///     a transcript, to show them as one conversation.
        ///   - postHogModelOverride: The model name to report. Defaults to `"apple-foundation-model"`
        ///     for Apple's on-device model and `"apple-private-cloud-compute"` for Private Cloud
        ///     Compute. Set it for other models: PostHog uses it to look up pricing.
        ///   - postHogProviderOverride: The provider to report. Defaults to `"apple"` for Apple's
        ///     models.
        convenience init(
            model: some LanguageModel = SystemLanguageModel.default,
            tools: [any Tool] = [],
            instructions: Instructions? = nil,
            postHog: PostHogSDK,
            postHogPrivacyMode: Bool = false,
            postHogProperties: [String: Any]? = nil,
            postHogSessionId: String? = nil,
            postHogModelOverride: String? = nil,
            postHogProviderOverride: String? = nil
        ) {
            let tracker = PostHogAITracker(model: model, postHog: postHog, privacyMode: postHogPrivacyMode,
                                           properties: postHogProperties, sessionId: postHogSessionId,
                                           modelOverride: postHogModelOverride, providerOverride: postHogProviderOverride)
            self.init(model: TrackedModel(base: model, tracker: tracker), tools: tools, instructions: instructions)
            tracker.watch(self)
        }

        /// Creates a session whose turns are captured as PostHog AI observability events, with
        /// instructions given as a string.
        ///
        /// See the initializer that takes `instructions: Instructions?` for what's captured and what
        /// each parameter does.
        @_disfavoredOverload
        convenience init(
            model: some LanguageModel = SystemLanguageModel.default,
            tools: [any Tool] = [],
            instructions: String? = nil,
            postHog: PostHogSDK,
            postHogPrivacyMode: Bool = false,
            postHogProperties: [String: Any]? = nil,
            postHogSessionId: String? = nil,
            postHogModelOverride: String? = nil,
            postHogProviderOverride: String? = nil
        ) {
            let tracker = PostHogAITracker(model: model, postHog: postHog, privacyMode: postHogPrivacyMode,
                                           properties: postHogProperties, sessionId: postHogSessionId,
                                           modelOverride: postHogModelOverride, providerOverride: postHogProviderOverride)
            self.init(model: TrackedModel(base: model, tracker: tracker), tools: tools, instructions: instructions)
            tracker.watch(self)
        }

        /// Creates a session whose turns are captured as PostHog AI observability events, with
        /// instructions built by a closure. The PostHog parameters come before the closure, so it can
        /// trail the call.
        ///
        /// See the initializer that takes `instructions: Instructions?` for what's captured and what
        /// each parameter does.
        convenience init<Failure>(
            model: some LanguageModel = SystemLanguageModel.default,
            tools: [any Tool] = [],
            postHog: PostHogSDK,
            postHogPrivacyMode: Bool = false,
            postHogProperties: [String: Any]? = nil,
            postHogSessionId: String? = nil,
            postHogModelOverride: String? = nil,
            postHogProviderOverride: String? = nil,
            @InstructionsBuilder instructions: () throws(Failure) -> Instructions
        ) throws(Failure) where Failure: Swift.Error {
            let tracker = PostHogAITracker(model: model, postHog: postHog, privacyMode: postHogPrivacyMode,
                                           properties: postHogProperties, sessionId: postHogSessionId,
                                           modelOverride: postHogModelOverride, providerOverride: postHogProviderOverride)
            try self.init(model: TrackedModel(base: model, tracker: tracker), tools: tools, instructions: instructions)
            tracker.watch(self)
        }

        /// Creates a session that continues a saved conversation and captures its new turns as PostHog
        /// AI observability events. Turns already in `transcript` aren't captured again.
        ///
        /// See the initializer that takes `instructions: Instructions?` for what's captured and what
        /// each parameter does.
        convenience init(
            model: some LanguageModel = SystemLanguageModel.default,
            tools: [any Tool] = [],
            transcript: Transcript,
            postHog: PostHogSDK,
            postHogPrivacyMode: Bool = false,
            postHogProperties: [String: Any]? = nil,
            postHogSessionId: String? = nil,
            postHogModelOverride: String? = nil,
            postHogProviderOverride: String? = nil
        ) {
            let tracker = PostHogAITracker(model: model, postHog: postHog, privacyMode: postHogPrivacyMode,
                                           properties: postHogProperties, sessionId: postHogSessionId,
                                           modelOverride: postHogModelOverride, providerOverride: postHogProviderOverride)
            self.init(model: TrackedModel(base: model, tracker: tracker), tools: tools, transcript: transcript)
            tracker.watch(self)
        }
    }
#endif
