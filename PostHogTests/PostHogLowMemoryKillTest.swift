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
        PostHogRunState(pid: 42, launchId: launchId, appVersion: appVersion,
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

@Suite("Pending low memory kills")
final class PostHogPendingLowMemoryKillsTest {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pendingkills-\(UUID().uuidString)")
    var file: URL { directory.appendingPathComponent(PostHogLowMemoryKillDetector.pendingKillsFileName) }

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func save(_ user: String, age: TimeInterval = 0) {
        PostHogLowMemoryKillDetector.savePendingKill(["distinct_id": user], timestamp: Date().addingTimeInterval(-age), in: directory)
    }

    private func loadedUsers() -> [String?] {
        PostHogLowMemoryKillDetector.loadPendingKills(in: directory).map { $0.context["distinct_id"] as? String }
    }

    @Test("loads saved kills oldest first until they are removed")
    func loadsOldestFirst() {
        save("first", age: 60)
        save("second")
        #expect(loadedUsers() == ["first", "second"])

        PostHogLowMemoryKillDetector.removePendingKills(in: directory)
        #expect(loadedUsers().isEmpty)
    }

    @Test("drops the oldest kills over the limit")
    func dropsOldestOverLimit() {
        let limit = PostHogLowMemoryKillDetector.maxPendingKills
        for index in 0 ..< limit + 2 {
            save("\(index)")
        }
        #expect(loadedUsers() == (2 ..< limit + 2).map { "\($0)" })
    }

    @Test("leaves out expired kills and keeps the others")
    func leavesOutExpiredKills() {
        save("expired", age: PostHogProcessContextStore.maxAge + 60)
        save("recent")
        #expect(loadedUsers() == ["recent"])
    }

    @Test("deletes the file once every kill in it has expired")
    func deletesFullyExpiredFile() {
        save("expired", age: PostHogProcessContextStore.maxAge + 60)
        #expect(FileManager.default.fileExists(atPath: file.path))

        #expect(loadedUsers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("deletes a corrupt file")
    func deletesCorruptFile() throws {
        try Data("not json".utf8).write(to: file)

        #expect(loadedUsers().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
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
        PostHogRunState(pid: 1, launchId: launchId, appVersion: "1.0", appBuild: "1", osVersion: "26.0", bootTime: 1000,
                        isInForeground: false, exitedCleanly: false, debuggerAttached: false, updatedAt: Date())
    }

    private func makeTracker(launchId: String,
                             writeFile: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) }) -> PostHogRunStateTracker
    {
        PostHogRunStateTracker(directory: directory, current: current(launchId: launchId), notificationCenter: center,
                               isDebuggerAttached: { false }, writeFile: writeFile)
    }

    private struct WriteFailed: Error {}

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

    @Test("only takes the context saved by the killed launch, not another with the same process ID")
    func takesContextOfTheKilledLaunchOnly() throws {
        let contexts = directory.appendingPathComponent("contexts")
        try FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: [
            "distinct_id": "earlier-user",
            PostHogProcessContextStore.launchIdKey: "earlier-launch",
        ]).write(to: contexts.appendingPathComponent("7.json"))

        #expect(PostHogProcessContextStore.takeContext(in: contexts, pid: 7, launchId: "killed-launch") == nil)
        let taken = PostHogProcessContextStore.takeContext(in: contexts, pid: 7, launchId: "earlier-launch")
        #expect(taken?.context["distinct_id"] as? String == "earlier-user")
        #expect(PostHogProcessContextStore.takeContext(in: contexts, pid: 7, launchId: "earlier-launch") == nil)
    }

    @Test("ignores and deletes a context older than the store's age limit")
    func ignoresExpiredContext() throws {
        let contexts = directory.appendingPathComponent("contexts")
        try FileManager.default.createDirectory(at: contexts, withIntermediateDirectories: true)
        let file = contexts.appendingPathComponent("7.json")
        try JSONSerialization.data(withJSONObject: [PostHogProcessContextStore.launchIdKey: "killed-launch"]).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-PostHogProcessContextStore.maxAge - 60)], ofItemAtPath: file.path
        )

        #expect(PostHogProcessContextStore.takeContext(in: contexts, pid: 7, launchId: "killed-launch") == nil)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test("the crash context carries this launch's ID")
    func crashContextCarriesLaunchId() throws {
        var persisted: [Data] = []
        let writer = PostHogCrashCustomDataWriter(write: { _ in }, persist: { persisted.append($0) })
        writer.setContext(["distinct_id": "user"])
        let saved = try #require(persisted.last.flatMap { fromJSONData($0) })
        #expect(saved[PostHogProcessContextStore.launchIdKey] as? String == PostHogRunStateTracker.processLaunchId)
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

    @Test("the foreground state sampled later is kept unless a lifecycle change came first")
    func initialForegroundSampledLater() {
        let tracker = makeTracker(launchId: "first")
        _ = tracker.start(isActive: { false })
        tracker.setInitialForeground(true)
        #expect(tracker.stateForTesting.isInForeground == true)

        let other = makeTracker(launchId: "second")
        _ = other.start(isActive: { false })
        center.post(name: PostHogRunStateTracker.willResignActive, object: nil)
        other.setInitialForeground(true)
        #expect(other.stateForTesting.isInForeground == false)
    }

    @Test("a failed write deletes the saved state instead of leaving an older one")
    func failedWriteDeletesState() {
        var failWrites = false
        let tracker = makeTracker(launchId: "first") { data, url in
            if failWrites { throw WriteFailed() }
            try data.write(to: url, options: .atomic)
        }
        _ = tracker.start(isActive: { true })
        let url = directory.appendingPathComponent(PostHogRunStateTracker.fileName)
        #expect(FileManager.default.fileExists(atPath: url.path))

        // As with a full disk: the replacement fails and the file still says foreground.
        failWrites = true
        center.post(name: PostHogRunStateTracker.willResignActive, object: nil)

        let saved = (try? Data(contentsOf: url)).flatMap { fromJSONData($0) }.flatMap(PostHogRunState.init(json:))
        #expect(saved?.isInForeground != true)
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

    @Test("a memory warning without a level keeps the critical level of an earlier pressure event")
    func warningKeepsCriticalLevel() {
        var levels: [String] = []
        let monitor = PostHogMemoryPressureMonitor { levels.append($0[PostHogMemoryPressureMonitor.pressureKey] as? String ?? "") }
        monitor.record("warning")
        monitor.record("critical")
        monitor.recordMemoryWarning()

        monitor.pressureReturnedToNormal()
        monitor.recordMemoryWarning()

        #expect(levels == ["warning", "critical", "critical", "warning"])
    }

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
            PostHogExceptionStepFields.stepsKey: [],
        ], timestamp: Date(), postHog: sut))
        #expect(!PostHogTerminationReport.capture(properties, saved: [PostHogCrashCustomDataWriter.optedOutKey: true],
                                                  timestamp: Date(), postHog: sut))

        sut.optOut()
        #expect(!PostHogTerminationReport.capture(properties, saved: ["event_properties": ["$session_id": "killed-session"]],
                                                  timestamp: Date(), postHog: sut))

        sut.close()
    }
}
