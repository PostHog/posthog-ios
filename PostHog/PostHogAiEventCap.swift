//
//  PostHogAiEventCap.swift
//  PostHog
//

import Foundation

/// The largest AI event the SDK sends for one project. It starts at `startingBytes`, follows the
/// `captureAiMaxEventBytes` option, and then the cap capture reports for the project's token.
final class PostHogAiEventCap {
    static let startingBytes = 12_000_000
    static let ceilingBytes = 48_000_000
    /// A learned cap below this is ignored, like a malformed one. The option keeps its own range.
    static let learnedFloorBytes = 1_000_000
    /// Room for the rest of the event: the limits above measure the properties, the queue measures the whole event.
    static let headroomBytes = 64 * 1024
    static let headerName = "PostHog-Max-Event-Bytes"

    private let option: Int?
    private let storage: PostHogStorage?
    private let lock = NSLock()
    private var learned: Int?
    private var warned = false

    /// - Parameters:
    ///   - configuredBytes: `captureAiMaxEventBytes`; a value of 0 or less means unset.
    ///   - storage: Where the learned cap persists. Its folder is already per project token.
    init(configuredBytes: Int, storage: PostHogStorage?) {
        if configuredBytes > Self.ceilingBytes {
            hedgeLog("Warning: captureAiMaxEventBytes \(configuredBytes) is over the \(Self.ceilingBytes) byte ceiling, using \(Self.ceilingBytes).")
            option = Self.ceilingBytes
        } else {
            option = configuredBytes > 0 ? configuredBytes : nil
        }
        self.storage = storage
        learned = storage?.getInt(forKey: .aiMaxEventBytes).flatMap { Self.validCap($0) }
        warnIfOptionExceedsLearnedCap()
    }

    /// The largest serialized AI event the SDK sends, headroom included.
    var limitBytes: Int {
        lock.withLock { Self.effectiveLimit(option: option, learned: learned) } + Self.headroomBytes
    }

    /// Learns the cap from a `PostHog-Max-Event-Bytes` response header. A missing or malformed value changes nothing.
    func observe(header: String?) {
        guard let header, header.utf8.allSatisfy({ (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains($0) }),
              let value = Int(header)
        else { return }
        observe(value)
    }

    /// Learns the cap from a value capture reported, such as a refused event's `limit`. A value outside
    /// `learnedFloorBytes` to `ceilingBytes` changes nothing.
    func observe(_ value: Int) {
        guard let cap = Self.validCap(value) else { return }
        let changed = lock.withLock {
            defer { learned = cap }
            return learned != cap
        }
        guard changed else { return }
        storage?.setInt(forKey: .aiMaxEventBytes, contents: cap)
        warnIfOptionExceedsLearnedCap()
    }

    private static func validCap(_ value: Int) -> Int? {
        (learnedFloorBytes ... ceilingBytes).contains(value) ? value : nil
    }

    private static func effectiveLimit(option: Int?, learned: Int?) -> Int {
        guard let learned else { return option ?? startingBytes }
        return min(option ?? learned, learned)
    }

    /// One warning per client, naming both numbers, never event content.
    private func warnIfOptionExceedsLearnedCap() {
        let numbers: (option: Int, cap: Int)? = lock.withLock {
            guard !warned, let option, let learned, learned < option else { return nil }
            warned = true
            return (option, learned)
        }
        guard let numbers else { return }
        hedgeLog("Warning: captureAiMaxEventBytes is \(numbers.option) bytes but this project's cap is \(numbers.cap); larger AI events lose their content.")
    }
}

extension PostHogEvent {
    /// Properties that hold an AI event's prompts, outputs and tools.
    static let aiContentProperties = ["$ai_input", "$ai_output", "$ai_output_choices", "$ai_input_state", "$ai_output_state", "$ai_tools"]

    var hasAiContent: Bool {
        Self.aiContentProperties.contains { !isNullValue(properties[$0]) }
    }

    /// A copy without the AI content properties, or `nil` when the event has none. The copy records why
    /// and how large the properties were, so the event keeps its metadata and says what is missing.
    func removingAiContent() -> PostHogEvent? {
        guard hasAiContent else { return nil }
        var kept = properties.filter { !Self.aiContentProperties.contains($0.key) }
        kept["$ai_content_removal_reason"] = "event_too_large"
        kept["$ai_event_bytes_before_removal"] = toJSONData(droppingNullProperties(properties))?.count ?? 0
        return PostHogEvent(
            event: event,
            distinctId: distinctId,
            properties: kept,
            options: options,
            timestamp: timestamp,
            uuid: uuid,
            projectToken: projectToken
        )
    }
}
