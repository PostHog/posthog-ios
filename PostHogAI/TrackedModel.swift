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
        var executorConfiguration: TrackedExecutor<Base>.Configuration {
            .init(base: base.executorConfiguration, tracker: tracker)
        }
    }

    @available(iOS 27.0, macOS 27.0, visionOS 27.0, watchOS 27.0, *)
    @available(tvOS, unavailable)
    struct TrackedExecutor<Base: LanguageModel>: LanguageModelExecutor {
        typealias Model = TrackedModel<Base>

        /// The base model's configuration, plus the tracker to tell when creating the executor fails.
        /// Equal when the base configurations are, so the framework treats it as the base would.
        struct Configuration: Hashable, Sendable {
            let base: Base.Executor.Configuration
            let tracker: PostHogAITracker

            static func == (lhs: Self, rhs: Self) -> Bool {
                lhs.base == rhs.base
            }

            func hash(into hasher: inout Hasher) {
                hasher.combine(base)
            }
        }

        private let base: Base.Executor

        init(configuration: Configuration) throws {
            do {
                base = try Base.Executor(configuration: configuration.base)
            } catch {
                configuration.tracker.recordError(error, promptId: nil)
                throw error
            }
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
            var firstCallPrompt: String?
            if let last = request.transcript.last, case .prompt = last { firstCallPrompt = last.id }
            model.tracker.callStarted(promptId: firstCallPrompt)
            defer { model.tracker.callFinished() }
            do {
                try await base.respond(to: request, model: model.base, streamingInto: channel)
            } catch {
                let prompt = request.transcript.last { if case .prompt = $0 { true } else { false } }
                model.tracker.recordError(error, promptId: prompt?.id)
                throw error
            }
        }
    }
#endif
