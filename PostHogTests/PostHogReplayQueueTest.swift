import Foundation
@testable import PostHog
import Testing
import XCTest

// MARK: - Mock Delegate

class MockReplayBufferDelegate: PostHogReplayBufferDelegate {
    var isBuffering: Bool = false
    var didBufferSnapshotCallCount: Int = 0
    var lastReplayQueue: PostHogReplayQueue?
    var currentMaskingGeneration: Int = 0

    func replayQueueDidBufferSnapshot(_ replayQueue: PostHogReplayQueue) {
        didBufferSnapshotCallCount += 1
        lastReplayQueue = replayQueue
    }
}

// MARK: - Tests

@Suite("Replay Queue tests")
class PostHogReplayQueueTests {
    let mockDelegate: MockReplayBufferDelegate

    init() {
        mockDelegate = MockReplayBufferDelegate()
    }

    private func createReplayQueue() -> PostHogReplayQueue {
        // Use unique project token per test to ensure isolated storage
        let uniqueKey = UUID().uuidString
        let config = PostHogConfig(projectToken: uniqueKey, host: "http://localhost:9001")
        let storage = PostHogStorage(config)
        let api = PostHogApi(config)
        let queue = PostHogReplayQueue(config, storage, api, nil)
        // Reset delegate state for each test
        mockDelegate.isBuffering = false
        mockDelegate.didBufferSnapshotCallCount = 0
        mockDelegate.lastReplayQueue = nil
        queue.bufferDelegate = mockDelegate
        // Clear any leftover state
        queue.clear()
        queue.start(disableReachabilityForTesting: true, disableQueueTimerForTesting: true)
        return queue
    }

    private func createTestEvent(_ name: String = "test_event") -> PostHogEvent {
        PostHogEvent(
            event: name,
            distinctId: "test-user",
            properties: ["test": "value"]
        )
    }

    private func waitUntil(timeoutNanoseconds: UInt64 = 1_000_000_000,
                           pollNanoseconds: UInt64 = 10_000_000,
                           condition: () -> Bool) async
    {
        let start = DispatchTime.now().uptimeNanoseconds
        while !condition(), (DispatchTime.now().uptimeNanoseconds - start) < timeoutNanoseconds {
            try? await Task.sleep(nanoseconds: pollNanoseconds)
        }
    }

    @Test("migrates legacy replay queue folder to UUID replay queue")
    func migratesLegacyReplayQueueFolder() throws {
        let uniqueKey = UUID().uuidString
        let config = PostHogConfig(projectToken: uniqueKey, host: "http://localhost:9001")
        let storage = PostHogStorage(config)
        let legacyReplayQueue = storage.url(forKey: .oldReplayQueue)
        let uuidReplayQueue = storage.url(forKey: .replayQeueue)

        try FileManager.default.createDirectory(at: legacyReplayQueue, withIntermediateDirectories: true)
        try "snapshot-1".data(using: .utf8)!
            .write(to: legacyReplayQueue.appendingPathComponent("1698236044.407"))
        try "snapshot-2".data(using: .utf8)!
            .write(to: legacyReplayQueue.appendingPathComponent("1698236045.123"))

        let queue = PostHogReplayQueue(config, storage, PostHogApi(config), nil)

        #expect(!FileManager.default.fileExists(atPath: legacyReplayQueue.path))
        #expect(FileManager.default.fileExists(atPath: uuidReplayQueue.path))
        #expect(queue.depth == 2)

        queue.clear()
    }

    // MARK: - Buffering Mode Tests

    @Test("add routes to buffer when delegate.isBuffering is true")
    func addRoutesToBufferWhenBuffering() {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true

        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        // Events should be in buffer, not inner queue
        #expect(queue.bufferDepth == 2)
        #expect(queue.depth == 0)
    }

    @Test("add routes to inner queue when delegate.isBuffering is false")
    func addRoutesToInnerQueueWhenNotBuffering() {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = false

        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        // Events should be in inner queue, not buffer
        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 2)
    }

    @Test("delegate is notified after each buffered snapshot")
    func delegateNotifiedAfterBuffering() {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true

        #expect(mockDelegate.didBufferSnapshotCallCount == 0)

        queue.add(createTestEvent("snapshot_1"))
        #expect(mockDelegate.didBufferSnapshotCallCount == 1)
        #expect(mockDelegate.lastReplayQueue === queue)

        queue.add(createTestEvent("snapshot_2"))
        #expect(mockDelegate.didBufferSnapshotCallCount == 2)

        queue.add(createTestEvent("snapshot_3"))
        #expect(mockDelegate.didBufferSnapshotCallCount == 3)
    }

    @Test("delegate is not notified when not buffering")
    func delegateNotNotifiedWhenNotBuffering() {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = false

        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        #expect(mockDelegate.didBufferSnapshotCallCount == 0)
    }

    // MARK: - Flush Behavior Tests

    @Test("flush is suppressed when buffering")
    func flushSuppressedWhenBuffering() {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true

        // Add events to buffer
        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        // Flush should be suppressed - buffer should remain
        queue.flush()

        #expect(queue.bufferDepth == 2)
    }

    @Test("flush works when not buffering")
    func flushWorksWhenNotBuffering() async throws {
        let server = MockPostHogServer()
        server.start(snapshotCount: 1)
        defer { server.stop() }

        let config = PostHogConfig(projectToken: UUID().uuidString, host: "http://localhost:9001")
        let storage = PostHogStorage(config)
        storage.reset()
        let api = PostHogApi(config)
        let queue = PostHogReplayQueue(config, storage, api, nil)
        queue.start(disableReachabilityForTesting: true, disableQueueTimerForTesting: true)
        defer { queue.stop() }
        mockDelegate.isBuffering = false
        queue.bufferDelegate = mockDelegate

        // Add events to inner queue
        queue.add(createTestEvent("snapshot_1"))
        #expect(queue.depth == 1)

        // Flush and wait for server to receive snapshot events
        queue.flush()
        try await waitForSnapshotRequest(server)
        // Request arrival precedes the response callback that removes the queued snapshot.
        await waitUntil(timeoutNanoseconds: UInt64(testRequestTimeout * 1_000_000_000)) {
            queue.depth == 0
        }

        #expect(queue.depth == 0)
    }

    // MARK: - Migration Tests

    @Test("migrateBufferToQueue moves events from buffer to inner queue")
    func migrateBufferToQueue() async {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true

        // Add events to buffer
        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))
        queue.add(createTestEvent("snapshot_3"))

        #expect(queue.bufferDepth == 3)
        #expect(queue.depth == 0)

        // Migrate
        queue.migrateBufferToQueue()
        await waitUntil {
            queue.bufferDepth == 0 && queue.depth == 3
        }

        // Buffer should be empty, inner queue should have events
        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 3)
    }

    @Test("a new delegate does not inherit the previous delegate's mask generation")
    func newDelegateResetsBufferedGeneration() async {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true
        mockDelegate.currentMaskingGeneration = 2
        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        let reinstalled = MockReplayBufferDelegate()
        reinstalled.isBuffering = true
        queue.bufferDelegate = reinstalled

        queue.migrateBufferToQueue()
        await waitUntil { queue.depth == 2 }

        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 2)
    }

    @Test("a frame buffered while a mask turns on keeps its own generation and is not migrated")
    func bufferedFrameKeepsItsOwnGeneration() async {
        final class RacingDelegate: PostHogReplayBufferDelegate {
            var isBuffering = true
            var currentCaptureMaskingGeneration: Int? = 0
            private var reads = 0
            // The first read is the queue's stale check; a mask turns on right after it.
            var currentMaskingGeneration: Int {
                reads += 1
                return reads == 1 ? 0 : 1
            }

            func replayQueueDidBufferSnapshot(_: PostHogReplayQueue) {}
        }

        let queue = createReplayQueue()
        let delegate = RacingDelegate()
        queue.bufferDelegate = delegate

        queue.add(createTestEvent("snapshot_1"))
        #expect(queue.bufferDepth == 1)

        queue.migrateBufferToQueue()
        await waitUntil(timeoutNanoseconds: 200_000_000) { queue.depth > 0 }

        #expect(queue.depth == 0)
        #expect(queue.bufferDepth == 1)
    }

    @Test("a clear right after a migration keeps the migrated events and a later one stays buffered")
    @MainActor
    func clearAfterMigrationKeepsMigratedEvents() async {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true
        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        queue.migrateBufferToQueue()
        queue.clearBuffer()
        queue.add(createTestEvent("snapshot_3"))
        await waitUntil {
            queue.depth == 2
        }

        #expect(queue.depth == 2)
        #expect(queue.bufferDepth == 1)
    }

    @Test("a frame buffered after a mask turn-on clears the buffer is migrated")
    func frameBufferedAfterMaskClearIsMigrated() async {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true
        mockDelegate.currentMaskingGeneration = 0
        queue.add(createTestEvent("old_mask"))

        mockDelegate.currentMaskingGeneration = 1
        queue.clearBuffer()
        queue.add(createTestEvent("new_mask"))
        #expect(queue.bufferDepth == 1)

        #expect(queue.migrateBufferToQueue() == true)
        #expect(queue.bufferDepth == 0)
        await waitUntil { queue.depth == 1 }
        #expect(queue.depth == 1)
    }

    @Test("migrateBufferToQueue does nothing when buffer is empty")
    func migrateEmptyBuffer() {
        let queue = createReplayQueue()

        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 0)

        // Migrate empty buffer - should not crash
        queue.migrateBufferToQueue()

        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 0)
    }

    // MARK: - Clear Buffer Tests

    @Test("clearBuffer removes all buffered events")
    func clearBufferRemovesAllEvents() async {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true

        // Add events to buffer
        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        #expect(queue.bufferDepth == 2)

        // Clear buffer
        queue.clearBuffer()
        await waitUntil {
            queue.bufferDepth == 0
        }

        #expect(queue.bufferDepth == 0)
    }

    @Test("clearBuffer does not affect inner queue")
    func clearBufferDoesNotAffectInnerQueue() async {
        let queue = createReplayQueue()

        // Add events to inner queue (not buffering)
        mockDelegate.isBuffering = false
        queue.add(createTestEvent("snapshot_1"))
        #expect(queue.depth == 1)

        // Add events to buffer
        mockDelegate.isBuffering = true
        queue.add(createTestEvent("snapshot_2"))
        #expect(queue.bufferDepth == 1)

        // Clear buffer
        queue.clearBuffer()
        await waitUntil {
            queue.bufferDepth == 0
        }

        // Buffer should be empty, inner queue should be unchanged
        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 1)
    }

    // MARK: - Buffer Duration Tests

    @Test("bufferDuration returns nil when buffer is empty")
    func bufferDurationEmptyBuffer() {
        let queue = createReplayQueue()
        #expect(queue.bufferDuration == nil)
    }

    @Test("bufferDuration returns duration of buffered events")
    func bufferDurationReturnsValue() async throws {
        let queue = createReplayQueue()
        mockDelegate.isBuffering = true

        queue.add(createTestEvent("snapshot_1"))
        try await Task.sleep(nanoseconds: 50_000_000) // 50ms
        queue.add(createTestEvent("snapshot_2"))

        let duration = queue.bufferDuration
        #expect(duration != nil)
        #expect(duration! > 0)
    }

    // MARK: - Clear All Tests

    @Test("clear removes events from both buffer and inner queue")
    func clearRemovesAllEvents() {
        let queue = createReplayQueue()

        // Add to inner queue
        mockDelegate.isBuffering = false
        queue.add(createTestEvent("inner_1"))

        // Add to buffer
        mockDelegate.isBuffering = true
        queue.add(createTestEvent("buffer_1"))

        #expect(queue.depth == 1)
        #expect(queue.bufferDepth == 1)

        // Clear all
        queue.clear()

        #expect(queue.depth == 0)
        #expect(queue.bufferDepth == 0)
    }

    // MARK: - Buffering State Change Tests

    @Test("switching from buffering to not buffering routes new events to inner queue")
    func switchingBufferingState() {
        let queue = createReplayQueue()

        // Start buffering
        mockDelegate.isBuffering = true
        queue.add(createTestEvent("buffered_1"))
        queue.add(createTestEvent("buffered_2"))

        #expect(queue.bufferDepth == 2)
        #expect(queue.depth == 0)

        // Stop buffering
        mockDelegate.isBuffering = false
        queue.add(createTestEvent("direct_1"))

        // New event should go to inner queue
        #expect(queue.bufferDepth == 2)
        #expect(queue.depth == 1)
    }

    @Test("delegate can trigger migration from callback")
    func delegateCanTriggerMigration() async {
        let queue = createReplayQueue()

        // Create a delegate that migrates after 3 events
        class MigratingDelegate: PostHogReplayBufferDelegate {
            var isBuffering: Bool = true
            var callCount = 0

            func replayQueueDidBufferSnapshot(_ replayQueue: PostHogReplayQueue) {
                callCount += 1
                if callCount >= 3 {
                    isBuffering = false
                    replayQueue.migrateBufferToQueue()
                }
            }
        }

        let migratingDelegate = MigratingDelegate()
        queue.bufferDelegate = migratingDelegate

        // Add events
        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))

        #expect(queue.bufferDepth == 2)
        #expect(queue.depth == 0)

        // Third event should trigger migration
        queue.add(createTestEvent("snapshot_3"))
        await waitUntil {
            queue.bufferDepth == 0 && queue.depth == 3
        }

        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 3)
        #expect(migratingDelegate.isBuffering == false)
    }

    @Test("events added while migration is running are not re-buffered")
    func eventsDuringMigrationGoToInnerQueue() {
        let queue = createReplayQueue()

        final class SlowMigratingDelegate: PostHogReplayBufferDelegate {
            var isBuffering: Bool = true
            var callCount = 0
            let enteredMigration = DispatchSemaphore(value: 0)
            let continueMigration = DispatchSemaphore(value: 0)

            func replayQueueDidBufferSnapshot(_ replayQueue: PostHogReplayQueue) {
                callCount += 1
                guard callCount >= 3 else { return }

                // Critical ordering: stop buffering first, then migrate.
                isBuffering = false
                enteredMigration.signal()
                _ = continueMigration.wait(timeout: .now() + 2)
                replayQueue.migrateBufferToQueue()
            }
        }

        let slowDelegate = SlowMigratingDelegate()
        queue.bufferDelegate = slowDelegate

        queue.add(createTestEvent("snapshot_1"))
        queue.add(createTestEvent("snapshot_2"))
        #expect(queue.bufferDepth == 2)
        #expect(queue.depth == 0)

        // Trigger migration on a background thread and pause inside delegate callback.
        // Off the main thread migration runs inline, so add() returns once it finishes.
        let migrationFinished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            queue.add(self.createTestEvent("snapshot_3"))
            migrationFinished.signal()
        }

        let entered = slowDelegate.enteredMigration.wait(timeout: .now() + 2)
        #expect(entered == .success)

        // While migration is paused, new events should bypass the buffer.
        queue.add(createTestEvent("snapshot_4"))

        slowDelegate.continueMigration.signal()
        #expect(migrationFinished.wait(timeout: .now() + 5) == .success)

        #expect(queue.bufferDepth == 0)
        #expect(queue.depth == 4)
    }
}
