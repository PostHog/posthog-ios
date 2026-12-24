#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation

    /// A captured network request passed to the session replay request masking callback.
    ///
    /// Mutate and return this object to customize what is recorded, or return `nil` to drop the request from replay.
    @objc(PostHogCapturedNetworkRequest) public class PostHogCapturedNetworkRequest: NSObject {
        /// The request URL string with any embedded userinfo credentials and URL fragment already stripped.
        @objc public var url: String

        /// The HTTP method (for example, `"GET"` or `"POST"`), if available.
        @objc public var method: String?

        /// The HTTP response status code, if a response was received.
        @objc public var statusCode: NSNumber?

        /// The lowercased request headers with sensitive values redacted, or `nil` when header capture is disabled.
        @objc public var requestHeaders: [String: String]?

        /// The lowercased response headers with sensitive values redacted, or `nil` when header capture is disabled or no HTTP response was received.
        @objc public var responseHeaders: [String: String]?

        /// The captured request body string (or a size or deny-list marker), or `nil` when body capture is disabled or no body was captured.
        @objc public var requestBody: String?

        /// The captured response body string (or a size or deny-list marker), or `nil` when body capture is disabled or no body was captured.
        @objc public var responseBody: String?

        /// The request start timestamp in epoch milliseconds.
        @objc public var timestamp: Int64

        /// The request duration in milliseconds, or `nil` when completion timing was not observed.
        @objc public var duration: NSNumber?

        /// The transfer size in bytes, or `nil` when unknown or omitted.
        @objc public var transferSize: NSNumber?

        /// Creates a captured network request snapshot for inspection or modification before recording.
        ///
        /// - Parameters:
        ///   - url: The request URL string.
        ///   - method: The HTTP method, if available.
        ///   - statusCode: The HTTP response status code, if available.
        ///   - requestHeaders: Captured request headers, if any.
        ///   - responseHeaders: Captured response headers, if any.
        ///   - requestBody: Captured request body or marker string, if any.
        ///   - responseBody: Captured response body or marker string, if any.
        ///   - timestamp: The request start timestamp in epoch milliseconds.
        ///   - duration: The request duration in milliseconds, if observed.
        ///   - transferSize: The transfer size in bytes, if known.
        @objc public init(
            url: String,
            method: String? = nil,
            statusCode: NSNumber? = nil,
            requestHeaders: [String: String]? = nil,
            responseHeaders: [String: String]? = nil,
            requestBody: String? = nil,
            responseBody: String? = nil,
            timestamp: Int64 = 0,
            duration: NSNumber? = nil,
            transferSize: NSNumber? = nil
        ) {
            self.url = url
            self.method = method
            self.statusCode = statusCode
            self.requestHeaders = requestHeaders
            self.responseHeaders = responseHeaders
            self.requestBody = requestBody
            self.responseBody = responseBody
            self.timestamp = timestamp
            self.duration = duration
            self.transferSize = transferSize
            super.init()
        }
    }
#endif
