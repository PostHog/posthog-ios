//
//  PostHogLowMemoryKillDetector.swift
//  PostHog
//

import Foundation

/// What a run left on disk for the next launch to tell whether the system killed it.
struct PostHogRunState: Equatable {
    var pid: Int32
    /// Unique per process: a state written by this process isn't a previous run's.
    var launchId: String
    var appVersion: String?
    var appBuild: String?
    var osVersion: String
    var bootTime: TimeInterval?
    var isInForeground: Bool
    var exitedCleanly: Bool
    var debuggerAttached: Bool
    var updatedAt: Date

    func toJSON() -> [String: Any] {
        var json: [String: Any] = [
            "pid": pid,
            "launch_id": launchId,
            "os_version": osVersion,
            "foreground": isInForeground,
            "exited_cleanly": exitedCleanly,
            "debugger_attached": debuggerAttached,
            "updated_at": updatedAt.timeIntervalSince1970,
        ]
        json["app_version"] = appVersion
        json["app_build"] = appBuild
        json["boot_time"] = bootTime
        return json
    }

    init(pid: Int32, launchId: String, appVersion: String?, appBuild: String?, osVersion: String, bootTime: TimeInterval?,
         isInForeground: Bool, exitedCleanly: Bool, debuggerAttached: Bool, updatedAt: Date)
    {
        self.pid = pid
        self.launchId = launchId
        self.appVersion = appVersion
        self.appBuild = appBuild
        self.osVersion = osVersion
        self.bootTime = bootTime
        self.isInForeground = isInForeground
        self.exitedCleanly = exitedCleanly
        self.debuggerAttached = debuggerAttached
        self.updatedAt = updatedAt
    }

    init?(json: [String: Any]) {
        guard let pid = (json["pid"] as? NSNumber)?.int32Value,
              let launchId = json["launch_id"] as? String,
              let osVersion = json["os_version"] as? String,
              let updatedAt = (json["updated_at"] as? NSNumber)?.doubleValue
        else { return nil }
        self.init(
            pid: pid,
            launchId: launchId,
            appVersion: json["app_version"] as? String,
            appBuild: json["app_build"] as? String,
            osVersion: osVersion,
            bootTime: (json["boot_time"] as? NSNumber)?.doubleValue,
            isInForeground: json["foreground"] as? Bool ?? false,
            exitedCleanly: json["exited_cleanly"] as? Bool ?? false,
            debuggerAttached: json["debugger_attached"] as? Bool ?? false,
            updatedAt: Date(timeIntervalSince1970: updatedAt)
        )
    }
}

/// Infers that the previous run was killed by the system, most likely for exceeding its memory
/// limit, by ruling out every termination that can be explained.
///
/// Such a kill is a SIGKILL that nothing in-process can observe. A watchdog kill (e.g. a main thread
/// hang at launch) looks the same, so this is a heuristic.
enum PostHogLowMemoryKillDetector {
    static let exceptionType = "OutOfMemory"
    static let exceptionValue = "The app was likely terminated by the system for exceeding its memory limit"
    static let exceptionSource = "ios.low_memory_kill"
    /// `kern.boottime` can shift slightly with clock adjustments.
    static let bootTimeTolerance: TimeInterval = 10

    static func wasLowMemoryKill(previous: PostHogRunState, current: PostHogRunState, hasPendingCrashReport: Bool) -> Bool {
        if previous.launchId == current.launchId { return false }
        // Crashed: the crash reporter covers it.
        if hasPendingCrashReport { return false }
        if previous.exitedCleanly { return false }
        // The system terminates background apps routinely, and force quitting goes through the background.
        if !previous.isInForeground { return false }
        // Stopping the app from Xcode kills it.
        if previous.debuggerAttached { return false }
        // Updates relaunch the app.
        if previous.appVersion != current.appVersion || previous.appBuild != current.appBuild { return false }
        if previous.osVersion != current.osVersion { return false }
        // A reboot or a dead battery ends the process too.
        guard let previousBoot = previous.bootTime, let currentBoot = current.bootTime,
              abs(previousBoot - currentBoot) <= bootTimeTolerance
        else { return false }
        return true
    }

    static let pendingKillsFileName = "posthog.pendingLowMemoryKills.json"
    /// Bounds the file if the project's setting stays unknown across many kills.
    static let maxPendingKills = 10

    /// Saves a kill found before the project's autocapture setting is known. Callers serialize access.
    static func savePendingKill(_ context: [String: Any], timestamp: Date, in directory: URL) {
        var kills = loadPendingKills(in: directory).map { kill -> [String: Any] in
            ["context": kill.context, "timestamp": kill.timestamp.timeIntervalSince1970]
        }
        kills.append(["context": context, "timestamp": timestamp.timeIntervalSince1970])
        let url = directory.appendingPathComponent(pendingKillsFileName)
        guard let data = try? JSONSerialization.data(withJSONObject: Array(kills.suffix(maxPendingKills))) else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            hedgeLog("Saving a pending low memory kill failed: \(error)")
        }
    }

    /// Kills saved with `savePendingKill`, oldest first. Ones older than the saved contexts' age limit are left out.
    /// Deletes the file if it's corrupt or has none left, since it holds identity and event properties.
    static func loadPendingKills(in directory: URL) -> [(context: [String: Any], timestamp: Date)] {
        let url = directory.appendingPathComponent(pendingKillsFileName)
        // A file that can't be read is kept: it may only be locked by data protection.
        guard let data = try? Data(contentsOf: url) else { return [] }
        let saved = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] ?? []
        let oldest = Date().addingTimeInterval(-PostHogProcessContextStore.maxAge).timeIntervalSince1970
        let kills = saved.compactMap { kill -> (context: [String: Any], timestamp: Date)? in
            guard let context = kill["context"] as? [String: Any],
                  let timestamp = (kill["timestamp"] as? NSNumber)?.doubleValue, timestamp >= oldest
            else { return nil }
            return (context, Date(timeIntervalSince1970: timestamp))
        }
        if kills.isEmpty {
            removePendingKills(in: directory)
        }
        return kills
    }

    static func removePendingKills(in directory: URL) {
        try? FileManager.default.removeItem(at: directory.appendingPathComponent(pendingKillsFileName))
    }

    static func exceptionProperties() -> [String: Any] {
        [
            "$exception_level": "fatal",
            "$exception_source": exceptionSource,
            "$exception_list": [[
                "type": exceptionType,
                "value": exceptionValue,
                "mechanism": [
                    "type": "memory_exception",
                    "handled": false,
                    "synthetic": true,
                    "exception_id": 0,
                ],
            ]],
        ]
    }
}

/// Reports a termination found on a later launch as an `$exception`, attributed to the saved
/// context of the process it happened in.
enum PostHogTerminationReport {
    /// Memory state at the last memory warning, saved in the process context.
    static let memoryKey = "$memory"

    /// - Returns: false when the report was dropped.
    @discardableResult
    static func capture(_ reportProperties: [String: Any], saved: [String: Any]?, timestamp: Date, postHog: PostHogSDK) -> Bool {
        // Without a context there's no sign the user agreed to diagnostics.
        guard let saved else {
            hedgeLog("Termination report dropped: the process saved no context")
            return false
        }
        if saved[PostHogCrashCustomDataWriter.optedOutKey] as? Bool == true {
            hedgeLog("Termination report dropped: it was recorded while opted out")
            return false
        }
        // Saved before the event context was, e.g. only steps or markers: there's no user to attribute it to.
        guard saved["event_properties"] != nil else {
            hedgeLog("Termination report dropped: the process saved no event context")
            return false
        }

        let eventProperties = saved["event_properties"] as? [String: Any] ?? [:]
        var properties = eventProperties.merging(reportProperties) { _, new in new }
        if let steps = saved[PostHogExceptionStepFields.stepsKey] as? [[String: Any]], !steps.isEmpty {
            properties[PostHogExceptionStepFields.stepsKey] = steps
        }
        if let memory = saved[memoryKey] as? [String: Any] {
            properties.merge(memory) { _, new in new }
        }

        return postHog.captureInternal(
            "$exception",
            distinctId: saved["distinct_id"] as? String,
            properties: properties,
            timestamp: timestamp,
            options: saved["options"] as? [String: Any],
            skipBuildProperties: true
        ) != nil
    }
}
