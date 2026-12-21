import Foundation
@testable import PostHog
import Testing
#if os(iOS) || os(tvOS)
    import UIKit
#endif

@Suite("Low memory kill detection")
struct PostHogLowMemoryKillTest {
    private func state(launchId: String = "previous", appVersion: String? = "1.0", appBuild: String? = "1",
                       osVersion: String = "26.0", bootTime: TimeInterval? = 1000, foreground: Bool = true,
                       exitedCleanly: Bool = false, debuggerAttached: Bool = false) -> PostHogRunState
    {
        PostHogRunState(pid: 42, launchId: launchId, startedAt: Date(timeIntervalSince1970: 50), appVersion: appVersion,
                        appBuild: appBuild, osVersion: osVersion, bootTime: bootTime, isInForeground: foreground, exitedCleanly: exitedCleanly,
                        debuggerAttached: debuggerAttached, updatedAt: Date(timeIntervalSince1970: 100))
    }

    private var current: PostHogRunState { state(launchId: "current", foreground: false) }

    private func detects(_ previous: PostHogRunState, current: PostHogRunState? = nil, crashed: Bool = false) -> Bool {
        PostHogLowMemoryKillDetector.wasLowMemoryKill(previous: previous, current: current ?? self.current, hasPendingCrashReport: crashed)
    }

    @Test("an unexplained end in the foreground is a low memory kill")
    func unexplainedForegroundEnd() {
        #expect(detects(state()))
        #expect(detects(state(bootTime: 1005)))
    }

    @Test("an explained end is not a low memory kill")
    func explainedEnds() {
        #expect(!detects(state(), crashed: true))
        #expect(!detects(state(exitedCleanly: true)))
        #expect(!detects(state(foreground: false)))
        #expect(!detects(state(debuggerAttached: true)))
        #expect(!detects(state(appVersion: "0.9")))
        #expect(!detects(state(appBuild: "0")))
        #expect(!detects(state(osVersion: "25.0")))
        #expect(!detects(state(bootTime: 2000)))
        #expect(!detects(state(bootTime: nil)))
        #expect(!detects(state(launchId: "current")))
    }

    @Test("the run state survives a round trip through JSON")
    func runStateRoundTrip() {
        let original = state()
        #expect(PostHogRunState(json: original.toJSON()) == original)
    }

    @Test("reports a fatal synthetic OutOfMemory exception without a stack trace")
    func exceptionProperties() {
        let properties = PostHogLowMemoryKillDetector.exceptionProperties()
        #expect(properties["$exception_level"] as? String == "fatal")
        #expect(properties["$exception_source"] as? String == "ios.low_memory_kill")
        let exception = (properties["$exception_list"] as? [[String: Any]])?.first
        #expect(exception?["type"] as? String == "OutOfMemory")
        #expect(exception?["stacktrace"] == nil)
        let mechanism = exception?["mechanism"] as? [String: Any]
        #expect(mechanism?["type"] as? String == "memory_exception")
        #expect(mechanism?["synthetic"] as? Bool == true)
        #expect(mechanism?["handled"] as? Bool == false)
    }
}

@Suite("Run state tracker", .serialized)
final class PostHogRunStateTrackerTest {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("runstate-\(UUID().uuidString)")
    let center = NotificationCenter()

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func current(launchId: String) -> PostHogRunState {
        PostHogRunState(pid: 1, launchId: launchId, startedAt: Date(), appVersion: "1.0", appBuild: "1", osVersion: "26.0", bootTime: 1000,
                        isInForeground: false, exitedCleanly: false, debuggerAttached: false, updatedAt: Date())
    }

    private func makeTracker(launchId: String) -> PostHogRunStateTracker {
        PostHogRunStateTracker(directory: directory, current: current(launchId: launchId), notificationCenter: center,
                               isDebuggerAttached: { false })
    }

    @Test("returns the previous run's last state")
    func returnsPreviousState() {
        let first = makeTracker(launchId: "first")
        #expect(first.start(isActive: { false }) == nil)
        center.post(name: PostHogRunStateTracker.didBecomeActive, object: nil)

        let previous = makeTracker(launchId: "second").start(isActive: { false })
        #expect(previous?.launchId == "first")
        #expect(previous?.isInForeground == true)
        #expect(previous?.exitedCleanly == false)
    }

    @Test("records leaving the foreground and exiting")
    func recordsTransitions() {
        let tracker = makeTracker(launchId: "first")
        _ = tracker.start(isActive: { false })
        center.post(name: PostHogRunStateTracker.didBecomeActive, object: nil)
        center.post(name: PostHogRunStateTracker.willResignActive, object: nil)
        #expect(tracker.stateForTesting.isInForeground == false)

        tracker.markExitedCleanly()
        let previous = makeTracker(launchId: "second").start(isActive: { false })
        #expect(previous?.exitedCleanly == true)
    }

    @Test("a lifecycle change while the foreground state is sampled wins over the sample")
    func transitionDuringStartWins() {
        let tracker = makeTracker(launchId: "first")
        _ = tracker.start(isActive: {
            center.post(name: PostHogRunStateTracker.willResignActive, object: nil)
            return true
        })
        #expect(tracker.stateForTesting.isInForeground == false)
        #expect(makeTracker(launchId: "second").start(isActive: { false })?.isInForeground == false)
    }

    #if os(iOS) || os(tvOS)
        @Test("entering the background clears the foreground state")
        func enteringBackgroundClearsForeground() {
            let tracker = makeTracker(launchId: "first")
            _ = tracker.start(isActive: { true })
            center.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
            #expect(tracker.stateForTesting.isInForeground == false)
        }
    #endif

    @Test("ignores a context an earlier process with the same ID saved before the killed run started")
    func ignoresContextFromReusedPid() throws {
        let contexts = directory.appendingPathComponent("contexts")
        let store = PostHogProcessContextStore(directory: contexts, currentPid: 7)
        store.write(try JSONSerialization.data(withJSONObject: ["distinct_id": "earlier-user"]))
        store.close()
        let written = try #require(try contexts.appendingPathComponent("7.json")
            .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)

        let reader = PostHogProcessContextStore(directory: contexts, currentPid: 1)
        #expect(reader.takeContextWithDate(pid: 7, notBefore: written.addingTimeInterval(1), notAfter: .distantFuture) == nil)
        let taken = reader.takeContextWithDate(pid: 7, notBefore: written.addingTimeInterval(-1), notAfter: .distantFuture)
        #expect(taken?.context["distinct_id"] as? String == "earlier-user")
    }

    @Test("stopping deletes the saved state")
    func stopDeletesState() {
        let tracker = makeTracker(launchId: "first")
        _ = tracker.start(isActive: { false })
        center.post(name: PostHogRunStateTracker.didBecomeActive, object: nil)
        tracker.stop()
        center.post(name: PostHogRunStateTracker.didBecomeActive, object: nil)

        #expect(makeTracker(launchId: "second").start(isActive: { false }) == nil)
    }
}

@Suite("Memory pressure monitor")
struct PostHogMemoryPressureMonitorTest {
    @Test("records the memory state and counts pressure events")
    func recordsMemoryState() {
        var recorded: [[String: Any]] = []
        let monitor = PostHogMemoryPressureMonitor { recorded.append($0) }
        monitor.record("warning")
        monitor.record("critical")

        #expect(recorded.count == 2)
        #expect(recorded.last?[PostHogMemoryPressureMonitor.pressureKey] as? String == "critical")
        #expect(recorded.last?[PostHogMemoryPressureMonitor.pressureEventsKey] as? Int == 2)
        #expect(recorded.last?[PostHogMemoryPressureMonitor.pressureAtKey] is String)
        #expect((recorded.last?[PostHogMemoryPressureMonitor.footprintKey] as? UInt64 ?? 0) > 0)
    }

    #if os(iOS) || os(tvOS)
        @Test("records UIKit memory warnings until stopped")
        func recordsUIKitMemoryWarnings() {
            let center = NotificationCenter()
            var levels: [String] = []
            let monitor = PostHogMemoryPressureMonitor(notificationCenter: center) { memory in
                levels.append(memory[PostHogMemoryPressureMonitor.pressureKey] as? String ?? "")
            }
            monitor.start()
            center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
            monitor.stop()
            center.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)

            #expect(levels == ["warning"])
        }
    #endif

    @Test("delivers samples in the order they were counted, so the last one saved is the newest")
    func deliversSamplesInOrder() {
        let lock = NSLock()
        var counts: [Int] = []
        let monitor = PostHogMemoryPressureMonitor { memory in
            lock.withLock { counts.append(memory[PostHogMemoryPressureMonitor.pressureEventsKey] as? Int ?? 0) }
        }
        DispatchQueue.concurrentPerform(iterations: 200) { index in
            monitor.record(index.isMultiple(of: 2) ? "warning" : "critical")
        }
        #expect(counts == Array(1 ... 200))
    }

    @Test("the crash context carries the memory state until opt-out")
    func crashContextCarriesMemory() throws {
        var blobs: [Data] = []
        let writer = PostHogCrashCustomDataWriter(write: { blobs.append($0) })
        writer.setMemory([PostHogMemoryPressureMonitor.pressureKey: "warning"])
        let saved = try #require(blobs.last.flatMap { fromJSONData($0) })
        let memory = saved[PostHogTerminationReport.memoryKey] as? [String: Any]
        #expect(memory?[PostHogMemoryPressureMonitor.pressureKey] as? String == "warning")

        writer.markOptedOut()
        #expect(blobs.last.flatMap { fromJSONData($0) }?[PostHogTerminationReport.memoryKey] == nil)
    }

    @Test("the crash context marks crash reports as not to be sent once disabled")
    func crashContextMarksCrashReportsDisabled() throws {
        var blobs: [Data] = []
        var persisted: [Data] = []
        let writer = PostHogCrashCustomDataWriter(write: { blobs.append($0) }, persist: { persisted.append($0) })
        writer.setContext(["distinct_id": "user"])
        #expect(blobs.last.flatMap { fromJSONData($0) }?[PostHogCrashCustomDataWriter.crashReportsDisabledKey] == nil)

        writer.setCrashReportsDisabled(true)
        writer.setContext(["distinct_id": "user"])
        let saved = try #require(blobs.last.flatMap { fromJSONData($0) })
        #expect(saved[PostHogCrashCustomDataWriter.crashReportsDisabledKey] as? Bool == true)
        #expect(saved["distinct_id"] as? String == "user")
        let savedOnDisk = try #require(persisted.last.flatMap { fromJSONData($0) })
        #expect(savedOnDisk[PostHogCrashCustomDataWriter.crashReportsDisabledKey] as? Bool == true)

        writer.setCrashReportsDisabled(false)
        #expect(blobs.last.flatMap { fromJSONData($0) }?[PostHogCrashCustomDataWriter.crashReportsDisabledKey] == nil)
    }
}

@Suite("Termination report", .serialized)
final class PostHogTerminationReportTest {
    let server: MockPostHogServer

    init() {
        server = MockPostHogServer(version: 4)
        server.start()
    }

    deinit {
        server.stop()
    }

    private func getSut() -> PostHogSDK {
        let config = PostHogConfig(projectToken: "\(testProjectToken)_\(UUID().uuidString)", host: "http://localhost:9001")
        config.flushAt = 1
        config.captureApplicationLifecycleEvents = false
        config.disableReachabilityForTesting = true
        config.disableQueueTimerForTesting = true
        config.disableFlushOnBackgroundForTesting = true
        PostHogStorage(config).reset()
        return PostHogSDK.with(config)
    }

    @Test("captures the kill in the killed process's session, with its memory state")
    func capturesInKilledSession() throws {
        let sut = getSut()
        let killedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let saved: [String: Any] = [
            "distinct_id": "killed-user",
            "event_properties": ["$session_id": "killed-session"],
            "options": ["process_person_profile": false],
            PostHogExceptionStepFields.stepsKey: [[PostHogExceptionStepFields.message: "opened gallery"]],
            PostHogTerminationReport.memoryKey: [
                PostHogMemoryPressureMonitor.pressureKey: "critical",
                PostHogMemoryPressureMonitor.footprintKey: 1_500_000_000,
            ],
        ]

        #expect(PostHogTerminationReport.capture(PostHogLowMemoryKillDetector.exceptionProperties(), saved: saved,
                                                 timestamp: killedAt, postHog: sut))

        let event = try #require(getBatchedEvents(server).first { $0.event == "$exception" })
        #expect(event.distinctId == "killed-user")
        #expect(event.timestamp == killedAt)
        #expect(event.properties["$session_id"] as? String == "killed-session")
        #expect(event.properties["$exception_source"] as? String == "ios.low_memory_kill")
        #expect(event.properties[PostHogMemoryPressureMonitor.pressureKey] as? String == "critical")
        #expect(event.properties[PostHogMemoryPressureMonitor.footprintKey] as? Int == 1_500_000_000)
        #expect(event.options["process_person_profile"] as? Bool == false)
        let steps = event.properties[PostHogExceptionStepFields.stepsKey] as? [[String: Any]]
        #expect(steps?.first?[PostHogExceptionStepFields.message] as? String == "opened gallery")

        sut.reset()
        sut.close()
    }

    @Test("drops the kill when the process saved no event context or was opted out")
    func dropsWithoutConsent() {
        let sut = getSut()
        let properties = PostHogLowMemoryKillDetector.exceptionProperties()

        #expect(!PostHogTerminationReport.capture(properties, saved: nil, timestamp: Date(), postHog: sut))
        #expect(!PostHogTerminationReport.capture(properties, saved: [
            PostHogCrashCustomDataWriter.crashReportsDisabledKey: true,
            PostHogExceptionStepFields.stepsKey: [],
        ], timestamp: Date(), postHog: sut))
        #expect(!PostHogTerminationReport.capture(properties, saved: [PostHogCrashCustomDataWriter.optedOutKey: true],
                                                  timestamp: Date(), postHog: sut))

        sut.close()
    }
}
