//
//  TrackedModel.swift
//  PostHogAI
//

#if canImport(FoundationModels, _version: 2.0) && compiler(>=6.4) && !os(tvOS)
    import FoundationModels

    /// Runs `Base` unchanged and tells the tracker when a turn's first model call starts and when a
    /// model call fails. A failed turn is removed from the session's transcript, so this is the only
    /// place its error can be seen.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    struct TrackedModel<Base: LanguageModel>: LanguageModel {
        typealias Executor = TrackedExecutor<Base>

        let base: Base
        let tracker: PostHogAITracker

        var capabilities: LanguageModelCapabilities { base.capabilities }
        var executorConfiguration: TrackedExecutor<Base>.Configuration { .init(base: base.executorConfiguration) }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    struct TrackedExecutor<Base: LanguageModel>: LanguageModelExecutor {
        typealias Model = TrackedModel<Base>

        struct Configuration: Hashable, Sendable {
            let base: Base.Executor.Configuration
        }

        private let base: Base.Executor

        init(configuration: Configuration) throws {
            base = try Base.Executor(configuration: configuration.base)
        }

        func prewarm(model: TrackedModel<Base>, transcript: Transcript) {
            base.prewarm(model: model.base, transcript: transcript)
        }

        nonisolated(nonsending) func respond(
            to request: LanguageModelExecutorGenerationRequest,
            model: TrackedModel<Base>,
            streamingInto channel: LanguageModelExecutorGenerationChannel
        ) async throws {
            // A turn's first model call ends with its prompt; later calls in a tool loop end with
            // tool output.
            model.tracker.callStarted()
            defer { model.tracker.callFinished() }
            if let last = request.transcript.last, case .prompt = last {
                model.tracker.turnStarted(promptId: last.id)
            }
            do {
                try await base.respond(to: request, model: model.base, streamingInto: channel)
            } catch {
                model.tracker.recordError(error)
                throw error
            }
        }
    }

    /// Runs `Base` unchanged and captures each call as an `$ai_span` event.
    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    struct TrackedTool<Base: Tool>: Tool {
        typealias Arguments = Base.Arguments
        typealias Output = Base.Output

        let base: Base
        let tracker: PostHogAITracker

        var name: String { base.name }
        var description: String { base.description }
        var parameters: GenerationSchema { base.parameters }
        var includesSchemaInInstructions: Bool { base.includesSchemaInInstructions }

        @concurrent func call(arguments: Arguments) async throws -> Output {
            tracker.callStarted()
            defer { tracker.callFinished() }
            let call = tracker.toolStarted(name: name)
            do {
                let output = try await base.call(arguments: arguments)
                tracker.toolFinished(call, arguments: arguments, output: output, error: nil)
                return output
            } catch {
                tracker.recordError(error)
                tracker.toolFinished(call, arguments: arguments, output: nil, error: error)
                throw error
            }
        }
    }
#endif
