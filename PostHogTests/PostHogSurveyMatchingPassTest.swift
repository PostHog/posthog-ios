#if !SWIFT_PACKAGE || Surveys
    import Foundation
    @_spi(PostHogInternal) @testable import PostHog
    import Testing

    extension PostHogSurveyEventsTest {
        private func matchingSurvey(_ id: String, _ properties: [String: Any] = [:]) throws -> PostHogSurvey {
            try partialResponseSurvey(enabled: true, properties: ["id": id, "start_date": 0].merging(properties) { _, new in new })
        }

        @Test("a matching pass takes the survey state lock once and reads each state file once")
        func matchingPassReadsStateOnce() throws {
            let postHog = getSut()
            defer {
                postHog.reset()
                postHog.close()
            }
            let storage = try #require(postHog.storage)
            let integration = try getSurveyIntegration(postHog)
            let surveys = try ["a", "b", "c", "d"].map { try matchingSurvey($0) }
            integration.setSurveys(surveys)
            let lock = NSLock()
            var outermostLocks = 0
            var reads: [PostHogStorage.StorageKey] = []
            storage.testOnSurveyStateLock = { lock.withLock { outermostLocks += 1 } }
            storage.testOnRead = { key in lock.withLock { reads.append(key) } }
            var matching: [PostHogSurvey] = []
            integration.getActiveMatchingSurveys { matching = $0 }
            storage.testOnSurveyStateLock = nil
            storage.testOnRead = nil
            #expect(matching.map(\.id) == ["a", "b", "c", "d"])
            lock.withLock {
                #expect(outermostLocks == 1)
                for key in [.surveySeen, .surveyProgress, .lastSeenSurveyDate] as [PostHogStorage.StorageKey] {
                    #expect(reads.filter { $0 == key }.count == 1, "\(key)")
                }
            }
            integration.uninstall(postHog)
        }

        @Test("a matching pass keeps the seen, progress and wait period rules and drops invalid progress")
        func matchingPassKeepsRules() throws {
            let postHog = getSut()
            defer {
                postHog.reset()
                postHog.close()
            }
            let storage = try #require(postHog.storage)
            let integration = try getSurveyIntegration(postHog)
            let unseen = try matchingSurvey("unseen")
            let seen = try matchingSurvey("seen")
            let resumable = try matchingSurvey("resumable")
            let invalid = try matchingSurvey("invalid")
            let waiting = try matchingSurvey("waiting", ["conditions": ["seen_survey_wait_period_in_days": 30]])
            integration.setSurveys([unseen, seen, resumable, invalid, waiting])

            let store = SurveyProgressStore(storage: storage)
            let generation = storage.withSurveyState { $0 }
            for survey in [resumable, invalid] {
                store.save(SurveyProgress(
                    resetEpoch: generation, submissionId: UUID().uuidString, questionOrder: SurveyProgress.questionOrder(for: survey)
                ), for: survey)
            }
            var records = try #require(storage.getDictionary(forKey: .surveyProgress))
            var record = try #require(records["invalid/0"] as? [String: Any])
            record["version"] = 99
            records["invalid/0"] = record
            storage.setDictionary(forKey: .surveyProgress, contents: records)
            storage.setDictionary(forKey: .surveySeen, contents: ["seenSurvey_seen": true, "seenSurvey_resumable": true, "seenSurvey_invalid": true])
            storage.setString(forKey: .lastSeenSurveyDate, contents: toISO8601String(Date()))

            var matching: [PostHogSurvey] = []
            integration.getActiveMatchingSurveys { matching = $0 }
            #expect(matching.map(\.id) == ["resumable", "unseen"])
            let remaining = storage.getDictionary(forKey: .surveyProgress)
            #expect(remaining?["invalid/0"] == nil)
            #expect(remaining?["resumable/0"] != nil)
            integration.uninstall(postHog)
        }

        @Test("concurrent matching passes and close or uninstall do not race or leak seen surveys", arguments: [false, true])
        func concurrentMatchingAndUninstall(useClose: Bool) async throws {
            let seenFlagSurvey = try matchingSurvey("seen-flagged", ["linked_flag_key": "flag-a"])
            let activeFlagSurvey = try matchingSurvey("active-flagged", ["linked_flag_key": "flag-a"])
            server.featureFlags = ["flag-a": true]
            defer { server.featureFlags = nil }
            for _ in 0 ..< 10 {
                nonisolated(unsafe) let postHog = getSut()
                defer {
                    postHog.remoteConfig?.canReloadFlagsForTesting = false
                    postHog.reset()
                    postHog.close()
                }
                let storage = try #require(postHog.storage)
                await withCheckedContinuation { continuation in
                    postHog.reloadFeatureFlags { _ in continuation.resume() }
                }
                try #require(postHog.remoteConfig?.getFeatureFlags()?["flag-a"] as? Bool == true)
                storage.setDictionary(forKey: .surveySeen, contents: ["seenSurvey_seen-flagged": true])

                PostHogSurveyIntegration.clearInstalls()
                nonisolated(unsafe) let integration = PostHogSurveyIntegration()
                postHog.addIntegration(integration)
                integration.stop()
                integration.setSurveys([seenFlagSurvey, activeFlagSurvey])

                let group = DispatchGroup()
                let start = DispatchSemaphore(value: 0)
                let queue = DispatchQueue(label: "test.surveys.uninstall.race", attributes: .concurrent)
                let leakedLock = NSLock()
                var leakedSeenSurvey = false

                for _ in 0 ..< 4 {
                    group.enter()
                    queue.async {
                        _ = start.wait(timeout: .now() + 5)
                        for _ in 0 ..< 25 {
                            integration.getActiveMatchingSurveys { matched in
                                if matched.contains(where: { $0.id == "seen-flagged" }) {
                                    leakedLock.withLock { leakedSeenSurvey = true }
                                }
                            }
                        }
                        group.leave()
                    }
                }
                group.enter()
                queue.async {
                    _ = start.wait(timeout: .now() + 5)
                    if useClose {
                        postHog.close()
                    } else {
                        integration.uninstall(postHog)
                    }
                    group.leave()
                }

                let done = AsyncLatch()
                group.notify(queue: .global()) { done.signal() }
                for _ in 0 ..< 5 {
                    start.signal()
                }
                await done.wait(timeout: 10)
                #expect(done.isSignaled)
                #expect(integration.postHog == nil)
                #expect(integration.progressStore == nil)
                #expect(!leakedLock.withLock { leakedSeenSurvey })

                var callbackCalled = false
                integration.getActiveMatchingSurveys { _ in callbackCalled = true }
                #expect(!callbackCalled)
            }
        }

        @Test("a cold-cache decode does not overwrite a newer remote config refresh")
        func coldCacheFillDoesNotOverwriteNewerRefresh() throws {
            let staleConfig: [String: Any] = [
                "surveys": [
                    [
                        "id": "stale-survey",
                        "name": "Stale Survey",
                        "type": "popover",
                        "start_date": "2025-01-01T00:00:00.000Z",
                        "questions": [[
                            "type": "open",
                            "id": "q1",
                            "question": "Old?",
                        ]],
                    ],
                    [
                        "id": "stale-event-survey",
                        "name": "Stale Event Survey",
                        "type": "popover",
                        "start_date": "2025-01-01T00:00:00.000Z",
                        "questions": [[
                            "type": "open",
                            "id": "q1",
                            "question": "Old event?",
                        ]],
                        "conditions": [
                            "events": ["values": [["name": "old_event"]]],
                            "cancel_events": ["values": [["name": "old_cancel"]]],
                        ],
                    ],
                ],
            ]
            let freshConfig: [String: Any] = [
                "surveys": [
                    [
                        "id": "fresh-survey",
                        "name": "Fresh Survey",
                        "type": "popover",
                        "start_date": "2025-01-01T00:00:00.000Z",
                        "questions": [[
                            "type": "open",
                            "id": "q1",
                            "question": "New?",
                        ]],
                    ],
                    [
                        "id": "fresh-event-survey",
                        "name": "Fresh Event Survey",
                        "type": "popover",
                        "start_date": "2025-01-01T00:00:00.000Z",
                        "questions": [[
                            "type": "open",
                            "id": "q1",
                            "question": "New event?",
                        ]],
                        "conditions": [
                            "events": ["values": [["name": "new_event"]]],
                            "cancel_events": ["values": [["name": "new_cancel"]]],
                        ],
                    ],
                ],
            ]
            let config = PostHogConfig(projectToken: testProjectToken, host: "http://localhost:9090")
            config._surveys = false
            config.disableRemoteConfigForTesting = true
            config.disableReachabilityForTesting = true
            config.disableQueueTimerForTesting = true
            config.disableFlushOnBackgroundForTesting = true
            config.captureApplicationLifecycleEvents = false
            config.captureScreenViews = false
            let seedStorage = PostHogStorage(config)
            seedStorage.reset()
            seedStorage.setDictionary(forKey: .remoteConfig, contents: staleConfig)

            let postHog = PostHogSDK.with(config)
            defer {
                postHog.storage?.remove(key: .remoteConfig)
                postHog.reset()
                postHog.close()
            }
            postHog.config._surveys = true
            let remoteConfig = try #require(postHog.remoteConfig)

            PostHogSurveyIntegration.clearInstalls()
            let integration = PostHogSurveyIntegration()
            postHog.addIntegration(integration)

            let decodeStarted = DispatchSemaphore(value: 0)
            let resumeDecode = DispatchSemaphore(value: 0)
            let passDone = DispatchSemaphore(value: 0)
            defer { resumeDecode.signal() }

            integration.testOnDecodeSurveys = {
                integration.testOnDecodeSurveys = nil
                decodeStarted.signal()
                _ = resumeDecode.wait(timeout: .now() + 5)
            }

            DispatchQueue.global(qos: .userInitiated).async {
                integration.getActiveMatchingSurveys { _ in }
                passDone.signal()
            }

            try #require(decodeStarted.wait(timeout: .now() + 5) == .success)
            // Apply newer config B while config A is paused mid-decode.
            remoteConfig.onRemoteConfigLoaded.invoke(freshConfig)
            resumeDecode.signal()
            try #require(passDone.wait(timeout: .now() + 5) == .success)

            var later: [PostHogSurvey] = []
            integration.getActiveMatchingSurveys { later = $0 }
            #expect(later.map(\.id) == ["fresh-survey"])

            let (oldEvents, newEvents, oldCancels, newCancels) = integration.eventsToSurveysLock.withLock {
                (
                    integration.eventsToSurveys["old_event"]?.map(\.surveyId),
                    integration.eventsToSurveys["new_event"]?.map(\.surveyId),
                    integration.cancelEventsToSurveys["old_cancel"]?.map(\.surveyId),
                    integration.cancelEventsToSurveys["new_cancel"]?.map(\.surveyId)
                )
            }
            #expect(oldEvents == nil)
            #expect(newEvents == ["fresh-event-survey"])
            #expect(oldCancels == nil)
            #expect(newCancels == ["fresh-event-survey"])
            integration.uninstall(postHog)
        }

        @Test("a matching pass running between epoch rotation and flag clear cannot match stale flags")
        func resetGapBlocksStaleFlagEvaluation() async throws {
            let postHog = getSut(installSurveys: false)
            defer {
                postHog.remoteConfig?.canReloadFlagsForTesting = false
                server.featureFlags = nil
                postHog.reset()
                postHog.close()
            }
            postHog.config._surveys = true
            let remoteConfig = try #require(postHog.remoteConfig)
            server.featureFlags = ["old-user-flag": true]
            await withCheckedContinuation { continuation in
                postHog.reloadFeatureFlags { _ in continuation.resume() }
            }
            // Warm in-memory flag cache so reset()'s storage.reset() leaves cached flags until remoteConfig.clear().
            try #require(remoteConfig.getFeatureFlags()?["old-user-flag"] as? Bool == true)

            PostHogSurveyIntegration.clearInstalls()
            let integration = PostHogSurveyIntegration()
            postHog.addIntegration(integration)
            integration.stop()
            integration.setSurveys([try matchingSurvey("flag-gated", ["linked_flag_key": "old-user-flag"])])

            var matchedDuringResetGap: [PostHogSurvey] = []
            var hookRan = false
            integration.testOnCancelPendingSurvey = {
                integration.testOnCancelPendingSurvey = nil
                hookRan = true
                integration.getActiveMatchingSurveys { matchedDuringResetGap = $0 }
            }

            postHog.reset()
            #expect(hookRan)
            #expect(matchedDuringResetGap.isEmpty, "matched previous user's flag-gated survey between epoch rotation and remoteConfig.clear()")

            // After reset() finishes and new flags load, flag-gated matching recovers cleanly.
            await withCheckedContinuation { continuation in
                postHog.reloadFeatureFlags { _ in continuation.resume() }
            }
            try #require(remoteConfig.getFeatureFlags()?["old-user-flag"] as? Bool == true)
            var matchedAfterReset: [PostHogSurvey] = []
            integration.getActiveMatchingSurveys { matchedAfterReset = $0 }
            #expect(matchedAfterReset.map(\.id) == ["flag-gated"])

            // Overlapping resets keep flag evaluation blocked until every reset finishes.
            integration.beginSurveyReset()
            integration.beginSurveyReset()
            integration.endSurveyReset()
            #expect(!integration.canEvaluateSurveyFeatureFlags)
            integration.endSurveyReset()
            #expect(integration.canEvaluateSurveyFeatureFlags)
            integration.uninstall(postHog)
        }

        #if os(iOS)
            @MainActor
            private func displayingSDK() -> (PostHogSDK, PostHogSurveyIntegration, SurveyDisplayController) {
                let postHog = getSut(installSurveys: false)
                postHog.config._surveys = true
                PostHogSurveyIntegration.clearInstalls()
                let integration = PostHogSurveyIntegration()
                postHog.addIntegration(integration)
                integration.stop()
                integration.hasActiveSurveyWindow = { true }
                let controller = SurveyDisplayController()
                let delegate = PostHogSurveysDefaultDelegate()
                delegate.setDisplayControllerForTesting(controller)
                postHog.config._surveysConfig.surveysDelegate = delegate
                return (postHog, integration, controller)
            }

            @MainActor
            private func drainMainQueue() async {
                await withCheckedContinuation { continuation in
                    DispatchQueue.main.async {
                        DispatchQueue.main.async { continuation.resume() }
                    }
                }
            }

            @MainActor
            private func assertInvalidatedPassDoesNotActivate(
                surveyId: String,
                invalidate: (PostHogSDK, PostHogSurveyIntegration, PostHogStorage) -> Void
            ) async throws {
                let (postHog, integration, _) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                let storage = try #require(postHog.storage)
                postHog.config.setBeforeSend { _ in nil }
                integration.setSurveys([try matchingSurvey(surveyId)])
                var pending: [() -> Void] = []
                integration.runSurveyMatchingPass = { pending.append($0) }
                integration.showNextSurvey()
                try #require(pending.count == 1)
                pending.removeFirst()()
                invalidate(postHog, integration, storage)
                await drainMainQueue()
                #expect(integration.canShowNextSurvey())
                integration.uninstall(postHog)
            }

            @MainActor
            @Test("showNextSurvey returns before the matching pass reads survey state")
            func showNextSurveyMatchesOffMain() async throws {
                let (postHog, integration, controller) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                let storage = try #require(postHog.storage)
                let shown = AsyncLatch()
                postHog.config.setBeforeSend {
                    if $0.event == "survey shown" { shown.signal() }
                    return nil
                }
                integration.setSurveys([try matchingSurvey("off-main")])
                let entered = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                defer { release.signal() }
                var passRanOnMain: Bool?
                storage.testOnSurveyStateLock = {
                    storage.testOnSurveyStateLock = nil
                    passRanOnMain = Thread.isMainThread
                    entered.signal()
                    if !Thread.isMainThread {
                        _ = release.wait(timeout: .now() + 5)
                    }
                }

                integration.showNextSurvey()
                try #require(entered.wait(timeout: .now() + 5) == .success)
                #expect(passRanOnMain == false)
                #expect(integration.canShowNextSurvey())
                #expect(controller.displayedSurvey == nil)

                release.signal()
                await shown.wait(timeout: 2)
                #expect(shown.isSignaled)
                #expect(!integration.canShowNextSurvey())
                #expect(controller.displayedSurvey?.id == "off-main")
                integration.uninstall(postHog)
            }

            @MainActor
            @Test("triggers during a matching pass cause at most one more pass", arguments: [false, true])
            func triggersDuringPassCoalesce(surveyMatches: Bool) async throws {
                let (postHog, integration, _) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                postHog.config.setBeforeSend { _ in nil }
                integration.setSurveys(surveyMatches ? [try matchingSurvey("coalesced")] : [])
                var pendingPasses: [() -> Void] = []
                integration.runSurveyMatchingPass = { pendingPasses.append($0) }

                for _ in 0 ..< 3 {
                    integration.showNextSurvey()
                }
                #expect(pendingPasses.count == 1)

                var passes = 0
                while !pendingPasses.isEmpty, passes < 10 {
                    pendingPasses.removeFirst()()
                    passes += 1
                    await drainMainQueue()
                }
                // A shown survey makes the extra pass stop at its main-thread guard.
                #expect(passes == (surveyMatches ? 1 : 2))
                #expect(integration.canShowNextSurvey() == !surveyMatches)
                integration.uninstall(postHog)
            }

            final class MainThreadCheckingDelegate: NSObject, PostHogSurveysDelegate {
                let lock = NSLock()
                var reads = 0
                var offMainReads = 0
                let rendered = AsyncLatch()
                var supportsSurveyResume: Bool {
                    lock.withLock {
                        reads += 1
                        if !Thread.isMainThread { offMainReads += 1 }
                    }
                    return true
                }

                func renderSurvey(
                    _: PostHogDisplaySurvey,
                    onSurveyShown _: @escaping OnPostHogSurveyShown,
                    onSurveyResponse _: @escaping OnPostHogSurveyResponse,
                    onSurveyClosed _: @escaping OnPostHogSurveyClosed
                ) {
                    rendered.signal()
                }

                func cleanupSurveys() {}
            }

            @MainActor
            @Test("showNextSurvey reads the delegate's supportsSurveyResume on the main thread")
            func delegateResumeSupportReadOnMain() async throws {
                let (postHog, integration, _) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                postHog.config.setBeforeSend { _ in nil }
                let delegate = MainThreadCheckingDelegate()
                postHog.config._surveysConfig.surveysDelegate = delegate
                integration.setSurveys([try matchingSurvey("thread")])
                integration.showNextSurvey()
                await delegate.rendered.wait(timeout: 3)
                #expect(delegate.rendered.isSignaled)
                let (reads, offMain) = delegate.lock.withLock { (delegate.reads, delegate.offMainReads) }
                #expect(reads > 0)
                #expect(offMain == 0, "supportsSurveyResume read off main \(offMain) of \(reads) times")
                integration.uninstall(postHog)
            }

            @MainActor
            @Test("a pass chosen before reset() does not activate a survey after it")
            func resetDuringPassBlocksActivation() async throws {
                try await assertInvalidatedPassDoesNotActivate(surveyId: "old-user") { postHog, _, _ in
                    postHog.reset()
                }
            }

            @MainActor
            @Test("a survey marked seen after the pass read survey state is not activated")
            func seenAfterPassStateBlocksActivation() async throws {
                try await assertInvalidatedPassDoesNotActivate(surveyId: "dismissed") { _, _, storage in
                    storage.setDictionary(forKey: .surveySeen, contents: ["seenSurvey_dismissed": true])
                }
            }

            @MainActor
            @Test(
                "a wait period started after the pass read survey state blocks activation",
                arguments: ["plain", "repeatable", "resumable"]
            )
            func waitPeriodStartedAfterPassStateBlocksActivation(variant: String) async throws {
                let (postHog, integration, _) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                let storage = try #require(postHog.storage)
                postHog.config.setBeforeSend { _ in nil }
                var properties: [String: Any] = ["conditions": ["seen_survey_wait_period_in_days": 30]]
                if variant == "repeatable" {
                    properties["schedule"] = "always"
                }
                let survey = try matchingSurvey("wait-\(variant)", properties)
                if variant == "resumable" {
                    let store = SurveyProgressStore(storage: storage)
                    let generation = storage.withSurveyState { $0 }
                    store.save(SurveyProgress(
                        resetEpoch: generation, submissionId: UUID().uuidString, questionOrder: SurveyProgress.questionOrder(for: survey)
                    ), for: survey)
                }
                integration.setSurveys([survey])
                var pending: [() -> Void] = []
                integration.runSurveyMatchingPass = { pending.append($0) }
                integration.showNextSurvey()
                try #require(pending.count == 1)
                pending.removeFirst()()
                storage.setString(forKey: .lastSeenSurveyDate, contents: toISO8601String(Date()))
                await drainMainQueue()
                #expect(integration.canShowNextSurvey())
                integration.uninstall(postHog)
            }

            @MainActor
            @Test(
                "a trigger after the background pass queues main completion coalesces until completion finishes",
                arguments: [false, true]
            )
            func triggerBeforeMainCompletionCoalesces(blocksActivation: Bool) async throws {
                let (postHog, integration, _) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                postHog.config.setBeforeSend { _ in nil }
                integration.setSurveys([try matchingSurvey("pending-main")])
                var pendingPasses: [() -> Void] = []
                integration.runSurveyMatchingPass = { pendingPasses.append($0) }

                integration.showNextSurvey()
                try #require(pendingPasses.count == 1)
                pendingPasses.removeFirst()()
                if blocksActivation {
                    _ = integration.beginSurveyRefresh()
                }

                // Main completion is queued but has not run yet.
                integration.showNextSurvey()
                #expect(pendingPasses.isEmpty)

                await drainMainQueue()
                if blocksActivation {
                    #expect(pendingPasses.count == 1)
                    #expect(integration.canShowNextSurvey())
                    pendingPasses.removeFirst()()
                    await drainMainQueue()
                }
                #expect(pendingPasses.isEmpty)
                #expect(!integration.canShowNextSurvey())
                #expect(integration.surveyMatchingLock.withLock { !integration.surveyMatchingInFlight && !integration.surveyMatchingRerun })
                integration.uninstall(postHog)
            }

            @MainActor
            @Test("an empty matching pass clears in-flight without hopping back to main")
            func emptyMatchSkipsMainCompletion() async throws {
                let (postHog, integration, _) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                var windowChecks = 0
                integration.hasActiveSurveyWindow = {
                    windowChecks += 1
                    return true
                }
                integration.setSurveys([])
                var pendingPasses: [() -> Void] = []
                integration.runSurveyMatchingPass = { pendingPasses.append($0) }

                integration.showNextSurvey()
                try #require(pendingPasses.count == 1)
                #expect(windowChecks == 1)
                pendingPasses.removeFirst()()
                await drainMainQueue()

                #expect(windowChecks == 1)
                #expect(integration.canShowNextSurvey())
                integration.showNextSurvey()
                #expect(pendingPasses.count == 1)
                integration.uninstall(postHog)
            }

            @MainActor
            @Test("a pass does not activate a survey after a survey refresh or once the window is gone", arguments: [true, false])
            func completionGuardsBlockActivation(refreshAdvanced: Bool) async throws {
                try await assertInvalidatedPassDoesNotActivate(surveyId: "guarded") { _, integration, _ in
                    if refreshAdvanced {
                        _ = integration.beginSurveyRefresh()
                    } else {
                        integration.hasActiveSurveyWindow = { false }
                    }
                }
            }

            @MainActor
            @Test("uninstall during an off-main matching pass does not activate a survey or start another pass")
            func uninstallDuringPassBlocksActivation() async throws {
                let (postHog, integration, controller) = displayingSDK()
                defer {
                    postHog.reset()
                    postHog.close()
                }
                let storage = try #require(postHog.storage)
                postHog.config.setBeforeSend { _ in nil }
                integration.setSurveys([try matchingSurvey("uninstalled")])

                let originalRunner = integration.runSurveyMatchingPass
                let passFinished = AsyncLatch()
                let dispatchLock = NSLock()
                var dispatchCount = 0
                integration.runSurveyMatchingPass = { work in
                    dispatchLock.withLock { dispatchCount += 1 }
                    originalRunner {
                        work()
                        passFinished.signal()
                    }
                }

                let entered = DispatchSemaphore(value: 0)
                let release = DispatchSemaphore(value: 0)
                defer { release.signal() }
                storage.testOnSurveyStateLock = {
                    storage.testOnSurveyStateLock = nil
                    entered.signal()
                    if !Thread.isMainThread {
                        _ = release.wait(timeout: .now() + 5)
                    }
                }

                integration.showNextSurvey()
                try #require(entered.wait(timeout: .now() + 5) == .success)
                // Queue a rerun before uninstalling so the rerun path is exercised too.
                integration.showNextSurvey()

                integration.uninstall(postHog)
                #expect(integration.postHog == nil)
                #expect(integration.progressStore == nil)

                release.signal()
                await passFinished.wait(timeout: 3)
                #expect(passFinished.isSignaled)
                await drainMainQueue()

                #expect(integration.canShowNextSurvey())
                #expect(controller.displayedSurvey == nil)
                // Neither the queued rerun nor a later trigger should start a second pass.
                #expect(dispatchLock.withLock { dispatchCount } == 1)
                integration.showNextSurvey()
                #expect(dispatchLock.withLock { dispatchCount } == 1)
            }

            @MainActor
            @Test("a pass running after epoch rotation and before flag clear does not activate after reset()")
            func resetGapBeforeFlagClearBlocksActivation() async throws {
                let (postHog, integration, controller) = displayingSDK()
                defer {
                    postHog.remoteConfig?.canReloadFlagsForTesting = false
                    server.featureFlags = nil
                    postHog.reset()
                    postHog.close()
                }
                let remoteConfig = try #require(postHog.remoteConfig)
                server.featureFlags = ["old-user-flag": true]
                await withCheckedContinuation { continuation in
                    postHog.reloadFeatureFlags { _ in continuation.resume() }
                }
                try #require(remoteConfig.getFeatureFlags()?["old-user-flag"] as? Bool == true)

                postHog.config.setBeforeSend { _ in nil }
                integration.setSurveys([try matchingSurvey("flag-gated", ["linked_flag_key": "old-user-flag"])])

                var pending: [() -> Void] = []
                integration.runSurveyMatchingPass = { pending.append($0) }
                integration.showNextSurvey()
                try #require(pending.count == 1)

                var hookRan = false
                integration.testOnCancelPendingSurvey = {
                    integration.testOnCancelPendingSurvey = nil
                    hookRan = true
                    // Worker runs after storage.reset() rotated the epoch, before remoteConfig.clear() runs.
                    pending.removeFirst()()
                }

                postHog.reset()
                #expect(hookRan)
                await drainMainQueue()
                #expect(integration.canShowNextSurvey(), "flag-gated survey matched in reset() gap was activated after reset()")
                #expect(controller.displayedSurvey == nil)

                // A fresh pass after reset() completes can activate once new flags load.
                await withCheckedContinuation { continuation in
                    postHog.reloadFeatureFlags { _ in continuation.resume() }
                }
                try #require(remoteConfig.getFeatureFlags()?["old-user-flag"] as? Bool == true)
                integration.showNextSurvey()
                try #require(pending.count == 1)
                pending.removeFirst()()
                await drainMainQueue()
                #expect(!integration.canShowNextSurvey())
                #expect(controller.displayedSurvey?.id == "flag-gated")
                integration.uninstall(postHog)
            }
        #endif
    }
#endif
