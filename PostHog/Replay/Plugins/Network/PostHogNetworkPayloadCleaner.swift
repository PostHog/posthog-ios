#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation
    internal import PostHogObjCExceptionSupport

    enum PostHogNetworkBodyInput: Equatable {
        case none
        case data(Data)
        case deniedHost
        case declaredTooLarge
        case streamedTooLarge
        case uncapturable

        var copiedByteCount: Int {
            if case let .data(data) = self {
                return data.count
            }
            return 0
        }
    }

    enum PostHogPreparedBody: Equatable {
        case none
        case marker(String)
        case decoded(String)

        var value: String? {
            switch self {
            case .none:
                return nil
            case let .marker(value), let .decoded(value):
                return value
            }
        }
    }

    private final class BoxedNetworkMaskBlock: NSObject, Sendable {
        @objc let block: @Sendable (PostHogCapturedNetworkRequest) -> PostHogCapturedNetworkRequest?

        init(block: @escaping @Sendable (PostHogCapturedNetworkRequest) -> PostHogCapturedNetworkRequest?) {
            self.block = block
        }
    }

    enum PostHogNetworkPayloadCleaner {
        static let maxBodySizeBytes = 1_000_000
        static let bodyTooLargeMarker = "[SessionReplay] Body too large to record (> 1000000 bytes)"
        static let redactedHeaderValue = "redacted"

        private static let sensitiveHeaderNames: Set<String> = [
            "authorization",
            "x-forwarded-for",
            "cookie",
            "set-cookie",
            "x-api-key",
            "x-real-ip",
            "remote-addr",
            "forwarded",
            "proxy-authorization",
            "x-csrf-token",
            "x-csrftoken",
            "x-xsrf-token",
            "location",
        ]

        private static let sensitiveHeaderSubstrings = [
            "auth",
            "token",
            "secret",
            "session",
            "api-key",
            "apikey",
            "api_key",
            "credential",
            "password",
            "passwd",
            "cookie",
            "csrf",
            "xsrf",
            "appcheck",
            "jwt",
        ]

        private static let binaryContentTypeSubstrings = [
            "image/",
            "video/",
            "audio/",
            "font/",
            "application/octet-stream",
            "application/pdf",
            "application/zip",
            "application/wasm",
            "application/proto",
            "+proto",
            "application/x-protobuf",
            "application/protobuf",
            "application/x-google-protobuf",
            "application/vnd.google.protobuf",
            "application/grpc",
        ]

        private static let hostDenyList = [
            ".lr-ingest.io",
            ".ingest.sentry.io",
            ".clarity.ms",
            "google-analytics.com",
            "analytics.google.com",
            "nr-data.net",
            "datadoghq.com",
            "datadoghq.eu",
            "ddog-gov.com",
            "segment.io",
            "rudderstack.com",
            "amplitude.com",
            "mixpanel.com",
            "hotjar.com",
            "hotjar.io",
            "fullstory.com",
        ]

        private static let sensitiveBodyKeywords = [
            "password",
            "secret",
            "passwd",
            "api_key",
            "apikey",
            "auth",
            "credentials",
            "mysql_pwd",
            "privatekey",
            "private_key",
            "token",
        ]

        private static let sensitiveBodyKeywordEntries: [(keyword: String, bytes: [UInt8])] =
            sensitiveBodyKeywords.map { ($0, Array($0.utf8)) }

        private static let candidateCardLengths = [19, 16, 15, 14, 13]

        static func isSupportedHTTPURL(_ url: URL?) -> Bool {
            guard let scheme = url?.scheme?.lowercased() else {
                return false
            }
            return scheme == "http" || scheme == "https"
        }

        static func isWebSocketUpgradeRequest(_ request: URLRequest?) -> Bool {
            guard let request else {
                return false
            }
            return headerValues(named: "upgrade", in: request.allHTTPHeaderFields)
                .contains { $0.lowercased().contains("websocket") }
        }

        static func hasNonIdentityContentEncoding(_ rawHeaders: [AnyHashable: Any]?) -> Bool {
            for rawValue in headerValues(named: "content-encoding", in: rawHeaders) {
                for token in rawValue.split(separator: ",") {
                    let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !normalized.isEmpty, normalized != "identity" {
                        return true
                    }
                }
            }
            return false
        }

        static func isResponseStatusBodyless(_ statusCode: Int) -> Bool {
            (100 ... 199).contains(statusCode) || statusCode == 204 || statusCode == 304
        }

        static func stripCredentials(from urlString: String) -> String {
            stripCredentials(rawString: urlString, components: URLComponents(string: urlString))
        }

        static func stripCredentials(from url: URL) -> String {
            stripCredentials(rawString: url.absoluteString, components: URLComponents(url: url, resolvingAgainstBaseURL: false))
        }

        static func isSensitiveHeader(_ headerName: String) -> Bool {
            let lower = headerName.lowercased()
            return sensitiveHeaderNames.contains(lower) || sensitiveHeaderSubstrings.contains { lower.contains($0) }
        }

        static func cleanHeaders(_ rawHeaders: [AnyHashable: Any]?) -> [String: String] {
            guard let rawHeaders, !rawHeaders.isEmpty else {
                return [:]
            }

            var cleaned: [String: String] = [:]
            cleaned.reserveCapacity(rawHeaders.count)
            var firstOriginalKeyByLower: [String: String] = [:]
            firstOriginalKeyByLower.reserveCapacity(rawHeaders.count)
            var collisions: [String: [(originalKey: String, value: String)]] = [:]

            for (rawKey, rawValue) in rawHeaders {
                let originalKey = String(describing: rawKey)
                let normalizedKey = originalKey.lowercased()
                if collisions[normalizedKey] != nil {
                    collisions[normalizedKey]?.append((originalKey: originalKey, value: String(describing: rawValue)))
                } else if let existingOriginalKey = firstOriginalKeyByLower[normalizedKey],
                          let existingValue = cleaned[normalizedKey]
                {
                    collisions[normalizedKey] = [
                        (originalKey: existingOriginalKey, value: existingValue),
                        (originalKey: originalKey, value: String(describing: rawValue)),
                    ]
                } else if isSensitiveHeader(normalizedKey) {
                    cleaned[normalizedKey] = redactedHeaderValue
                } else {
                    firstOriginalKeyByLower[normalizedKey] = originalKey
                    cleaned[normalizedKey] = String(describing: rawValue)
                }
            }

            for (normalizedKey, entries) in collisions {
                cleaned[normalizedKey] = entries
                    .sorted { $0.originalKey < $1.originalKey }
                    .map(\.value)
                    .joined(separator: ", ")
            }

            return cleaned
        }

        static func contentType(from rawHeaders: [AnyHashable: Any]?) -> String? {
            guard let rawValue = headerValue(named: "content-type", in: rawHeaders) else {
                return nil
            }
            let text = String(describing: rawValue).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }

        static func declaredContentLength(from rawHeaders: [AnyHashable: Any]?) -> Int64? {
            guard let rawValue = headerValue(named: "content-length", in: rawHeaders) else {
                return nil
            }
            if let number = rawValue as? NSNumber {
                guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
                return number.int64Value
            }
            let text = String(describing: rawValue).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return Int64(text)
        }

        static func isBinaryContentType(_ contentType: String?) -> Bool {
            guard let lower = contentType?.lowercased(), !lower.isEmpty else {
                return false
            }
            return binaryContentTypeSubstrings.contains { lower.contains($0) }
        }

        static func isEventStreamContentType(_ contentType: String?) -> Bool {
            guard let lower = contentType?.lowercased(), !lower.isEmpty else {
                return false
            }
            return lower.contains("text/event-stream")
        }

        static func normalizeHostname(_ host: String?) -> String? {
            guard var normalized = host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  !normalized.isEmpty
            else {
                return nil
            }
            while normalized.hasSuffix(".") {
                normalized.removeLast()
            }
            return normalized.isEmpty ? nil : normalized
        }

        static func isHostDenied(_ hostname: String) -> Bool {
            deniedHostMarker(forHost: hostname) != nil
        }

        static func deniedHostMarker(for url: URL?) -> String? {
            deniedHostMarker(forHost: url?.host)
        }

        static func deniedHostMarker(responseURL: URL?, requestURL: URL?) -> String? {
            deniedHostMarker(for: responseURL) ?? deniedHostMarker(for: requestURL)
        }

        static func prepareRequestBody(
            input: PostHogNetworkBodyInput,
            url: URL?,
            rawHeaders: [AnyHashable: Any]?,
            contentTypeOverride: String? = nil
        ) -> PostHogPreparedBody {
            // Step 1: Absent, empty, or excluded bodies are omitted before the deny list.
            if input == .uncapturable {
                return .none
            }

            let declaredLength = declaredContentLength(from: rawHeaders)
            if declaredLength == 0 {
                return .none
            }

            guard requestHasBody(input: input, declaredLength: declaredLength) else {
                return .none
            }

            let requestContentType = contentTypeOverride ?? contentType(from: rawHeaders)
            if isExcludedRequestContent(contentType: requestContentType, rawHeaders: rawHeaders) {
                return .none
            }

            // Step 2: Host deny list takes precedence over size markers.
            if let deniedMarker = deniedHostMarker(for: url) {
                return .marker(deniedMarker)
            }

            // Step 3: Declared Content-Length over 1,000,000 bytes.
            if isRequestBodyTooLarge(declaredLength: declaredLength, input: input) {
                return .marker(bodyTooLargeMarker)
            }

            // Step 4: Bounded copy, strict text decoding, and ASCII control-character check.
            return finalizeStep4Body(input: input, contentType: requestContentType)
        }

        // swiftlint:disable:next function_parameter_count
        static func prepareResponseBody(
            input: PostHogNetworkBodyInput,
            sawBodyBytes: Bool,
            httpMethod: String?,
            response: URLResponse?,
            error: Error?,
            url: URL?
        ) -> PostHogPreparedBody {
            // Step 1: Absent, bodyless, or excluded responses are omitted before the deny list.
            if input == .uncapturable {
                return .none
            }

            guard let httpResponse = response as? HTTPURLResponse else {
                return .none
            }

            let rawHeaders = httpResponse.allHeaderFields
            let declaredLength = declaredContentLength(from: rawHeaders)
            if isBodylessResponse(httpMethod: httpMethod, statusCode: httpResponse.statusCode, declaredLength: declaredLength) {
                return .none
            }

            // Inspect only the actual Content-Type header; httpResponse.mimeType guesses from URL extensions.
            let responseContentType = contentType(from: rawHeaders)
            if isExcludedResponseContentType(responseContentType) {
                return .none
            }

            if isEmptyCompletedResponse(error: error, declaredLength: declaredLength, input: input, sawBodyBytes: sawBodyBytes) {
                return .none
            }

            // Step 2: Host deny list applies once response headers arrive, even if a later error occurred.
            if let deniedMarker = deniedHostMarker(responseURL: httpResponse.url, requestURL: url) {
                return .marker(deniedMarker)
            }

            // Step 3: Declared Content-Length over 1,000,000 bytes (kept even on later errors).
            if isResponseBodyTooLarge(declaredLength: declaredLength, expectedLength: httpResponse.expectedContentLength, input: input) {
                return .marker(bodyTooLargeMarker)
            }

            // Step 4: Omit errored/cancelled bodies, then enforce cap, strict decoding, and control-char checks.
            if error != nil {
                return .none
            }

            return finalizeStep4Body(input: input, contentType: responseContentType)
        }

        static func scrubBody(_ body: String, label: String) -> String {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            let bytes = Array(trimmed.utf8)

            if containsCreditCardNumber(in: bytes) || containsSSN(in: bytes) {
                return "[SessionRecording] \(label) body redacted"
            }

            if let keyword = firstSensitiveBodyKeyword(in: bytes) {
                return "[SessionRecording] \(label) body redacted as might contain: \(keyword)"
            }

            return body
        }

        static func invokeMaskCallback(
            _ callback: @escaping @Sendable (PostHogCapturedNetworkRequest) -> PostHogCapturedNetworkRequest?,
            with request: PostHogCapturedNetworkRequest,
            onException: (NSException) -> Void
        ) -> PostHogCapturedNetworkRequest? {
            let box = BoxedNetworkMaskBlock(block: callback)
            var caughtException: NSException?
            let result = PHObjCExceptionCatcher.invokeBlock(from: box, with: request) { exception in
                caughtException = exception
            } as? PostHogCapturedNetworkRequest

            if let caughtException {
                onException(caughtException)
                return nil
            }

            return result
        }

        // swiftlint:disable:next function_parameter_count
        static func apply(
            to sample: NetworkSample,
            requestURL: URL?,
            rawRequestHeaders: [AnyHashable: Any]?,
            requestContentType: String? = nil,
            requestBodyInput: PostHogNetworkBodyInput,
            response: URLResponse?,
            responseBodyInput: PostHogNetworkBodyInput,
            sawResponseBodyBytes: Bool,
            error: Error?,
            captureHeaders: Bool,
            captureBodies: Bool,
            maskCallback: (@Sendable (PostHogCapturedNetworkRequest) -> PostHogCapturedNetworkRequest?)?,
            onMaskException: ((NSException) -> Void)? = nil
        ) -> NetworkSample? {
            var updatedSample = sample
            let cleanedURL = requestURL.map(stripCredentials(from:)) ?? sample.name.map(stripCredentials(from:)) ?? ""
            if requestURL != nil || sample.name != nil {
                updatedSample.name = cleanedURL
            }

            let effectiveURL = requestURL ?? URL(string: cleanedURL)
            let requestHeaders = captureHeaders ? cleanHeaders(rawRequestHeaders) : nil
            let responseHeaders: [String: String]? = if captureHeaders, let httpResponse = response as? HTTPURLResponse {
                cleanHeaders(httpResponse.allHeaderFields)
            } else {
                nil
            }

            let preparedRequestBody: PostHogPreparedBody = captureBodies
                ? prepareRequestBody(
                    input: requestBodyInput,
                    url: effectiveURL,
                    rawHeaders: rawRequestHeaders,
                    contentTypeOverride: requestContentType
                )
                : .none
            let preparedResponseBody: PostHogPreparedBody = captureBodies
                ? prepareResponseBody(
                    input: responseBodyInput,
                    sawBodyBytes: sawResponseBodyBytes,
                    httpMethod: sample.httpMethod,
                    response: response,
                    error: error,
                    url: effectiveURL
                )
                : .none

            if let maskCallback {
                let sampleTimestamp = sample.timeOrigin.toMillis()
                let request = PostHogCapturedNetworkRequest(
                    url: cleanedURL,
                    method: sample.httpMethod,
                    statusCode: sample.responseStatus.map { NSNumber(value: $0) },
                    requestHeaders: requestHeaders,
                    responseHeaders: responseHeaders,
                    requestBody: preparedRequestBody.value,
                    responseBody: preparedResponseBody.value,
                    timestamp: sampleTimestamp,
                    duration: sample.duration.map { NSNumber(value: $0) },
                    transferSize: sample.decodedBodySize.map { NSNumber(value: $0) }
                )
                guard let masked = invokeMaskCallback(maskCallback, with: request, onException: { exception in
                    onMaskException?(exception)
                }) else {
                    return nil
                }

                if masked.timestamp != sampleTimestamp {
                    updatedSample = NetworkSample(
                        sessionId: sample.sessionId,
                        timeOrigin: Date(timeIntervalSince1970: TimeInterval(masked.timestamp) / 1_000.0),
                        url: masked.url
                    )
                    updatedSample.initiatorType = sample.initiatorType
                } else {
                    updatedSample.name = masked.url
                }
                updatedSample.httpMethod = masked.method
                updatedSample.responseStatus = masked.statusCode?.intValue
                updatedSample.duration = masked.duration?.int64Value
                updatedSample.decodedBodySize = masked.transferSize?.int64Value
                updatedSample.requestHeaders = masked.requestHeaders
                updatedSample.responseHeaders = masked.responseHeaders
                updatedSample.requestBody = masked.requestBody
                updatedSample.responseBody = masked.responseBody
                return updatedSample
            }

            updatedSample.requestHeaders = requestHeaders
            updatedSample.responseHeaders = responseHeaders
            updatedSample.requestBody = applyDefaultScrub(to: preparedRequestBody, label: "Request")
            updatedSample.responseBody = applyDefaultScrub(to: preparedResponseBody, label: "Response")
            return updatedSample
        }

        private static func applyDefaultScrub(to prepared: PostHogPreparedBody, label: String) -> String? {
            switch prepared {
            case .none:
                return nil
            case let .marker(marker):
                return marker
            case let .decoded(text):
                return scrubBody(text, label: label)
            }
        }

        private static func deniedHostMarker(forHost host: String?) -> String? {
            guard let normalized = normalizeHostname(host),
                  hostDenyList.contains(where: { normalized.hasSuffix($0) })
            else {
                return nil
            }
            return "\(normalized) is in deny list"
        }

        private static func stripCredentials(rawString: String, components: @autoclosure () -> URLComponents?) -> String {
            guard rawString.utf8.contains(0x40) || rawString.utf8.contains(0x23) else {
                return rawString
            }
            guard var parsed = components() else {
                return stripCredentialsFallback(rawString)
            }
            guard parsed.user != nil || parsed.password != nil || parsed.fragment != nil || rawString.utf8.contains(0x23) else {
                return rawString
            }
            parsed.user = nil
            parsed.password = nil
            parsed.fragment = nil
            return parsed.string ?? stripCredentialsFallback(rawString)
        }

        private static func stripCredentialsFallback(_ urlString: String) -> String {
            var result = urlString
            if let schemeRange = result.range(of: "://") {
                let afterScheme = result[schemeRange.upperBound...]
                let authorityEnd = afterScheme.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? afterScheme.endIndex
                let authority = afterScheme[..<authorityEnd]
                if let atIndex = authority.lastIndex(of: "@") {
                    result = String(result[..<schemeRange.upperBound]) + String(afterScheme[afterScheme.index(after: atIndex)...])
                }
            }
            if let hashIndex = result.firstIndex(of: "#") {
                result = String(result[..<hashIndex])
            }
            return result
        }

        private static func headerValue(named targetLowercaseName: String, in rawHeaders: [AnyHashable: Any]?) -> Any? {
            guard let rawHeaders, !rawHeaders.isEmpty else {
                return nil
            }

            var bestKey: String?
            var bestValue: Any?
            for (rawKey, rawValue) in rawHeaders {
                let originalKey = String(describing: rawKey)
                guard originalKey.lowercased() == targetLowercaseName else { continue }
                if let currentBest = bestKey {
                    if originalKey < currentBest {
                        bestKey = originalKey
                        bestValue = rawValue
                    }
                } else {
                    bestKey = originalKey
                    bestValue = rawValue
                }
            }
            return bestValue
        }

        private static func headerValues(named targetLowercaseName: String, in rawHeaders: [AnyHashable: Any]?) -> [String] {
            guard let rawHeaders, !rawHeaders.isEmpty else {
                return []
            }

            var values: [String] = []
            for (rawKey, rawValue) in rawHeaders where String(describing: rawKey).lowercased() == targetLowercaseName {
                values.append(String(describing: rawValue))
            }
            return values
        }

        private static func requestHasBody(input: PostHogNetworkBodyInput, declaredLength: Int64?) -> Bool {
            switch input {
            case .deniedHost, .declaredTooLarge, .streamedTooLarge:
                return true
            case let .data(data):
                return !data.isEmpty
            case .none:
                return (declaredLength ?? 0) > 0
            case .uncapturable:
                return false
            }
        }

        static func isExcludedRequestContent(contentType: String?, rawHeaders: [AnyHashable: Any]?) -> Bool {
            isBinaryContentType(contentType) || hasNonIdentityContentEncoding(rawHeaders)
        }

        static func isExcludedResponseContentType(_ contentType: String?) -> Bool {
            isBinaryContentType(contentType) || isEventStreamContentType(contentType)
        }

        static func isBodylessResponse(httpMethod: String?, statusCode: Int, declaredLength: Int64?) -> Bool {
            httpMethod?.uppercased() == "HEAD" || isResponseStatusBodyless(statusCode) || declaredLength == 0
        }

        static func isEmptyCompletedResponse(
            error: Error?,
            declaredLength: Int64?,
            input: PostHogNetworkBodyInput,
            sawBodyBytes: Bool
        ) -> Bool {
            error == nil && (declaredLength ?? 0) <= 0 && !hasResponseBodyBytes(input: input, sawBodyBytes: sawBodyBytes)
        }

        static func isRequestBodyTooLarge(declaredLength: Int64?, input: PostHogNetworkBodyInput) -> Bool {
            (declaredLength ?? 0) > Int64(maxBodySizeBytes) || input == .declaredTooLarge
        }

        static func isResponseBodyTooLarge(declaredLength: Int64?, expectedLength: Int64, input: PostHogNetworkBodyInput) -> Bool {
            (declaredLength ?? -1) > Int64(maxBodySizeBytes)
                || (declaredLength == nil && expectedLength > Int64(maxBodySizeBytes))
                || input == .declaredTooLarge
        }

        private static func finalizeStep4Body(input: PostHogNetworkBodyInput, contentType: String?) -> PostHogPreparedBody {
            if input == .streamedTooLarge {
                return .marker(bodyTooLargeMarker)
            }

            guard case let .data(data) = input, !data.isEmpty else {
                return .none
            }

            if data.count > maxBodySizeBytes {
                return .marker(bodyTooLargeMarker)
            }

            guard let decoded = decodeStrictTextBody(data, contentType: contentType) else {
                return .none
            }

            return .decoded(decoded)
        }

        private static func hasResponseBodyBytes(input: PostHogNetworkBodyInput, sawBodyBytes: Bool) -> Bool {
            if sawBodyBytes {
                return true
            }
            switch input {
            case .deniedHost, .declaredTooLarge, .streamedTooLarge:
                return true
            case let .data(data):
                return !data.isEmpty
            case .none, .uncapturable:
                return false
            }
        }

        private static func decodeStrictTextBody(_ data: Data, contentType: String?) -> String? {
            if let encoding = stringEncoding(fromIANACharsetName: charset(fromContentType: contentType)) {
                guard let text = String(data: data, encoding: encoding),
                      !containsDisallowedControlByte(text.utf8)
                else {
                    return nil
                }
                return text
            }

            guard !containsDisallowedControlByte(data),
                  let text = String(bytes: data, encoding: .utf8)
            else {
                return nil
            }
            return text
        }

        private static func containsDisallowedControlByte<S: Sequence>(_ bytes: S) -> Bool where S.Element == UInt8 {
            bytes.contains { ($0 < 0x20 && $0 != 0x09 && $0 != 0x0A && $0 != 0x0D) || $0 == 0x7F }
        }

        private static func stringEncoding(fromIANACharsetName name: String?) -> String.Encoding? {
            guard let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
                return nil
            }
            let cfEncoding = CFStringConvertIANACharSetNameToEncoding(trimmed as CFString)
            guard cfEncoding != kCFStringEncodingInvalidId else { return nil }
            let nsEncoding = CFStringConvertEncodingToNSStringEncoding(cfEncoding)
            return String.Encoding(rawValue: nsEncoding)
        }

        private static func charset(fromContentType contentType: String?) -> String? {
            guard let contentType else { return nil }
            for parameter in contentType.split(separator: ";").dropFirst() {
                let trimmed = parameter.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.lowercased().hasPrefix("charset=") else { continue }
                let rawValue = trimmed.dropFirst("charset=".count).trimmingCharacters(in: .whitespacesAndNewlines)
                let unquoted = rawValue.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return unquoted.isEmpty ? nil : unquoted
            }
            return nil
        }

        private static func lowercaseASCII(_ byte: UInt8) -> UInt8 {
            (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
        }

        private static func firstSensitiveBodyKeyword(in bytes: [UInt8]) -> String? {
            let count = bytes.count
            for entry in sensitiveBodyKeywordEntries {
                let needle = entry.bytes
                let needleCount = needle.count
                guard count >= needleCount else { continue }
                let lastStart = count - needleCount
                let firstNeedle = needle[0]
                var index = 0
                while index <= lastStart {
                    if lowercaseASCII(bytes[index]) == firstNeedle {
                        var matched = true
                        var offset = 1
                        while offset < needleCount {
                            if lowercaseASCII(bytes[index + offset]) != needle[offset] {
                                matched = false
                                break
                            }
                            offset += 1
                        }
                        if matched {
                            return entry.keyword
                        }
                    }
                    index += 1
                }
            }
            return nil
        }

        private static func isASCIIDigit(_ byte: UInt8) -> Bool {
            byte >= 0x30 && byte <= 0x39
        }

        private static func isASCIIIdentifier(_ byte: UInt8) -> Bool {
            isASCIIDigit(byte)
                || (byte >= 0x41 && byte <= 0x5A)
                || (byte >= 0x61 && byte <= 0x7A)
                || byte == 0x5F
        }

        private static func containsCreditCardNumber(in bytes: [UInt8]) -> Bool {
            let count = bytes.count
            guard count >= 13 else { return false }

            var digits: [UInt8] = []
            var index = 0
            while index < count {
                guard isASCIIDigit(bytes[index]) else {
                    index += 1
                    continue
                }

                // Skip contiguous identifier runs so digits glued to letters/underscores are never candidate starts.
                if index > 0, isASCIIIdentifier(bytes[index - 1]) {
                    index = skipIdentifier(in: bytes, from: index)
                    continue
                }

                let runEnd = scanDigitRunEnd(in: bytes, from: index)
                let digitsEnd = trimmedCardRunEnd(in: bytes, start: index, end: runEnd)
                if digitsEnd - index >= 13, extractDigitsAndMatchCard(in: bytes[index ..< digitsEnd], buffer: &digits) {
                    return true
                }

                index = runEnd
            }

            return false
        }

        private static func skipIdentifier(in bytes: [UInt8], from start: Int) -> Int {
            var index = start
            while index < bytes.count, isASCIIIdentifier(bytes[index]) {
                index += 1
            }
            return index
        }

        private static func scanDigitRunEnd(in bytes: [UInt8], from start: Int) -> Int {
            var end = start + 1
            while end < bytes.count, isASCIIDigit(bytes[end]) || bytes[end] == 0x20 || bytes[end] == 0x2D {
                end += 1
            }
            return end
        }

        private static func trimmedCardRunEnd(in bytes: [UInt8], start: Int, end: Int) -> Int {
            var digitsEnd = trimCardSeparators(in: bytes, start: start, end: end)
            // Mirror regex backtracking when the trailing digit group runs straight into an identifier character.
            if digitsEnd < bytes.count, isASCIIIdentifier(bytes[digitsEnd]) {
                while digitsEnd > start, isASCIIDigit(bytes[digitsEnd - 1]) {
                    digitsEnd -= 1
                }
                digitsEnd = trimCardSeparators(in: bytes, start: start, end: digitsEnd)
            }
            return digitsEnd
        }

        private static func trimCardSeparators(in bytes: [UInt8], start: Int, end: Int) -> Int {
            var cursor = end
            while cursor > start, bytes[cursor - 1] == 0x20 || bytes[cursor - 1] == 0x2D {
                cursor -= 1
            }
            return cursor
        }

        private static func extractDigitsAndMatchCard(in slice: ArraySlice<UInt8>, buffer: inout [UInt8]) -> Bool {
            buffer.removeAll(keepingCapacity: true)
            for byte in slice where isASCIIDigit(byte) {
                buffer.append(byte)
            }
            guard buffer.count >= 13 else { return false }

            for windowStart in 0 ..< buffer.count {
                for length in candidateCardLengths {
                    let windowEnd = windowStart + length
                    guard windowEnd <= buffer.count else { continue }
                    let candidate = buffer[windowStart ..< windowEnd]
                    if matchesCardPrefixAndLength(candidate), passesLuhnCheck(candidate) {
                        return true
                    }
                }
            }
            return false
        }

        private static func matchesCardPrefixAndLength(_ digits: ArraySlice<UInt8>) -> Bool {
            let start = digits.startIndex
            let first = digits[start] - 0x30
            let second = digits[start + 1] - 0x30
            let third = digits[start + 2] - 0x30
            let fourth = digits[start + 3] - 0x30

            switch digits.count {
            case 13, 19:
                return first == 4
            case 14:
                return first == 3 && ((second == 0 && third <= 5) || second == 6 || second == 8)
            case 15:
                return matches15DigitCard(first: first, second: second, third: third, fourth: fourth)
            case 16:
                return matches16DigitCard(first: first, second: second, third: third, fourth: fourth)
            default:
                return false
            }
        }

        private static func matches15DigitCard(first: UInt8, second: UInt8, third: UInt8, fourth: UInt8) -> Bool {
            if first == 3, second == 4 || second == 7 {
                return true
            }
            return (first == 2 && second == 1 && third == 3 && fourth == 1)
                || (first == 1 && second == 8 && third == 0 && fourth == 0)
        }

        private static func matches16DigitCard(first: UInt8, second: UInt8, third: UInt8, fourth: UInt8) -> Bool {
            if first == 4 {
                return true
            }
            if first == 5, (1 ... 5).contains(second) {
                return true
            }
            if first == 2 {
                let prefix4 = Int(first) * 1000 + Int(second) * 100 + Int(third) * 10 + Int(fourth)
                return (2221 ... 2720).contains(prefix4)
            }
            if first == 6 {
                return second == 5 || (second == 0 && third == 1 && fourth == 1)
            }
            return first == 3 && second == 5
        }

        private static func passesLuhnCheck(_ digits: ArraySlice<UInt8>) -> Bool {
            var sum = 0
            var shouldDouble = false
            var index = digits.endIndex
            while index > digits.startIndex {
                index = digits.index(before: index)
                var digit = Int(digits[index] - 0x30)
                if shouldDouble {
                    digit *= 2
                    if digit > 9 {
                        digit -= 9
                    }
                }
                sum += digit
                shouldDouble.toggle()
            }
            return sum % 10 == 0
        }

        private static func containsSSN(in bytes: [UInt8]) -> Bool {
            guard bytes.count >= 9 else { return false }

            var index = 0
            while index + 9 <= bytes.count {
                if let end = matchSSNEnd(in: bytes, at: index) {
                    let hasIdentifierBefore = index > 0 && isASCIIIdentifier(bytes[index - 1])
                    let hasIdentifierAfter = end < bytes.count && isASCIIIdentifier(bytes[end])
                    if !(hasIdentifierBefore && hasIdentifierAfter) {
                        return true
                    }
                }
                index += 1
            }

            return false
        }

        private static func matchSSNEnd(in bytes: [UInt8], at start: Int) -> Int? {
            let count = bytes.count
            guard isASCIIDigit(bytes[start]), start == 0 || !isASCIIDigit(bytes[start - 1]) else {
                return nil
            }
            guard isValidSSNArea(in: bytes, at: start) else { return nil }

            var cursor = start + 3
            if cursor < count, bytes[cursor] == 0x2D {
                cursor += 1
            }
            guard isValidSSNGroup(in: bytes, at: cursor) else { return nil }

            cursor += 2
            if cursor < count, bytes[cursor] == 0x2D {
                cursor += 1
            }
            guard isValidSSNSerial(in: bytes, at: cursor) else { return nil }

            let end = cursor + 4
            return (end == count || !isASCIIDigit(bytes[end])) ? end : nil
        }

        private static func isValidSSNArea(in bytes: [UInt8], at start: Int) -> Bool {
            guard start + 3 <= bytes.count else { return false }
            let area0 = bytes[start]
            let area1 = bytes[start + 1]
            let area2 = bytes[start + 2]
            guard isASCIIDigit(area1), isASCIIDigit(area2) else { return false }
            let isAllZero = area0 == 0x30 && area1 == 0x30 && area2 == 0x30
            let isSixes = area0 == 0x36 && area1 == 0x36 && area2 == 0x36
            return !isAllZero && !isSixes
        }

        private static func isValidSSNGroup(in bytes: [UInt8], at start: Int) -> Bool {
            guard start + 6 <= bytes.count else { return false }
            let group0 = bytes[start]
            let group1 = bytes[start + 1]
            guard isASCIIDigit(group0), isASCIIDigit(group1) else { return false }
            return !(group0 == 0x30 && group1 == 0x30)
        }

        private static func isValidSSNSerial(in bytes: [UInt8], at start: Int) -> Bool {
            guard start + 4 <= bytes.count else { return false }
            let serial = bytes[start ..< (start + 4)]
            guard serial.allSatisfy(isASCIIDigit) else { return false }
            return serial.contains { $0 != 0x30 }
        }
    }
#endif
