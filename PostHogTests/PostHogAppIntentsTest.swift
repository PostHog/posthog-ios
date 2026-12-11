//
//  PostHogAppIntentsTest.swift
//  PostHogTests
//

#if canImport(AppIntents)
    import AppIntents
    import Foundation
    @testable import PostHog
    import Testing

    @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
    private struct OpenNoteIntent: AppIntent {
        static let title: LocalizedStringResource = "Open Note"
        static let persistentIdentifier = "open_note"

        func perform() async throws -> some IntentResult {
            .result()
        }
    }

    private struct SyncError: Error {}

    @Suite("App Intents capture", .serialized, .resetsGlobalState)
    final class PostHogAppIntentsTest {
        private let server: MockPostHogServer

        init() {
            deleteSafely(applicationSupportDirectoryURL())
            server = MockPostHogServer()
            server.start(batchCount: 1)
        }

        deinit {
            server.stop()
        }

        private func makeSDK() -> PostHogSDK {
            let config = PostHogConfig(projectToken: "phc_intents_\(UUID().uuidString)", host: "http://localhost:9001")
            config.flushAt = 10
            config.preloadFeatureFlags = false
            config.sendFeatureFlagEvent = false
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.captureApplicationLifecycleEvents = false
            server.batchProjectToken = config.projectToken
            return PostHogSDK.with(config)
        }

        @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
        @Test("a successful run is sent right away and returns the body's result")
        func capturesSuccess() async throws {
            let sut = makeSDK()
            defer { sut.close() }

            let result = await sut.captureAppIntent(OpenNoteIntent()) { 42 }

            #expect(result == 42)
            let event = try #require(try await getServerEvents(server).first)
            #expect(event.event == "$app_action_invoked")
            #expect(event.properties["$app_action_surface"] as? String == "app_intent")
            #expect(event.properties["$app_action_name"] as? String == "open_note")
            #expect(event.properties["$app_action_title"] as? String == "Open Note")
            #expect(event.properties["$app_action_outcome"] as? String == "success")
            #expect(event.properties["$app_action_is_error"] as? Bool == false)
            #expect(event.properties["$app_action_duration_ms"] is Int)
            #expect(event.properties["$app_action_process"] as? String == "app")
            #expect(event.properties["$app_action_error_type"] == nil)
            #expect(event.properties["$app_action_parameters"] == nil)
        }

        @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
        @Test("a thrown error is rethrown unchanged and recorded by type")
        func capturesError() async throws {
            let sut = makeSDK()
            defer { sut.close() }

            await #expect(throws: SyncError.self) {
                try await sut.captureAppIntent(OpenNoteIntent()) { throw SyncError() }
            }

            let event = try #require(try await getServerEvents(server).first)
            #expect(event.properties["$app_action_outcome"] as? String == "error")
            #expect(event.properties["$app_action_is_error"] as? Bool == true)
            #expect(event.properties["$app_action_error_type"] as? String == "SyncError")
        }

        @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
        @Test("a cancellation is rethrown and recorded as cancelled, not as an error")
        func capturesCancellation() async throws {
            let sut = makeSDK()
            defer { sut.close() }

            await #expect(throws: CancellationError.self) {
                try await sut.captureAppIntent(OpenNoteIntent()) { throw CancellationError() }
            }

            let event = try #require(try await getServerEvents(server).first)
            #expect(event.properties["$app_action_outcome"] as? String == "cancelled")
            #expect(event.properties["$app_action_is_error"] as? Bool == false)
            #expect(event.properties["$app_action_error_type"] == nil)
        }

        @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
        @Test("Apple's AppIntentErrors and NSErrors get readable error types", arguments: [
            (AppIntentError.PermissionRequired.siri as Error, "permission_required_siri"),
            (AppIntentError.Unrecoverable.entityNotFound as Error, "entity_not_found"),
            (NSError(domain: NSURLErrorDomain, code: -1009) as Error, "NSURLErrorDomain:-1009"),
        ])
        func labelsKnownErrors(error: Error, label: String) async throws {
            let sut = makeSDK()
            defer { sut.close() }

            await #expect(throws: (any Error).self) {
                try await sut.captureAppIntent(OpenNoteIntent()) { throw error }
            }

            let event = try #require(try await getServerEvents(server).first)
            #expect(event.properties["$app_action_error_type"] as? String == label)
        }

        @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
        @Test("the body still runs and returns when the SDK is closed")
        func runsBodyWhenClosed() async {
            let sut = makeSDK()
            sut.close()

            let result = await sut.captureAppIntent(OpenNoteIntent()) { 42 }

            #expect(result == 42)
            #expect(server.batchRequests.isEmpty)
        }

        @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
        @Test("parameters are sent only when passed")
        func capturesOptInParameters() async throws {
            let sut = makeSDK()
            defer { sut.close() }

            await sut.captureAppIntent(OpenNoteIntent(), parameters: ["note_id": "n1"]) {}

            let event = try #require(try await getServerEvents(server).first)
            #expect(event.properties["$app_action_parameters"] as? [String: String] == ["note_id": "n1"])
        }
    }
#endif
