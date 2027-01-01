//
//  PostHogRunStateTracker.swift
//  PostHog
//

import Foundation
#if os(iOS) || os(tvOS) || os(visionOS)
    import UIKit
#elseif os(macOS)
    import AppKit
#endif

/// Keeps this run's `PostHogRunState` on disk so the next launch can tell how it ended.
final class PostHogRunStateTracker {
    static let fileName = "posthog.runState.json"
    /// Shared by every tracker in this process, so one reinstalled after opt-in isn't mistaken for a new run.
    static let processLaunchId = UUID().uuidString

    private static let exitLock = NSLock()
    private weak static var exitTracker: PostHogRunStateTracker?
    private static let registerExitHandler: Void = {
        atexit {
            PostHogRunStateTracker.exitLock.withLock { PostHogRunStateTracker.exitTracker }?.markExitedCleanly()
        }
    }()

    #if os(iOS) || os(tvOS) || os(visionOS)
        static let didBecomeActive = UIApplication.didBecomeActiveNotification
        // Not `didEnterBackground`: a user force quitting from the app switcher only makes the app inactive.
        static let willResignActive = UIApplication.willResignActiveNotification
        static let willTerminate: Notification.Name? = UIApplication.willTerminateNotification
        static let didEnterBackground: Notification.Name? = UIApplication.didEnterBackgroundNotification
    #elseif os(macOS)
        static let didBecomeActive = NSApplication.didBecomeActiveNotification
        static let willResignActive = NSApplication.willResignActiveNotification
        static let willTerminate: Notification.Name? = NSApplication.willTerminateNotification
        static let didEnterBackground: Notification.Name? = nil
    #else
        static let didBecomeActive = Notification.Name("PostHogRunStateTracker.didBecomeActive")
        static let willResignActive = Notification.Name("PostHogRunStateTracker.willResignActive")
        static let willTerminate: Notification.Name? = nil
        static let didEnterBackground: Notification.Name? = nil
    #endif

    private let url: URL
    private let notificationCenter: NotificationCenter
    private let isDebuggerAttached: () -> Bool
    private let writeFile: (Data, URL) throws -> Void
    private let lock = NSLock()
    private var state: PostHogRunState
    private var stopped = false
    /// Set once a lifecycle notification updates the state; it's newer than the state sampled at start.
    private var sawTransition = false
    private var observers: [NSObjectProtocol] = []

    init(directory: URL,
         current: PostHogRunState,
         notificationCenter: NotificationCenter = .default,
         isDebuggerAttached: @escaping () -> Bool = PostHogDebugUtils.isDebuggerAttached,
         writeFile: @escaping (Data, URL) throws -> Void = { try $0.write(to: $1, options: .atomic) })
    {
        url = directory.appendingPathComponent(Self.fileName)
        state = current
        self.notificationCenter = notificationCenter
        self.isDebuggerAttached = isDebuggerAttached
        self.writeFile = writeFile
    }

    /// The state of this run as far as it is known now.
    static func currentState() -> PostHogRunState {
        let info = Bundle.main.infoDictionary
        return PostHogRunState(
            pid: ProcessInfo.processInfo.processIdentifier,
            launchId: processLaunchId,
            appVersion: info?["CFBundleShortVersionString"] as? String,
            appBuild: info?["CFBundleVersion"] as? String,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            bootTime: bootTime(),
            isInForeground: false,
            exitedCleanly: false,
            debuggerAttached: PostHogDebugUtils.isDebuggerAttached(),
            updatedAt: Date()
        )
    }

    /// Returns the state the previous run left, then replaces it with this run's.
    ///
    /// - Parameter isActive: Samples whether the app is in the foreground now. Called after the
    ///   lifecycle observers are registered, so a transition during startup isn't missed.
    func start(isActive: () -> Bool) -> PostHogRunState? {
        let previous = (try? Data(contentsOf: url)).flatMap { fromJSONData($0) }.flatMap(PostHogRunState.init(json:))

        observers.append(notificationCenter.addObserver(forName: Self.didBecomeActive, object: nil, queue: nil) { [weak self] _ in
            self?.update(transition: true) { $0.isInForeground = true }
        })
        observers.append(notificationCenter.addObserver(forName: Self.willResignActive, object: nil, queue: nil) { [weak self] _ in
            self?.update(transition: true) { $0.isInForeground = false }
        })
        if let didEnterBackground = Self.didEnterBackground {
            observers.append(notificationCenter.addObserver(forName: didEnterBackground, object: nil, queue: nil) { [weak self] _ in
                self?.update(transition: true) { $0.isInForeground = false }
            })
        }

        let sampledIsActive = isActive()
        lock.withLock {
            guard !stopped else { return }
            if !sawTransition {
                state.isInForeground = sampledIsActive
            }
            writeLocked()
        }
        if let willTerminate = Self.willTerminate {
            observers.append(notificationCenter.addObserver(forName: willTerminate, object: nil, queue: nil) { [weak self] _ in
                self?.markExitedCleanly()
            })
        }

        Self.registerExitHandler
        Self.exitLock.withLock { Self.exitTracker = self }
        return previous
    }

    /// Sets whether the app is in the foreground, when it couldn't be read at start. Ignored after a lifecycle
    /// notification, which is newer.
    func setInitialForeground(_ isActive: Bool) {
        let debuggerAttached = isDebuggerAttached()
        lock.withLock {
            guard !stopped, !sawTransition, !state.exitedCleanly else { return }
            state.isInForeground = isActive
            state.debuggerAttached = state.debuggerAttached || debuggerAttached
            state.updatedAt = Date()
            writeLocked()
        }
    }

    /// Records that the app is about to exit on its own, through `exit()` or `applicationWillTerminate`.
    func markExitedCleanly() {
        update { $0.exitedCleanly = true }
    }

    /// Stops tracking and deletes the saved state, so a later termination of this process isn't reported.
    func stop() {
        Self.exitLock.withLock {
            if Self.exitTracker === self { Self.exitTracker = nil }
        }
        observers.forEach(notificationCenter.removeObserver)
        observers = []
        lock.withLock {
            stopped = true
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func removeSavedState(in directory: URL) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(fileName))
    }

    /// Written synchronously: the process may be killed right after a transition.
    private func update(transition: Bool = false, _ change: (inout PostHogRunState) -> Void) {
        let debuggerAttached = isDebuggerAttached()
        lock.withLock {
            guard !stopped else { return }
            sawTransition = sawTransition || transition
            change(&state)
            state.debuggerAttached = state.debuggerAttached || debuggerAttached
            state.updatedAt = Date()
            writeLocked()
        }
    }

    private func writeLocked() {
        do {
            let data = try JSONSerialization.data(withJSONObject: state.toJSON())
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try writeFile(data, url)
        } catch {
            // The older state left on disk may say foreground, which would turn a later routine kill into a report.
            hedgeLog("Failed to save the run state, deleting the older one: \(error)")
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func bootTime() -> TimeInterval? {
        var bootTime = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, UInt32(mib.count), &bootTime, &size, nil, 0) == 0 else { return nil }
        return TimeInterval(bootTime.tv_sec) + TimeInterval(bootTime.tv_usec) / 1_000_000
    }

    #if TESTING
        var stateForTesting: PostHogRunState { lock.withLock { state } }
    #endif
}
