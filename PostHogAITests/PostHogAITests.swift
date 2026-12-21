//
//  PostHogAITests.swift
//  PostHogAITests
//

#if canImport(FoundationModels, _version: 2.0) && compiler(>=6.4) && !os(tvOS)
    import Foundation
    import FoundationModels
    import OHHTTPStubs
    import OHHTTPStubsSwift
    import PostHog
    @testable import PostHogAI
    import Testing

    @Suite(.serialized) struct PostHogAITests {
        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A tool-loop turn is one generation with every model call's tokens, plus a span for the tool")
        func toolLoopTurn() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [Temperature()], instructions: "Use the tool.",
                                               postHog: sdk, postHogModelOverride: "fake", postHogProviderOverride: "test")

            let response = try await session.respond(to: "Temperature in Lisbon?")

            // Two model calls: 40 + 12 input, 6 + 3 output. Response.usage only has the second.
            #expect(response.usage.input.totalTokenCount == 12)
            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_input_tokens"] as? Int == 52)
            #expect(generation["$ai_output_tokens"] as? Int == 9)
            #expect(generation["$ai_cache_read_input_tokens"] as? Int == 4)
            #expect(generation["$ai_cache_reporting_exclusive"] as? Bool == false)
            #expect(generation["$ai_reasoning_tokens"] as? Int == 1)
            #expect(generation["$ai_model"] as? String == "fake")
            #expect(generation["$ai_provider"] as? String == "test")
            #expect(generation["$ai_latency"] is Double)
            #expect(generation["$ai_time_to_first_token"] is Double)
            #expect(generation["$ai_tools_called"] as? String == "getTemperature")
            #expect(generation["$ai_tool_call_count"] as? Int == 1)
            #expect(generation["$ai_is_error"] == nil)
            let tool = try #require((generation["$ai_tools"] as? [[String: Any]])?.first)
            let function = try #require(tool["function"] as? [String: Any])
            #expect(function["name"] as? String == "getTemperature")
            #expect((function["parameters"] as? [String: Any])?["required"] as? [String] == ["city"])

            let span = try await events.wait(for: "$ai_span")
            #expect(span["$ai_span_name"] as? String == "getTemperature")
            #expect(span["$ai_span_type"] as? String == "tool")
            #expect(span["$ai_latency"] is Double)
            #expect(span["$ai_trace_id"] as? String == generation["$ai_trace_id"] as? String)
            #expect(span["$ai_session_id"] as? String == generation["$ai_session_id"] as? String)
            #expect(span["$ai_parent_id"] as? String == generation["$ai_span_id"] as? String)
            #expect(span["$ai_is_error"] == nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Privacy mode leaves out messages, tool arguments and tool results")
        func privacyMode() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [Temperature()], instructions: "Use the tool.",
                                               postHog: sdk, postHogPrivacyMode: true)

            _ = try await session.respond(to: "Secret")

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_input"] == nil)
            #expect(generation["$ai_output_choices"] == nil)
            #expect(generation["$ai_input_tokens"] as? Int == 52)
            let span = try await events.wait(for: "$ai_span")
            #expect(span["$ai_input_state"] == nil)
            #expect(span["$ai_output_state"] == nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("By default, input is the conversation up to the prompt and output is what the turn added")
        func messages() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [Temperature()], instructions: "Use the tool.", postHog: sdk)

            _ = try await session.respond(to: "Temperature in Lisbon?")

            let generation = try await events.wait(for: "$ai_generation")
            let input = try #require(generation["$ai_input"] as? [[String: Any]])
            #expect(input.map { $0["role"] as? String } == ["system", "user"])
            #expect(input.last?["content"] as? String == "Temperature in Lisbon?")
            let output = try #require(generation["$ai_output_choices"] as? [[String: Any]])
            #expect(output.map { $0["role"] as? String } == ["assistant", "tool", "assistant"])
            #expect(output[1]["tool_call_id"] as? String == "call-1")
            #expect(output.last?["content"] as? String == "It is fine.")
            let span = try await events.wait(for: "$ai_span")
            #expect((span["$ai_input_state"] as? String)?.contains("Lisbon") == true)
            #expect(span["$ai_output_state"] as? String == "21")
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Back-to-back turns are separate traces in one session, each with its own tokens")
        func backToBackTurns() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [Temperature()], instructions: "Use the tool.",
                                               postHog: sdk, postHogPrivacyMode: false)

            _ = try await session.respond(to: "Temperature in Lisbon?")
            _ = try await session.respond(to: "And Porto?")

            let generations = try await events.wait(for: "$ai_generation", count: 2)
            #expect(generations.map { $0["$ai_input_tokens"] as? Int } == [52, 12])
            #expect(generations[0]["$ai_trace_id"] as? String != generations[1]["$ai_trace_id"] as? String)
            #expect(generations[0]["$ai_session_id"] as? String == generations[1]["$ai_session_id"] as? String)
            #expect(generations[0]["$ai_span_id"] as? String != generations[1]["$ai_span_id"] as? String)
            let input = try #require(generations[1]["$ai_input"] as? [[String: Any]])
            #expect(input.last?["content"] as? String == "And Porto?")
            #expect(input.count == 6)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A streamed turn reports the time to its first token")
        func streamingTimeToFirstToken() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: StreamModel(), postHog: sdk)

            for try await _ in session.streamResponse(to: "Hi") {}

            let generation = try await events.wait(for: "$ai_generation")
            let firstToken = try #require(generation["$ai_time_to_first_token"] as? Double)
            let latency = try #require(generation["$ai_latency"] as? Double)
            // The model waits 50 ms before its first chunk, then streams for about 40 ms more.
            #expect(firstToken >= 0.04)
            #expect(firstToken < latency)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("In privacy mode, a model error is reported with its type, even though the framework removes the failed turn")
        func modelError() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: ThrowingModel(), postHog: sdk, postHogPrivacyMode: true)

            await #expect(throws: ProviderRefused.self) { try await session.respond(to: "Hi") }

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_is_error"] as? Bool == true)
            #expect(generation["$ai_error"] as? String == "ProviderRefused")
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("By default, a model error is reported with its full description")
        func modelErrorDescription() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: ThrowingModel(), postHog: sdk)

            await #expect(throws: ProviderRefused.self) { try await session.respond(to: "Hi") }

            let generation = try await events.wait(for: "$ai_generation")
            #expect((generation["$ai_error"] as? String)?.contains("prompt echoed") == true)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A tool error marks the span and the generation as errors, and reaches the app as the framework threw it")
        func toolError() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [BrokenTemperature()], postHog: sdk,
                                               postHogPrivacyMode: true)

            let thrown = await #expect(throws: LanguageModelSession.ToolCallError.self) {
                try await session.respond(to: "Temperature in Lisbon?")
            }
            // The app's own tool, not a PostHog wrapper around it.
            #expect(thrown?.tool is BrokenTemperature)
            #expect(thrown?.underlyingError is BrokenTemperature.Down)

            let span = try await events.wait(for: "$ai_span")
            #expect(span["$ai_span_name"] as? String == "getTemperature")
            #expect(span["$ai_is_error"] as? Bool == true)
            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_is_error"] as? Bool == true)
            #expect(span["$ai_parent_id"] as? String == generation["$ai_span_id"] as? String)
            #expect(generation["$ai_tools_called"] as? String == "getTemperature")
            // The model call that asked for the tool still used tokens.
            #expect(generation["$ai_input_tokens"] as? Int == 40)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Session properties and session ID go on every event, and properties override the built-in ones")
        func propertiesAndSessionId() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [Temperature()], postHog: sdk,
                                               postHogProperties: ["feature": "chat", "$ai_model": "custom"],
                                               postHogSessionId: "conversation-1")

            _ = try await session.respond(to: "Temperature in Lisbon?")

            let generation = try await events.wait(for: "$ai_generation")
            let span = try await events.wait(for: "$ai_span")
            for event in [generation, span] {
                #expect(event["feature"] as? String == "chat")
                #expect(event["$ai_session_id"] as? String == "conversation-1")
            }
            #expect(generation["$ai_model"] as? String == "custom")
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A session restored from a transcript captures only its new turns")
        func restoredTranscript() async throws {
            let earlier = LanguageModelSession(model: FakeModel())
            _ = try await earlier.respond(to: "First")

            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), transcript: earlier.transcript, postHog: sdk, postHogPrivacyMode: false)
            _ = try await session.respond(to: "Second")

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_input_tokens"] as? Int == 12)
            let input = try #require(generation["$ai_input"] as? [[String: Any]])
            #expect(input.map { $0["role"] as? String } == ["user", "assistant", "user"])
            try await Task.sleep(for: .milliseconds(100))
            #expect(events.all(named: "$ai_generation").count == 1)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("String and builder instructions work too")
        func otherInitializers() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let fromString = LanguageModelSession(model: FakeModel(), instructions: "Be brief.", postHog: sdk, postHogPrivacyMode: false)
            let fromBuilder = LanguageModelSession(model: FakeModel(), postHog: sdk, postHogPrivacyMode: false) {
                "Be brief."
            }

            _ = try await fromString.respond(to: "Hi")
            _ = try await fromBuilder.respond(to: "Hi")

            for generation in try await events.wait(for: "$ai_generation", count: 2) {
                let input = try #require(generation["$ai_input"] as? [[String: Any]])
                #expect(input.first?["content"] as? String == "Be brief.")
            }
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Generation options become model parameters")
        func modelParameters() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), postHog: sdk)

            _ = try await session.respond(to: "Hi", options: GenerationOptions(temperature: 0.3, maximumResponseTokens: 50))

            let generation = try await events.wait(for: "$ai_generation")
            let params = try #require(generation["$ai_model_parameters"] as? [String: Any])
            #expect(params["temperature"] as? Double == 0.3)
            #expect(params["max_tokens"] as? Int == 50)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Apple's models get their PostHog names, and other models fall back to their type name")
        func defaultNames() {
            let apple = PostHogAITracker.defaultNames(for: SystemLanguageModel.default)
            #expect(apple.model == "apple-foundation-model")
            #expect(apple.provider == "apple")
            let other = PostHogAITracker.defaultNames(for: FakeModel())
            #expect(other.model == "FakeModel")
            #expect(other.provider == nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A turn is captured even when the app lets go of the session as soon as the call returns")
        func sessionReleasedRightAfterTurn() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            do {
                let session = LanguageModelSession(model: StreamModel(), postHog: sdk, postHogProperties: ["n": 1])
                for try await _ in session.streamResponse(to: "Hi") {}
            }
            do {
                let session = LanguageModelSession(model: ThrowingModel(), postHog: sdk, postHogPrivacyMode: true,
                                                   postHogProperties: ["n": 2])
                _ = try? await session.respond(to: "Hi")
            }
            do {
                let session = LanguageModelSession(model: FakeModel(), tools: [BrokenTemperature()], postHog: sdk,
                                                   postHogPrivacyMode: true, postHogProperties: ["n": 3])
                _ = try? await session.respond(to: "Temperature in Lisbon?")
            }

            // Each session sends its events on its own, so they can arrive in any order.
            let generations = try await events.wait(for: "$ai_generation", count: 3)
                .sorted { ($0["n"] as? Int ?? 0) < ($1["n"] as? Int ?? 0) }
            #expect(generations.map { $0["$ai_error"] as? String } == [nil, "ProviderRefused", nil])
            #expect(generations.map { $0["$ai_is_error"] as? Bool } == [nil, true, true])
            #expect(generations.map { $0["$ai_input_tokens"] as? Int } == [5, 0, 40])
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A prompt the session rejects while it's still responding doesn't end the running turn")
        func rejectedConcurrentPrompt() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: StreamModel(), postHog: sdk)

            let first = Task { try await session.respond(to: "Hi") }
            try await Task.sleep(for: .milliseconds(20))
            await #expect(throws: (any Error).self) { try await session.respond(to: "Second") }
            _ = try await first.value

            let generation = try await events.wait(for: "$ai_generation")
            try await Task.sleep(for: .milliseconds(700))
            let all = events.all(named: "$ai_generation")
            // Each turn's input, tokens and output, to tell apart how the framework rejected the prompt.
            let seen = all.map { event in
                let input = (event["$ai_input"] as? [[String: Any]])?.compactMap { $0["content"] as? String } ?? []
                let output = (event["$ai_output_choices"] as? [[String: Any]])?.compactMap { $0["content"] as? String } ?? []
                return "input=\(input) tokens=\(event["$ai_input_tokens"] ?? "-")/\(event["$ai_output_tokens"] ?? "-") output=\(output)"
            }
            #expect(generation["$ai_input_tokens"] as? Int == 5, "\(seen)")
            #expect(generation["$ai_output_tokens"] as? Int == 4)
            #expect(generation["$ai_is_error"] == nil)
            #expect(all.count == 1, "\(seen)")
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A rejected prompt that the framework adds to the transcript and removes again isn't a turn")
        func rejectedPromptInTranscript() async throws {
            // What macOS 27.0 does: the rejected prompt is appended while the first turn runs, then removed.
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let tracker = PostHogAITracker(model: FakeModel(), postHog: sdk, privacyMode: false, properties: nil,
                                           sessionId: nil, modelOverride: nil, providerOverride: nil)
            func prompt(_ text: String) -> Transcript.Entry {
                .prompt(Transcript.Prompt(segments: [.text(.init(content: text))]))
            }
            let first = prompt("Hi")
            let second = prompt("Second")
            let answer = Transcript.Entry.response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: "It is fine."))]))
            var tokens = PostHogAITracker.TokenCounts()
            tracker.update(responding: true, entries: [first], tokens: tokens, now: .now)
            tracker.update(responding: true, entries: [first, second], tokens: tokens, now: .now)
            tracker.update(responding: true, entries: [first], tokens: tokens, now: .now)
            tokens.input = 5
            tokens.output = 4
            tracker.update(responding: false, entries: [first, answer], tokens: tokens, now: .now)

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_input_tokens"] as? Int == 5)
            #expect(generation["$ai_output_tokens"] as? Int == 4)
            #expect(generation["$ai_is_error"] == nil)
            #expect((generation["$ai_input"] as? [[String: Any]])?.compactMap { $0["content"] as? String } == ["Hi"])
            #expect((generation["$ai_output_choices"] as? [[String: Any]])?.compactMap { $0["content"] as? String } == ["It is fine."])
            try await Task.sleep(for: .milliseconds(200))
            #expect(events.all(named: "$ai_generation").count == 1)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A prompt the session rejects while a tool runs doesn't end the running turn")
        func rejectedPromptDuringTool() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [SlowTemperature()], postHog: sdk)

            let first = Task { try await session.respond(to: "Temperature in Lisbon?") }
            try await Task.sleep(for: .milliseconds(120))
            await #expect(throws: (any Error).self) { try await session.respond(to: "Second") }
            _ = try await first.value

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_input_tokens"] as? Int == 52)
            #expect(generation["$ai_is_error"] == nil)
            #expect((generation["$ai_output_choices"] as? [[String: Any]])?.last?["content"] as? String == "It is fine.")
            try await Task.sleep(for: .milliseconds(500))
            #expect(events.all(named: "$ai_generation").count == 1)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A tool error is captured when the app keeps the transcript on errors")
        func toolErrorWithTranscriptKept() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [BrokenTemperature()], postHog: sdk)
            session.transcriptErrorHandlingPolicy = .preserveTranscript

            await #expect(throws: LanguageModelSession.ToolCallError.self) {
                try await session.respond(to: "Temperature in Lisbon?")
            }

            let span = try await events.wait(for: "$ai_span", count: 1, seconds: 4)[0]
            #expect(span["$ai_is_error"] as? Bool == true)
            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_is_error"] as? Bool == true)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A prompt sent right after a kept tool error is its own turn")
        func promptAfterKeptToolError() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), tools: [BrokenTemperature()], postHog: sdk)
            session.transcriptErrorHandlingPolicy = .preserveTranscript

            await #expect(throws: LanguageModelSession.ToolCallError.self) {
                try await session.respond(to: "Temperature in Lisbon?")
            }
            _ = try await session.respond(to: "Second")

            let generations = try await events.wait(for: "$ai_generation", count: 2)
            #expect(generations.map { $0["$ai_input_tokens"] as? Int } == [40, 12])
            #expect(generations.map { $0["$ai_is_error"] as? Bool } == [true, nil])
            let lastInput = generations.map { ($0["$ai_input"] as? [[String: Any]])?.last?["content"] as? String }
            #expect(lastInput == ["Temperature in Lisbon?", "Second"])
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Replacing the transcript, before or between turns, doesn't capture its history as turns",
              arguments: [false, true])
        func replacedTranscript(firstTurn: Bool) async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: StreamModel(), postHog: sdk)
            if firstTurn {
                _ = try await session.respond(to: "Hi")
                _ = try await events.wait(for: "$ai_generation")
            }
            let history = (1 ... 3).flatMap { index -> [Transcript.Entry] in
                [.prompt(Transcript.Prompt(segments: [.text(.init(content: "Old \(index)"))])),
                 .response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: "Answer \(index)"))]))]
            }

            session.transcript = Transcript(entries: history)
            _ = try await session.respond(to: "New")

            let count = firstTurn ? 2 : 1
            let generations = try await events.wait(for: "$ai_generation", count: count)
            #expect(generations.map { $0["$ai_input_tokens"] as? Int } == Array(repeating: 5, count: count))
            try await Task.sleep(for: .milliseconds(300))
            #expect(events.all(named: "$ai_generation").count == count)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Quick turns on a model that reports no tokens are each captured, and the session is released")
        func modelWithoutTokens() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            weak var released: LanguageModelSession?
            do {
                let session = LanguageModelSession(model: SilentModel(), postHog: sdk)
                released = session
                _ = try await session.respond(to: "One")
                try await Task.sleep(for: .milliseconds(100))
                _ = try await session.respond(to: "Two")
            }

            _ = try await events.wait(for: "$ai_generation", count: 2)
            try await Task.sleep(for: .milliseconds(700))
            #expect(released == nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("An error creating the model's executor is reported")
        func executorError() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: UnloadableModel(), postHog: sdk, postHogPrivacyMode: true)

            await #expect(throws: (any Error).self) { try await session.respond(to: "Hi") }

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_is_error"] as? Bool == true)
            #expect(generation["$ai_error"] as? String == "LoadFailed")
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A turn's events are dropped if another user is identified or the user opts in mid-turn")
        func userChangesMidTurn() async throws {
            for change in ["identify", "optIn"] {
                let (sdk, events) = makeSDK()
                defer { sdk.close() }
                sdk.reset()
                sdk.identify("user-a")
                if change == "optIn" { sdk.optOut() }
                let session = LanguageModelSession(model: FakeModel(), tools: [SlowTemperature()], postHog: sdk)

                let turn = Task { try await session.respond(to: "Temperature in Lisbon?") }
                try await Task.sleep(for: .milliseconds(120))
                if change == "optIn" {
                    sdk.optIn()
                } else {
                    sdk.reset()
                    sdk.identify("user-b")
                }
                _ = try await turn.value
                _ = try await session.respond(to: "And in Porto?")

                // The next turn is captured, the changed one isn't.
                let generation = try await events.wait(for: "$ai_generation")
                try await Task.sleep(for: .milliseconds(300))
                #expect(events.all(named: "$ai_generation").count == 1, "\(change)")
                #expect(events.all(named: "$ai_span").isEmpty, "\(change)")
                #expect((generation["$ai_input"] as? [[String: Any]])?.last?["content"] as? String == "And in Porto?")
            }
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A turn is kept when an anonymous user is identified mid-turn")
        func loginMidTurn() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            sdk.reset()
            let session = LanguageModelSession(model: FakeModel(), tools: [SlowTemperature()], postHog: sdk)

            let turn = Task { try await session.respond(to: "Temperature in Lisbon?") }
            try await Task.sleep(for: .milliseconds(120))
            sdk.identify("user-a")
            _ = try await turn.value

            _ = try await events.wait(for: "$ai_generation")
            #expect(events.all(named: "$ai_span").count == 1)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A prompt rejected while a reply streams isn't a turn")
        func rejectedPromptDuringStream() async throws {
            // macOS 27.0 appends the rejected prompt after the partial reply, then removes it.
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let tracker = PostHogAITracker(model: FakeModel(), postHog: sdk, privacyMode: false, properties: nil,
                                           sessionId: nil, modelOverride: nil, providerOverride: nil)
            func prompt(_ text: String) -> Transcript.Entry {
                .prompt(Transcript.Prompt(segments: [.text(.init(content: text))]))
            }
            // A streamed reply is one entry whose text grows.
            func reply(_ text: String) -> Transcript.Entry {
                .response(Transcript.Response(id: "reply", assetIDs: [], segments: [.text(.init(content: text))]))
            }
            let first = prompt("Hi")
            let second = prompt("Second")
            let partial = reply("It is")
            let answer = reply("It is fine.")
            var tokens = PostHogAITracker.TokenCounts()
            tracker.update(responding: true, entries: [first], tokens: tokens, now: .now)
            tracker.update(responding: true, entries: [first, partial], tokens: tokens, now: .now)
            tracker.update(responding: true, entries: [first, partial, second], tokens: tokens, now: .now)
            tracker.update(responding: true, entries: [first, partial], tokens: tokens, now: .now)
            tokens.input = 5
            tracker.update(responding: false, entries: [first, answer], tokens: tokens, now: .now)

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_is_error"] == nil)
            #expect(generation["$ai_input_tokens"] as? Int == 5)
            #expect((generation["$ai_input"] as? [[String: Any]])?.compactMap { $0["content"] as? String } == ["Hi"])
            #expect((generation["$ai_output_choices"] as? [[String: Any]])?.compactMap { $0["content"] as? String } == ["It is fine."])
            try await Task.sleep(for: .milliseconds(300))
            #expect(events.all(named: "$ai_generation").count == 1)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A turn doesn't take a later turn's error")
        func errorFromLaterTurn() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let tracker = PostHogAITracker(model: FakeModel(), postHog: sdk, privacyMode: false, properties: nil,
                                           sessionId: nil, modelOverride: nil, providerOverride: nil)
            let first = Transcript.Entry.prompt(Transcript.Prompt(segments: [.text(.init(content: "Hi"))]))
            let answer = Transcript.Entry.response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: "It is fine."))]))
            var tokens = PostHogAITracker.TokenCounts()
            tracker.update(responding: true, entries: [first], tokens: tokens, now: .now)
            // The next turn fails before the tracker has caught up with this one.
            tracker.recordError(ProviderRefused(), promptId: "later-prompt")
            tracker.waitForQueuedWork()
            tokens.input = 5
            tracker.update(responding: false, entries: [first, answer], tokens: tokens, now: .now)

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_is_error"] == nil)
            #expect(generation["$ai_error"] == nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A failed turn closed by a late next prompt keeps its input and error")
        func failedTurnClosedByLateNextPrompt() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let tracker = PostHogAITracker(model: FakeModel(), postHog: sdk, privacyMode: false, properties: nil,
                                           sessionId: nil, modelOverride: nil, providerOverride: nil)
            func prompt(_ text: String) -> Transcript.Entry {
                .prompt(Transcript.Prompt(segments: [.text(.init(content: text))]))
            }
            let first = prompt("Hi")
            let second = prompt("Second")
            let answer = Transcript.Entry.response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: "It is fine."))]))
            var tokens = PostHogAITracker.TokenCounts()
            tracker.update(responding: true, entries: [first], tokens: tokens, now: .now)
            tracker.recordError(ProviderRefused(), promptId: first.id)
            tracker.waitForQueuedWork()
            // The framework rolls the failed turn back; the session change is reported late, with the next prompt.
            tracker.update(responding: true, entries: [], tokens: tokens, now: .now)
            tracker.update(responding: true, entries: [second], tokens: tokens, now: .now)
            tokens.input = 5
            tracker.update(responding: false, entries: [second, answer], tokens: tokens, now: .now)

            let all = try await events.wait(for: "$ai_generation", count: 2)
            #expect(all.count == 2)
            let failed = try #require(all.first { ($0["$ai_is_error"] as? Bool) == true })
            #expect((failed["$ai_input"] as? [[String: Any]])?.compactMap { $0["content"] as? String } == ["Hi"])
            #expect(failed["$ai_error"] != nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A failed turn replaced by the next prompt in one update keeps its input and error")
        func failedTurnReplacedByNextPromptInOneUpdate() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let tracker = PostHogAITracker(model: FakeModel(), postHog: sdk, privacyMode: false, properties: nil,
                                           sessionId: nil, modelOverride: nil, providerOverride: nil)
            func prompt(_ text: String) -> Transcript.Entry {
                .prompt(Transcript.Prompt(segments: [.text(.init(content: text))]))
            }
            func inputs(_ event: [String: Any]) -> [String]? {
                (event["$ai_input"] as? [[String: Any]])?.compactMap { $0["content"] as? String }
            }
            let first = prompt("Hi")
            let second = prompt("Second")
            let answer = Transcript.Entry.response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: "It is fine."))]))
            var tokens = PostHogAITracker.TokenCounts()
            tracker.update(responding: true, entries: [first], tokens: tokens, now: .now)
            tracker.recordError(ProviderRefused(), promptId: first.id)
            tracker.waitForQueuedWork()
            tracker.update(responding: true, entries: [second], tokens: tokens, now: .now)
            tokens.input = 5
            tracker.update(responding: false, entries: [second, answer], tokens: tokens, now: .now)

            let all = try await events.wait(for: "$ai_generation", count: 2)
            #expect(all.count == 2)
            let failed = try #require(all.first { ($0["$ai_is_error"] as? Bool) == true })
            #expect(inputs(failed) == ["Hi"])
            #expect(failed["$ai_error"] != nil)
            let succeeded = try #require(all.first { $0["$ai_is_error"] == nil })
            #expect(inputs(succeeded) == ["Second"])
            #expect(succeeded["$ai_input_tokens"] as? Int == 5)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A failed turn that called a tool keeps its tool span when a late next prompt closes it")
        func failedToolTurnClosedByLateNextPrompt() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let source = LanguageModelSession(model: FakeModel(), tools: [Temperature()])
            _ = try await source.respond(to: "Temperature in Lisbon?")
            let transcript = Array(source.transcript)
            let promptIndex = try #require(transcript.firstIndex { if case .prompt = $0 { true } else { false } })
            let prefix = Array(transcript[..<promptIndex])
            let firstTurn = transcript[promptIndex...].filter { if case .response = $0 { false } else { true } }
            #expect(firstTurn.count == 3)
            let tracker = PostHogAITracker(model: FakeModel(), postHog: sdk, privacyMode: false, properties: nil,
                                           sessionId: nil, modelOverride: nil, providerOverride: nil)
            let second = Transcript.Entry.prompt(Transcript.Prompt(segments: [.text(.init(content: "Second"))]))
            let answer = Transcript.Entry.response(Transcript.Response(assetIDs: [], segments: [.text(.init(content: "It is fine."))]))
            var tokens = PostHogAITracker.TokenCounts()
            for count in 1 ... firstTurn.count {
                tracker.update(responding: true, entries: prefix + firstTurn[..<count], tokens: tokens, now: .now)
            }
            tracker.recordError(ProviderRefused(), promptId: transcript[promptIndex].id)
            tracker.waitForQueuedWork()
            tracker.update(responding: true, entries: prefix, tokens: tokens, now: .now)
            tracker.update(responding: true, entries: prefix + [second], tokens: tokens, now: .now)
            tokens.input = 5
            tracker.update(responding: false, entries: prefix + [second, answer], tokens: tokens, now: .now)

            let generations = try await events.wait(for: "$ai_generation", count: 2)
            let spans = try await events.wait(for: "$ai_span", count: 1)
            #expect(generations.count == 2)
            let failed = try #require(generations.first { ($0["$ai_is_error"] as? Bool) == true })
            #expect(failed["$ai_tools_called"] as? String == "getTemperature")
            #expect(failed["$ai_error"] != nil)
            #expect(spans.count == 1)
            #expect(spans.first?["$ai_parent_id"] as? String == failed["$ai_span_id"] as? String)
            #expect(spans.first?["$ai_output_state"] as? String == "21")
            let succeeded = try #require(generations.first { $0["$ai_is_error"] == nil })
            #expect(succeeded["$ai_tools_called"] == nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A session is released when the app lets go of it")
        func sessionIsReleased() async throws {
            let (sdk, _) = makeSDK()
            defer { sdk.close() }
            weak var released: LanguageModelSession?
            do {
                let session = LanguageModelSession(model: FakeModel(), postHog: sdk)
                _ = try await session.respond(to: "Hi")
                released = session
            }
            try await Task.sleep(for: .milliseconds(100))
            #expect(released == nil)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Events go to the AI endpoint")
        func usesAiLane() async throws {
            let paths = Recorder<String>()
            let stubs = stub(condition: isHost("localhost")) { request in
                paths.add(request.url?.path ?? "")
                return HTTPStubsResponse(jsonObject: [:], statusCode: 200, headers: nil)
            }
            defer { HTTPStubs.removeStub(stubs) }
            let config = PostHogConfig(projectToken: "test-token", host: "http://localhost:9001")
            config.flushAt = 1
            config.preloadFeatureFlags = false
            let sdk = PostHogSDK.with(config)
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), postHog: sdk)

            _ = try await session.respond(to: "Hi")

            for _ in 0 ..< 100 where !paths.all.contains("/i/v1/ai/events") {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(paths.all.contains("/i/v1/ai/events"))
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A session can be created and used from the main actor")
        @MainActor func mainActor() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = LanguageModelSession(model: FakeModel(), postHog: sdk)
            let response = try await session.respond(to: "Hi")
            #expect(response.content == "It is fine.")
            _ = try await events.wait(for: "$ai_generation")
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("In privacy mode, an error is named by its type and case, or its domain and code, but not its values or description",
              arguments: [
                  (Leaky.rejected(prompt: "my secret") as Error, "Leaky.rejected"),
                  (Leaky.timedOut as Error, "Leaky"),
                  (LeakyStruct(prompt: "my secret") as Error, "LeakyStruct"),
                  (NSError(domain: "Outer", code: -1, userInfo: [
                      NSLocalizedDescriptionKey: "my secret",
                      NSMultipleUnderlyingErrorsKey: [NSError(domain: "Middle", code: 1001, userInfo: [
                          NSUnderlyingErrorKey: NSError(domain: "Inner", code: 64, userInfo: [NSLocalizedDescriptionKey: "my secret"]),
                      ])],
                  ]) as Error, "Outer -1 (Inner 64)"),
                  (NSError(domain: "Outer", code: 7, userInfo: [NSLocalizedDescriptionKey: "my secret"]) as Error, "Outer 7"),
              ])
        func privateErrorSummary(error: Error, expected: String) {
            #expect(PostHogAITracker.privateErrorSummary(error) == expected)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("Back-to-back turns keep their own tokens and messages when the session's changes are reported too late")
        func turnsWithLateReports() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = makeSessionWithoutReports(tools: [Temperature()], sdk: sdk)

            _ = try await session.respond(to: "Temperature in Lisbon?")
            _ = try await session.respond(to: "And Porto?")

            let generations = try await events.wait(for: "$ai_generation", count: 2)
            #expect(generations.map { $0["$ai_input_tokens"] as? Int } == [52, 12])
            #expect(generations.map { $0["$ai_output_tokens"] as? Int } == [9, 3])
            let lastInput = generations.map { ($0["$ai_input"] as? [[String: Any]])?.last?["content"] as? String }
            #expect(lastInput == ["Temperature in Lisbon?", "And Porto?"])
            #expect(generations.allSatisfy { $0["$ai_is_error"] == nil })
            #expect(events.all(named: "$ai_span").count == 1)
        }

        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        @Test("A tool that fails at once is captured when the session's changes are reported too late")
        func toolErrorWithLateReports() async throws {
            let (sdk, events) = makeSDK()
            defer { sdk.close() }
            let session = makeSessionWithoutReports(tools: [BrokenTemperature()], sdk: sdk)

            await #expect(throws: LanguageModelSession.ToolCallError.self) {
                try await session.respond(to: "Temperature in Lisbon?")
            }

            let generation = try await events.wait(for: "$ai_generation")
            #expect(generation["$ai_is_error"] as? Bool == true)
            #expect(generation["$ai_input_tokens"] as? Int == 40)
            #expect((generation["$ai_input"] as? [[String: Any]])?.last?["content"] as? String == "Temperature in Lisbon?")
            let span = try await events.wait(for: "$ai_span")
            #expect(span["$ai_span_name"] as? String == "getTemperature")
            #expect(span["$ai_is_error"] as? Bool == true)
            #expect(span["$ai_parent_id"] as? String == generation["$ai_span_id"] as? String)
        }

        // MARK: - Helpers

        /// A tracked session whose tracker never gets the framework's change reports, the worst case
        /// of them coming late.
        @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
        private func makeSessionWithoutReports(tools: [any Tool], sdk: PostHogSDK) -> LanguageModelSession {
            let tracker = PostHogAITracker(model: FakeModel(), postHog: sdk, privacyMode: false, properties: nil,
                                           sessionId: nil, modelOverride: nil, providerOverride: nil)
            let session = LanguageModelSession(model: TrackedModel(base: FakeModel(), tracker: tracker), tools: tools)
            tracker.begin(session)
            return session
        }

        final class Recorder<Value>: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Value] = []
            func add(_ value: Value) {
                lock.withLock { values.append(value) }
            }

            var all: [Value] { lock.withLock { values } }
        }

        final class Events: @unchecked Sendable {
            let recorder = Recorder<PostHogEvent>()

            func all(named name: String) -> [[String: Any]] {
                recorder.all.filter { $0.event == name }.map(\.properties)
            }

            func wait(for name: String, count: Int, seconds: Int = 2) async throws -> [[String: Any]] {
                for _ in 0 ..< seconds * 50 {
                    let events = all(named: name)
                    if events.count >= count { return events }
                    try await Task.sleep(for: .milliseconds(20))
                }
                Issue.record("expected \(count) \(name) event(s) within \(seconds)s, got \(all(named: name).count)")
                throw CancellationError()
            }

            func wait(for name: String) async throws -> [String: Any] {
                try await wait(for: name, count: 1)[0]
            }
        }

        /// An SDK whose beforeSend records AI events and drops everything, so nothing leaves the device.
        private func makeSDK() -> (PostHogSDK, Events) {
            let events = Events()
            let config = PostHogConfig(projectToken: "test-token", host: "http://localhost:9001")
            config.setBeforeSend { event in
                if event.event.hasPrefix("$ai_") { events.recorder.add(event) }
                return nil
            }
            return (PostHogSDK.with(config), events)
        }
    }

    // MARK: - Fakes

    /// A deterministic model. With tools enabled and no tool output yet it calls `getTemperature`;
    /// otherwise it answers "It is fine.". Each call reports distinct usage so the tests can tell
    /// a turn's total from the last call's.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct FakeModel: LanguageModel {
        typealias Executor = FakeExecutor
        var capabilities: LanguageModelCapabilities { .init([.toolCalling]) }
        var executorConfiguration: FakeExecutor.Configuration { .init() }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct FakeExecutor: LanguageModelExecutor {
        typealias Model = FakeModel
        struct Configuration: Hashable, Sendable {}
        init(configuration _: Configuration) {}

        nonisolated(nonsending) func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model _: FakeModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            // Calls the tool once, for the session's first prompt.
            let hasToolOutput = request.transcript.contains { if case .toolOutput = $0 { true } else { false } }
            let prompts = request.transcript.count { if case .prompt = $0 { true } else { false } }
            if !request.enabledToolDefinitions.isEmpty, !hasToolOutput, prompts == 1 {
                await channel.send(.toolCalls(action: .toolCall(id: "call-1", name: "getTemperature",
                                                                action: .appendArguments(#"{"city":"Lisbon"}"#, tokenCount: 6))))
                await channel.send(.toolCalls(action: .updateUsage(input: .init(totalTokenCount: 40, cachedTokenCount: 0),
                                                                   output: .init(totalTokenCount: 6, reasoningTokenCount: 0))))
                return
            }
            await channel.send(.response(action: .appendText("It is fine.", tokenCount: 3)))
            await channel.send(.response(action: .updateUsage(input: .init(totalTokenCount: 12, cachedTokenCount: 4),
                                                              output: .init(totalTokenCount: 3, reasoningTokenCount: 1))))
        }
    }

    /// Waits 50 ms before its first chunk, then streams four chunks 10 ms apart.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct StreamModel: LanguageModel {
        typealias Executor = StreamExecutor
        var capabilities: LanguageModelCapabilities { .init([]) }
        var executorConfiguration: StreamExecutor.Configuration { .init() }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct StreamExecutor: LanguageModelExecutor {
        typealias Model = StreamModel
        struct Configuration: Hashable, Sendable {}
        init(configuration _: Configuration) {}

        nonisolated(nonsending) func respond(
            to _: LanguageModelExecutorGenerationRequest,
            model _: StreamModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            try await Task.sleep(for: .milliseconds(50))
            for word in ["It ", "is ", "fine", "."] {
                await channel.send(.response(action: .appendText(word, tokenCount: 1)))
                try await Task.sleep(for: .milliseconds(10))
            }
            await channel.send(.response(action: .updateUsage(input: .init(totalTokenCount: 5, cachedTokenCount: 0),
                                                              output: .init(totalTokenCount: 4, reasoningTokenCount: 0))))
        }
    }

    /// A provider error whose description carries the prompt, as provider errors often do.
    struct ProviderRefused: Error {
        let reason = "the prompt echoed back"
    }

    /// Sends part of a response, then fails like a provider rejecting the request.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct ThrowingModel: LanguageModel {
        typealias Executor = ThrowingExecutor
        var capabilities: LanguageModelCapabilities { .init([]) }
        var executorConfiguration: ThrowingExecutor.Configuration { .init() }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct ThrowingExecutor: LanguageModelExecutor {
        typealias Model = ThrowingModel
        struct Configuration: Hashable, Sendable {}
        init(configuration _: Configuration) {}

        nonisolated(nonsending) func respond(
            to _: LanguageModelExecutorGenerationRequest,
            model _: ThrowingModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            await channel.send(.response(action: .appendText("Partial", tokenCount: 1)))
            throw ProviderRefused()
        }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct Temperature: Tool {
        let name = "getTemperature"
        let description = "Returns the temperature in Celsius for a city."
        @Generable struct Arguments { @Guide(description: "City name") var city: String }
        func call(arguments _: Arguments) async throws -> String {
            "21"
        }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct SlowTemperature: Tool {
        let name = "getTemperature"
        let description = "Returns the temperature in Celsius for a city."
        @Generable struct Arguments { @Guide(description: "City name") var city: String }
        func call(arguments _: Arguments) async throws -> String {
            try await Task.sleep(for: .milliseconds(300))
            return "21"
        }
    }

    /// A model that answers slowly, without reporting any token usage.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct SilentModel: LanguageModel {
        typealias Executor = SilentExecutor
        var capabilities: LanguageModelCapabilities { .init([]) }
        var executorConfiguration: SilentExecutor.Configuration { .init() }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct SilentExecutor: LanguageModelExecutor {
        typealias Model = SilentModel
        struct Configuration: Hashable, Sendable {}
        init(configuration _: Configuration) {}

        nonisolated(nonsending) func respond(
            to _: LanguageModelExecutorGenerationRequest,
            model _: SilentModel,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            try await Task.sleep(for: .milliseconds(600))
            await channel.send(.response(action: .appendText("Fine.", tokenCount: 0)))
        }
    }

    /// A model whose executor can't be created, as when a model fails to load.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct UnloadableModel: LanguageModel {
        typealias Executor = UnloadableExecutor
        var capabilities: LanguageModelCapabilities { .init([]) }
        var executorConfiguration: UnloadableExecutor.Configuration { .init() }
    }

    struct LoadFailed: Error {}

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct UnloadableExecutor: LanguageModelExecutor {
        typealias Model = UnloadableModel
        struct Configuration: Hashable, Sendable {}
        init(configuration _: Configuration) throws {
            throw LoadFailed()
        }

        nonisolated(nonsending) func respond(
            to _: LanguageModelExecutorGenerationRequest,
            model _: UnloadableModel,
            streamingInto _: LanguageModelExecutorGenerationChannel
        ) async throws {}
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    struct BrokenTemperature: Tool {
        struct Down: Error {}
        let name = "getTemperature"
        let description = "Returns the temperature in Celsius for a city."
        @Generable struct Arguments { @Guide(description: "City name") var city: String }
        func call(arguments _: Arguments) async throws -> String {
            throw Down()
        }
    }

    /// Errors whose description carries the prompt.
    enum Leaky: Error {
        case rejected(prompt: String)
        case timedOut
    }

    struct LeakyStruct: Error {
        let prompt: String
    }
#endif
