//
//  PostHogAppIntentIsolationTests.swift
//  PostHogSwift6Tests
//

#if canImport(AppIntents)
    import AppIntents
    import Foundation
    import PostHog
    import Testing

    @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
    private struct MainActorIntent: AppIntent {
        static let title: LocalizedStringResource = "Main Actor Intent"

        @MainActor
        func perform() async throws -> some IntentResult {
            .result()
        }
    }

    /// Calls `captureAppIntent` from a main-actor `perform()` body, as a Swift 6 app would.
    @MainActor
    struct PostHogAppIntentIsolationTests {
        @MainActor final class NotesStore {
            var opened = 0
        }

        @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
        @Test func callableFromMainActorCode() async {
            let config = PostHogConfig(projectToken: "phc_swift6_\(UUID().uuidString)", host: "http://127.0.0.1:9")
            config.captureApplicationLifecycleEvents = false
            config.preloadFeatureFlags = false
            let sut = PostHogSDK.with(config)
            defer { sut.close() }
            let store = NotesStore()

            let opened = await sut.captureAppIntent(MainActorIntent()) {
                store.opened += 1
                return store.opened
            }

            #expect(opened == 1)
        }
    }
#endif
