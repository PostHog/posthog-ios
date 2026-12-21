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
    /// When this run's tracking started. Anything it saved was written after this.
    var startedAt: Date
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
            "started_at": startedAt.timeIntervalSince1970,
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

    init(pid: Int32, launchId: String, startedAt: Date, appVersion: String?, appBuild: String?, osVersion: String, bootTime: TimeInterval?,
         isInForeground: Bool, exitedCleanly: Bool, debuggerAttached: Bool, updatedAt: Date)
    {
        self.pid = pid
        self.launchId = launchId
        self.startedAt = startedAt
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
              let startedAt = (json["started_at"] as? NSNumber)?.doubleValue,
              let osVersion = json["os_version"] as? String,
              let updatedAt = (json["updated_at"] as? NSNumber)?.doubleValue
        else { return nil }
        self.init(
            pid: pid,
            launchId: launchId,
            startedAt: Date(timeIntervalSince1970: startedAt),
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

        postHog.captureInternal(
            "$exception",
            distinctId: saved["distinct_id"] as? String,
            properties: properties,
            timestamp: timestamp,
            options: saved["options"] as? [String: Any],
            skipBuildProperties: true
        )
        return true
    }
}
