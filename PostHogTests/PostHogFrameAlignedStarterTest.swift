#if os(iOS)
    import Foundation
    @_spi(PostHogInternal) @testable import PostHog
    import Testing

    @Suite("Frame-aligned capture start", .serialized)
    final class PostHogFrameAlignedStarterTest {
        private let mockLifecycle = MockApplicationLifecyclePublisher()

        init() {
            DI.main.appLifecyclePublisher = mockLifecycle
        }

        deinit {
            DI.main.appLifecyclePublisher = ApplicationLifecyclePublisher.shared
        }

        private final class FakeFrameSource: PostHogFrameSource {
            var onFrame: (() -> Void)?
            var onBeforeWaiting: (() -> Void)?
            var isPaused = true
            private(set) var isInvalidated = false

            func invalidate() {
                isInvalidated = true
            }

            /// A paused source delivers no frames, like a paused `CADisplayLink`.
            func simulateFrame() {
                guard !isPaused, !isInvalidated else { return }
                onFrame?()
            }

            func simulateBeforeWaiting() {
                guard !isInvalidated else { return }
                onBeforeWaiting?()
            }
        }

        private final class Harness {
            private(set) var sources: [FakeFrameSource] = []
            private(set) var fallbacks: [DispatchWorkItem] = []
            private(set) var runs: [String] = []

            var source: FakeFrameSource {
                sources.last!
            }

            func makeStarter() -> PostHogFrameAlignedStarter {
                PostHogFrameAlignedStarter(
                    makeFrameSource: { [unowned self] in
                        let source = FakeFrameSource()
                        sources.append(source)
                        return source
                    },
                    scheduleFallback: { [unowned self] in fallbacks.append($0) }
                )
            }

            func work(_ name: String) -> () -> Void {
                { [unowned self] in runs.append(name) }
            }

            func fireFallbacks() {
                for item in fallbacks where !item.isCancelled {
                    item.perform()
                }
            }
        }

        @MainActor
        @Test("scheduling alone does not run the work")
        func scheduleAloneDoesNotRun() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            await drainMain()

            #expect(harness.runs.isEmpty)
            #expect(!harness.source.isPaused)
        }

        @MainActor
        @Test("a frame then the run loop going to sleep runs the work once, on the next main-queue turn")
        func frameThenBeforeWaitingRunsOnce() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            harness.source.simulateFrame()
            harness.source.simulateBeforeWaiting()
            // Not inside the observer callout.
            #expect(harness.runs.isEmpty)
            #expect(harness.source.isPaused)

            await drainMain()
            #expect(harness.runs == ["a"])

            harness.source.simulateFrame()
            harness.source.simulateBeforeWaiting()
            harness.fireFallbacks()
            await drainMain()
            #expect(harness.runs == ["a"])
        }

        @MainActor
        @Test("the run loop going to sleep with no frame does not run the work")
        func beforeWaitingWithoutFrameDoesNotRun() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            harness.source.simulateBeforeWaiting()
            harness.source.simulateBeforeWaiting()
            await drainMain()

            #expect(harness.runs.isEmpty)
            #expect(!harness.source.isPaused)
        }

        @MainActor
        @Test("with no frame the fallback runs the work once, and a later frame does not run it again")
        func fallbackRunsOnce() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            #expect(harness.fallbacks.count == 1)
            harness.fireFallbacks()
            #expect(harness.runs == ["a"])
            #expect(harness.source.isPaused)

            harness.source.simulateFrame()
            harness.source.simulateBeforeWaiting()
            await drainMain()
            #expect(harness.runs == ["a"])
        }

        @MainActor
        @Test("the fallback does not run work the frame path already started")
        func fallbackAfterFramePathDoesNotRunAgain() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            harness.source.simulateFrame()
            harness.source.simulateBeforeWaiting()
            harness.fireFallbacks()
            await drainMain()

            #expect(harness.runs == ["a"])
        }

        @MainActor
        @Test("a second schedule replaces the first, keeps one fallback, and runs once")
        func secondScheduleReplacesFirst() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            sut.schedule(harness.work("b"))
            #expect(harness.fallbacks.count == 1)
            #expect(harness.sources.count == 1)

            harness.source.simulateFrame()
            harness.source.simulateBeforeWaiting()
            harness.fireFallbacks()
            await drainMain()

            #expect(harness.runs == ["b"])
        }

        @MainActor
        @Test("cancel drops pending work, invalidates the source, and lets the starter deallocate")
        func cancelDropsWork() async {
            let harness = Harness()
            weak var weakStarter: PostHogFrameAlignedStarter?
            do {
                let sut = harness.makeStarter()
                weakStarter = sut
                sut.schedule(harness.work("a"))
                sut.cancel()
            }
            let source = harness.sources[0]
            #expect(source.isInvalidated)

            source.simulateFrame()
            source.simulateBeforeWaiting()
            harness.fireFallbacks()
            await drainMain()

            #expect(harness.runs.isEmpty)
            #expect(weakStarter == nil)
        }

        @MainActor
        @Test("cancel after the frame path handed the work off still drops it")
        func cancelAfterHandOffDropsWork() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            harness.source.simulateFrame()
            harness.source.simulateBeforeWaiting()
            sut.cancel()
            await drainMain()

            #expect(harness.runs.isEmpty)
        }

        @MainActor
        @Test("after cancel, a new schedule installs a new source and runs")
        func scheduleAfterCancelReinstalls() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            sut.cancel()
            sut.schedule(harness.work("b"))
            #expect(harness.sources.count == 2)

            harness.source.simulateFrame()
            harness.source.simulateBeforeWaiting()
            await drainMain()

            #expect(harness.runs == ["b"])
        }

        @MainActor
        @Test("entering the background drops pending work and invalidates the source")
        func backgroundCancels() async {
            let harness = Harness()
            let sut = harness.makeStarter()

            sut.schedule(harness.work("a"))
            mockLifecycle.simulateAppDidEnterBackground()
            await drainMain()

            #expect(harness.sources[0].isInvalidated)
            harness.fireFallbacks()
            await drainMain()
            #expect(harness.runs.isEmpty)
            withExtendedLifetime(sut) {}
        }

        @MainActor
        @Test("the display-link source runs the work and deallocates after cancel")
        func displayLinkSourceRuns() async throws {
            weak var weakStarter: PostHogFrameAlignedStarter?
            var ran = 0
            do {
                let sut = PostHogFrameAlignedStarter()
                weakStarter = sut
                sut.schedule { ran += 1 }
                // A frame or the 100 ms fallback, whichever comes first.
                for _ in 0 ..< 50 where ran == 0 {
                    try await Task.sleep(nanoseconds: 10_000_000)
                }
                sut.cancel()
            }
            await drainMain()

            #expect(ran == 1)
            #expect(weakStarter == nil)
        }
    }
#endif
