#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation

    /// A captured network request passed to the session replay request masking callback.
    ///
    /// Mutate and return this object to customize what is recorded, or return `nil` to drop the request from replay.
    @objc(PostHogCapturedNetworkRequest) public class PostHogCapturedNetworkRequest: NSObject {
        /// The request URL string with any embedded userinfo credentials already stripped.
        @objc public var url: String

        /// The HTTP method (for example, `"GET"` or `"POST"`), if available.
        @objc public var method: String?

        /// The HTTP response status code, if a response was received.
        @objc public var statusCode: NSNumber?

        /// The lowercased request headers with sensitive values redacted, or `nil` when header capture is disabled.
        @objc public var requestHeaders: [String: String]?

        /// The lowercased response headers with sensitive values redacted, or `nil` when header capture is disabled or no HTTP response was received.
        @objc public var responseHeaders: [String: String]?

        /// The captured request body string (or a redaction, size, or deny-list marker), or `nil` when body capture is disabled or no body was captured.
        @objc public var requestBody: String?

        /// The captured response body string (or a redaction, size, or deny-list marker), or `nil` when body capture is disabled or no body was captured.
        @objc public var responseBody: String?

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
        @objc public init(
            url: String,
            method: String? = nil,
            statusCode: NSNumber? = nil,
            requestHeaders: [String: String]? = nil,
            responseHeaders: [String: String]? = nil,
            requestBody: String? = nil,
            responseBody: String? = nil
        ) {
            self.url = url
            self.method = method
            self.statusCode = statusCode
            self.requestHeaders = requestHeaders
            self.responseHeaders = responseHeaders
            self.requestBody = requestBody
            self.responseBody = responseBody
            super.init()
        }
    }
#endif
