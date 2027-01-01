//
//  PostHogErrorTrackingConfig.swift
//  PostHog
//
//  Created by Ioannis Josephides on 11/11/2025.
//

import Foundation

/// Configuration for error tracking and exception capture.
///
/// This class controls how exceptions are captured and processed,
/// including which stack trace frames are marked as "in-app" code.
@objc public class PostHogErrorTrackingConfig: NSObject {
    // MARK: - Crash Reporting

    #if !SWIFT_PACKAGE || CrashReporting
        /// Enable crash autocapture
        ///
        /// When enabled, the SDK will capture the following crash types:
        /// - Mach exceptions (e.g., `EXC_BAD_ACCESS`, `EXC_CRASH`)
        /// - POSIX signals (e.g., `SIGSEGV`, `SIGABRT`, `SIGBUS`)
        /// - Uncaught `NSException`s
        ///
        /// Crashes are persisted to disk and sent as `$exception` events with level "fatal" **on the next app launch**
        ///
        /// - Note: Crash reporting is automatically disabled when a debugger is attached,
        ///   as the debugger intercepts signals before the crash handler can process them.
        ///
        /// Default: false
        private var _autoCapture: Bool = false

        /// Whether crash autocapture is enabled.
        ///
        /// When enabled, fatal crashes are persisted and sent as `$exception` events on the next launch.
        /// With Swift Package Manager, this is only available with the `CrashReporting` package trait, which is enabled by default.
        /// Before SDK version 3.57.3, Swift crashes appear as `SIGTRAP` without the actual error message.
        /// Default: `false`.
        @available(watchOS, unavailable, message: "Crash autocapture is not available on watchOS")
        @available(visionOS, unavailable, message: "Crash autocapture is not available on visionOS")
        @objc public var autoCapture: Bool {
            get { _autoCapture }
            set { _autoCapture = newValue }
        }

        /// Whether to report when the system likely killed the app for using too much memory.
        ///
        /// The system ends such an app with a signal no crash handler can catch, so the SDK infers it
        /// on the next launch: the previous run was in the foreground and didn't crash, exit, get
        /// updated, or end with a reboot. It's reported as a fatal `OutOfMemory` `$exception` with no
        /// stack trace and `$exception_source` `ios.low_memory_kill`, with the app's memory state at
        /// the last memory warning, if there was one.
        ///
        /// This is a heuristic: a kill by the system watchdog, for example because the main thread
        /// was blocked for too long, is reported the same way. Kills while a debugger was attached
        /// aren't reported.
        ///
        /// From iOS 27, when the app is built with Xcode 27 or later, MetricKit reports out-of-memory
        /// terminations with a stack trace whether or not this is enabled, and the SDK doesn't infer them.
        ///
        /// Both kinds of report have the app's memory at the last memory warning, if there was one. These use
        /// the same names as the Android SDK but iOS's own measures, so don't compare values across platforms:
        /// - `$memory_footprint_bytes`: the app's memory footprint (`phys_footprint`), the figure the system
        ///   compares against the app's memory limit. On Android it's the app's total PSS.
        /// - `$memory_available_bytes`: how much more the app can allocate before reaching its limit
        ///   (`os_proc_available_memory`). On Android it's the memory still available on the whole device.
        /// - `$memory_pressure`: `warning` or `critical`, from the system's memory pressure events. A UIKit
        ///   memory warning has no level of its own, so it keeps an earlier `critical` until pressure is
        ///   back to normal.
        /// - `$memory_pressure_events` and `$memory_pressure_at`: how many warnings the run got, and when the
        ///   last one arrived.
        ///
        /// Only works while exception autocapture is on: `autoCapture` must be `true`, and exception
        /// autocapture must not be turned off in your PostHog project settings. There's no separate project
        /// setting for this option. Only iOS and tvOS apps; it does nothing in app extensions or in iPhone
        /// and iPad apps running on a Mac.
        ///
        /// Default: `false`.
        @available(watchOS, unavailable, message: "Low memory kill detection is not available on watchOS")
        @available(visionOS, unavailable, message: "Low memory kill detection is not available on visionOS")
        @available(macOS, unavailable, message: "Low memory kill detection is not available on macOS")
        @available(macCatalyst, unavailable, message: "Low memory kill detection is not available on Mac Catalyst")
        @objc public var captureLowMemoryKills: Bool {
            get { _captureLowMemoryKills }
            set { _captureLowMemoryKills = newValue }
        }

        private var _captureLowMemoryKills: Bool = false
    #endif

    // MARK: - In-App Detection Configuration

    /// List of package/bundle identifiers to be considered in-app frames
    ///
    /// Takes precedence over `inAppExcludes`.
    /// If a frame's module matches any prefix in this list,
    /// it will be marked as in-app.
    ///
    /// Example:
    /// ```swift
    /// config.errorTrackingConfig.inAppIncludes += [
    ///     "MySharedFramework",
    ///     "SharedUtils"
    /// ]
    /// ```
    ///
    /// **Default behavior:**
    /// - Automatically includes main bundle identifier
    /// - Automatically includes executable name
    ///
    /// Append to this list instead of assigning it. Assigning removes the defaults, so frames
    /// from your app's executable are no longer in-app.
    ///
    /// **Precedence:** Priority 1 (highest)
    @objc public var inAppIncludes: [String] = []

    /// List of package/bundle identifiers to be excluded from in-app frames
    ///
    /// Frames matching these prefixes will be marked as not in-app,
    /// unless they also match `inAppIncludes` (which takes precedence).
    ///
    /// Example:
    /// ```swift
    /// config.errorTrackingConfig.inAppExcludes = [
    ///     "Alamofire",
    ///     "SDWebImage"
    /// ]
    /// ```
    ///
    /// **Precedence:** Priority 2 (after inAppIncludes)
    @objc public var inAppExcludes: [String] = []

    /// Whether stack trace frames from a binary that no other rule matches are considered in-app.
    ///
    /// - If `false` (default): only frames from your app's executable and from binaries
    ///   matching `inAppIncludes` are in-app. Frames from other frameworks, such as
    ///   third-party dynamic frameworks, are not.
    /// - If `true`: frames from every binary are in-app, except system frameworks and
    ///   binaries matching `inAppExcludes`.
    ///
    /// Code linked statically into your app, such as most Swift packages, is part of your
    /// app's executable, so it's in-app either way. If your app ships its own code in a
    /// dynamic framework whose name doesn't start with your app's executable name or bundle
    /// identifier, add that framework's name to `inAppIncludes`.
    ///
    /// **Precedence:** Priority 4 (final fallback)
    ///
    /// Default: false
    @objc public var inAppByDefault: Bool = false

    // MARK: - Exception Steps

    /// Configuration for exception steps (breadcrumb-style context records).
    ///
    /// Steps recorded via `PostHogSDK.addExceptionStep(_:properties:)` accumulate over the run and
    /// are attached to every captured `$exception` as `$exception_steps`, giving the error tracking
    /// UI a timeline of recent activity before each error.
    @objc public var exceptionSteps = PostHogExceptionStepsConfig()

    // MARK: - Exception Filtering

    /// Exception types to drop instead of sending them as `$exception` events.
    ///
    /// Applies to every `$exception` event, including crash autocapture and
    /// `captureException(_:)`. An exception is dropped when any entry in its
    /// `$exception_list` has a `type` (for an `NSException`, its `name`) that
    /// exactly matches a value in this list. Matching is case-sensitive.
    ///
    /// ```swift
    /// config.errorTrackingConfig.ignoredExceptionTypes = ["MyCustomException"]
    /// ```
    ///
    /// Default: `[]`.
    @objc public var ignoredExceptionTypes: [String] = []

    // MARK: - Initialization

    /// Creates an error tracking configuration with default in-app frame detection.
    override public init() {
        super.init()

        // Auto-add main bundle identifier
        inAppIncludes.append(getBundleIdentifier())

        // Auto-add executable name
        // This helps catch app code when bundle ID might not be in module name
        if let executableName = Bundle.main.object(forInfoDictionaryKey: "CFBundleExecutable") as? String {
            inAppIncludes.append(executableName)
        }
    }
}

/// Configuration for exception steps (breadcrumb-style context records).
///
/// Steps accumulate in a FIFO buffer bounded by a UTF-8 byte budget and are attached to every
/// captured `$exception`. On a fatal crash they are persisted with the crash context and attached
/// to the crash `$exception` on the next launch.
@objc public class PostHogExceptionStepsConfig: NSObject {
    /// Whether exception steps are recorded and attached to exceptions.
    ///
    /// When `false`, `addExceptionStep(_:properties:)` is a no-op and no steps are attached.
    ///
    /// Default: `true`.
    @objc public var enabled: Bool = true

    /// Maximum total UTF-8 byte size of the buffered steps.
    ///
    /// When adding a step would exceed this budget, the oldest steps are evicted first. A single
    /// step larger than the budget is rejected outright.
    ///
    /// Default: `32768` (32 KB).
    @objc public var maxBytes: Int = 32768
}
