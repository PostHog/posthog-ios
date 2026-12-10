//
//  PostHogCrashReportProcessorTest.swift
//  PostHogTests
//
//  Created by Ioannis Josephides on 22/12/2025.
//

import Foundation
@testable import PostHog
import Testing

#if (os(iOS) || os(macOS) || os(tvOS)) && (!SWIFT_PACKAGE || CrashReporting)
    import PHPLCrashReporter

    /// A live report snapshots every thread while the process keeps running, so a thread starting or
    /// exiting mid-snapshot occasionally yields a report that can't be decoded. Retry a few times.
    private func makeLiveCrashReport() throws -> PHPLCrashReport {
        let reporter = try #require(PHPLCrashReporter(configuration: PHPLCrashReporterConfig.defaultConfiguration()))
        var lastError: Error?
        for _ in 0 ..< 5 {
            do {
                return try PHPLCrashReport(data: reporter.generateLiveReportAndReturnError())
            } catch {
                lastError = error
            }
        }
        throw try #require(lastError)
    }

    @Suite("PostHogCrashReportProcessor Tests")
    struct PostHogCrashReportProcessorTest {
        // MARK: - Malformed Report Tests

        @Suite("Decode Malformed Report")
        struct DecodeMalformedReportTests {
            private func crashFile(payload: [UInt8]) -> Data {
                Data("plcrash".utf8) + Data([1]) + Data(payload)
            }

            @Test("rejects a field tag that overflows 32 bits", arguments: [
                [UInt8]([0x88, 0xFF, 0xFF, 0xFF, 0x7F, 0x00]),
                [UInt8]([0xF8, 0xFF, 0xFF, 0xFF, 0xFF, 0x00]),
            ])
            func rejectsOverflowingTag(payload: [UInt8]) {
                #expect(throws: (any Error).self) {
                    try PHPLCrashReport(data: crashFile(payload: payload))
                }
            }

            @Test("rejects a truncated length-prefixed message")
            func rejectsTruncatedMessage() {
                // Field 1 (system_info) claims 0x7F bytes, but only one follows.
                #expect(throws: (any Error).self) {
                    try PHPLCrashReport(data: crashFile(payload: [0x0A, 0x7F, 0x00]))
                }
            }
        }

        // MARK: - Live Report Tests

        @Suite("Process Live Report")
        struct ProcessLiveReportTests {
            let config = PostHogErrorTrackingConfig()

            @Test("processes live crash report")
            func processesLiveCrashReport() throws {
                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                #expect(properties["$exception_level"] as? String == "fatal")
                #expect(properties["$exception_source"] as? String == "ios.crash_reporter")
                #expect(properties["$exception_list"] != nil)
            }

            @Test("live report contains exception list")
            func liveReportContainsExceptionList() throws {
                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let exceptionList = properties["$exception_list"] as? [[String: Any]]
                #expect(exceptionList != nil)
                #expect(exceptionList!.count > 0)
            }

            @Test("live report exception has type and mechanism")
            func liveReportExceptionHasTypeAndMechanism() throws {
                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let exceptionList = properties["$exception_list"] as? [[String: Any]]
                let exception = exceptionList?.first

                #expect(exception?["type"] != nil)

                let mechanism = exception?["mechanism"] as? [String: Any]
                #expect(mechanism != nil)
                let mechHandled = mechanism?["handled"] as? Bool
                #expect(mechHandled == false)
                let mechSynthetic = mechanism?["synthetic"] as? Bool
                #expect(mechSynthetic == false)
                #expect(mechanism?["exception_id"] as? Int == 0)
            }

            @Test("live report contains stack trace")
            func liveReportContainsStackTrace() throws {
                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let exceptionList = properties["$exception_list"] as? [[String: Any]]
                let exception = exceptionList?.first
                let stacktrace = exception?["stacktrace"] as? [String: Any]

                #expect(stacktrace != nil)
                let stType = stacktrace?["type"] as? String
                #expect(stType == "raw")

                let frames = stacktrace?["frames"] as? [[String: Any]]
                #expect(frames != nil)
                #expect(frames!.count > 0)
            }

            @Test("live report frames have instruction addresses")
            func liveReportFramesHaveInstructionAddresses() throws {
                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let exceptionList = properties["$exception_list"] as? [[String: Any]]
                let exc = exceptionList?.first
                let stacktrace = exc?["stacktrace"] as? [String: Any]
                let frames = stacktrace?["frames"] as? [[String: Any]]

                for frame in frames ?? [] {
                    let addr = frame["instruction_addr"] as? String
                    #expect(addr != nil)
                    #expect(addr?.hasPrefix("0x") == true)
                }
            }

            @Test("live report contains debug images")
            func liveReportContainsDebugImages() throws {
                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let debugImages = properties["$debug_images"] as? [[String: Any]]
                #expect(debugImages != nil)
                #expect(debugImages!.count > 0)
            }

            @Test("debug images have required fields")
            func debugImagesHaveRequiredFields() throws {
                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let debugImages = properties["$debug_images"] as? [[String: Any]]
                let image = debugImages?.first

                let imgType = image?["type"] as? String
                #expect(imgType == "macho")
                let codeFile = image?["code_file"] as? String
                #expect(codeFile != nil)
                let imageAddr = image?["image_addr"] as? String
                #expect(imageAddr != nil)
                let imageSize = image?["image_size"] as? UInt64
                #expect(imageSize != nil)
            }
        }

        // MARK: - Crash Timestamp Tests

        @Suite("Crash Timestamp")
        struct CrashTimestampTests {
            @Test("extracts crash timestamp from report")
            func extractsCrashTimestamp() throws {
                let report = try makeLiveCrashReport()

                let timestamp = PostHogCrashReportProcessor.getCrashTimestamp(report)

                #expect(timestamp != nil)
                #expect(timestamp!.timeIntervalSinceNow < 60)
                #expect(timestamp!.timeIntervalSinceNow > -60)
            }
        }

        // MARK: - In-App Detection Tests

        @Suite("In-App Detection")
        struct InAppDetectionTests {
            @Test("marks frames as in-app based on config")
            func marksFramesAsInApp() throws {
                let config = PostHogErrorTrackingConfig()
                config.inAppIncludes = ["xctest"]

                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let exceptionList = properties["$exception_list"] as? [[String: Any]]
                let exc = exceptionList?.first
                let stacktrace = exc?["stacktrace"] as? [String: Any]
                let frames = stacktrace?["frames"] as? [[String: Any]]

                let inAppFrames = frames?.filter { $0["in_app"] as? Bool == true }
                #expect(inAppFrames != nil)
            }

            @Test("marks system frames as not in-app")
            func marksSystemFramesAsNotInApp() throws {
                let config = PostHogErrorTrackingConfig()

                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let exceptionList = properties["$exception_list"] as? [[String: Any]]
                let exc = exceptionList?.first
                let stacktrace = exc?["stacktrace"] as? [String: Any]
                let frames = stacktrace?["frames"] as? [[String: Any]]

                let systemFrames = frames?.filter { frame in
                    let module = frame["module"] as? String ?? ""
                    return module.hasPrefix("libsystem") || module == "Foundation"
                }

                for frame in systemFrames ?? [] {
                    let inApp = frame["in_app"] as? Bool
                    #expect(inApp == false)
                }
            }
        }

        // MARK: - Thread ID Tests

        @Suite("Thread ID")
        struct ThreadIDTests {
            @Test("exception has thread ID")
            func exceptionHasThreadId() throws {
                let config = PostHogErrorTrackingConfig()

                let report = try makeLiveCrashReport()

                let properties = PostHogCrashReportProcessor.processReport(report, config: config)

                let exceptionList = properties["$exception_list"] as? [[String: Any]]
                let exception = exceptionList?.first

                #expect(exception?["thread_id"] != nil)
            }
        }

        // MARK: - Crash Info Type Tests

        @Suite("Crash Info Type")
        struct CrashInfoTypeTests {
            @Test("parses Swift fatal error type")
            func parsesSwiftFatalErrorType() {
                #expect(PostHogCrashReportProcessor.swiftFatalErrorType(from: nil) == nil)
                #expect(PostHogCrashReportProcessor.swiftFatalErrorType(from: "  \n") == nil)

                #expect(PostHogCrashReportProcessor.swiftFatalErrorType(
                    from: "Fatal error: Unexpectedly found nil while unwrapping an Optional value: file ExampleApp/ViewController.swift, line 53\n"
                ) == "Fatal error")

                #expect(PostHogCrashReportProcessor.swiftFatalErrorType(
                    from: "Assertion failed: This should NEVER happen: file ExampleApp/AnotherClass.swift, line 24\n"
                ) == "Assertion failed")

                #expect(PostHogCrashReportProcessor.swiftFatalErrorType(
                    from: "PostHogExample/SwiftCrashTriggers.swift:78: Fatal error: Intentional assertionFailure for crash testing"
                ) == "Fatal error")

                #expect(PostHogCrashReportProcessor.swiftFatalErrorType(
                    from: "BUG IN CLIENT: dispatch_sync called on queue already owned by current thread"
                ) == nil)

                #expect(PostHogCrashReportProcessor.swiftFatalErrorType(
                    from: "ExampleApp/ViewController.m:53: Fatal error: Objective-C source should not parse as Swift fatal"
                ) == nil)
            }

            @Test("sanitizes crash info message")
            func sanitizesCrashInfoMessage() {
                let message = "\nFatal error: file ExampleApp/AnotherClass.swift, line 24\n"
                #expect(PostHogCrashReportProcessor.sanitizeCrashInfoMessage(message) == "Fatal error: file ExampleApp/AnotherClass.swift, line 24")
            }
        }
    }
#endif
