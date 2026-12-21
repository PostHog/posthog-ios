//
//  PostHogMemoryPressureMonitor.swift
//  PostHog
//

import Foundation
#if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
    import os
#endif
#if os(iOS) || os(tvOS) || os(visionOS)
    import UIKit
#endif

/// Records the app's memory state whenever the system reports memory pressure, so a later
/// out-of-memory report shows how close the app was to its limit.
final class PostHogMemoryPressureMonitor {
    static let footprintKey = "$memory_footprint_bytes"
    static let availableKey = "$memory_available_bytes"
    static let pressureKey = "$memory_pressure"
    static let pressureEventsKey = "$memory_pressure_events"
    static let pressureAtKey = "$memory_pressure_at"

    private let onChange: ([String: Any]) -> Void
    private let notificationCenter: NotificationCenter
    private let lock = NSLock()
    private var source: DispatchSourceMemoryPressure?
    private var memoryWarningObserver: NSObjectProtocol?
    private var events = 0

    init(notificationCenter: NotificationCenter = .default, onChange: @escaping ([String: Any]) -> Void) {
        self.notificationCenter = notificationCenter
        self.onChange = onChange
    }

    func start() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        source.setEventHandler { [weak self, weak source] in
            guard let self, let source else { return }
            self.record(source.data.contains(.critical) ? "critical" : "warning")
        }
        #if os(iOS) || os(tvOS) || os(visionOS)
            // UIKit's warning can come without a kernel pressure event, e.g. when the app nears its own limit.
            let observer = notificationCenter.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification,
                                                          object: nil, queue: nil)
            { [weak self] _ in
                self?.record("warning")
            }
        #else
            let observer: NSObjectProtocol? = nil
        #endif
        lock.withLock {
            self.source = source
            memoryWarningObserver = observer
        }
        source.resume()
    }

    func stop() {
        let observer = lock.withLock { () -> NSObjectProtocol? in
            source?.cancel()
            source = nil
            defer { memoryWarningObserver = nil }
            return memoryWarningObserver
        }
        if let observer {
            notificationCenter.removeObserver(observer)
        }
    }

    /// Held from counting through delivery, so an older sample can't overwrite a newer one.
    private let recordLock = NSLock()

    func record(_ level: String, date: Date = Date()) {
        recordLock.lock()
        defer { recordLock.unlock() }
        let count = lock.withLock { () -> Int in
            events += 1
            return events
        }
        var memory: [String: Any] = [
            Self.pressureKey: level,
            Self.pressureEventsKey: count,
            Self.pressureAtKey: toISO8601String(date),
        ]
        memory[Self.footprintKey] = Self.footprint()
        memory[Self.availableKey] = Self.availableMemory()
        onChange(memory)
    }

    /// The figure the system compares against the app's memory limit.
    static func footprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
    }

    /// How much more the app can allocate before reaching its limit.
    static func availableMemory() -> UInt64? {
        #if os(iOS) || os(tvOS) || os(watchOS) || os(visionOS)
            let available = os_proc_available_memory()
            return available > 0 ? UInt64(available) : nil
        #else
            return nil
        #endif
    }
}
