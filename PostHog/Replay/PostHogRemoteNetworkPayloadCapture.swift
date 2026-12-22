#if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
    import Foundation

    /// The project's mobile network payload capture setting from remote config, and how it combines with the local flags.
    struct PostHogRemoteNetworkPayloadCapture: Equatable {
        var recordHeaders: Bool
        var recordBody: Bool

        /// Reads `sessionRecording.networkPayloadCapture`. A flag is on only for a real JSON boolean `true`.
        static func parse(from remoteConfig: [String: Any]?) -> PostHogRemoteNetworkPayloadCapture {
            let capture = (remoteConfig?["sessionRecording"] as? [String: Any])?["networkPayloadCapture"] as? [String: Any]
            return PostHogRemoteNetworkPayloadCapture(
                recordHeaders: isTrue(capture?["recordHeaders"]),
                recordBody: isTrue(capture?["recordBody"])
            )
        }

        /// Remote config can only gate capture off; both local and remote must be true to record.
        static func resolve(
            local: (headers: Bool, bodies: Bool),
            remote: PostHogRemoteNetworkPayloadCapture
        ) -> PostHogRemoteNetworkPayloadCapture {
            PostHogRemoteNetworkPayloadCapture(
                recordHeaders: local.headers && remote.recordHeaders,
                recordBody: local.bodies && remote.recordBody
            )
        }

        // `as? Bool` bridges a JSON `1` to true, so check the CFBoolean type.
        private static func isTrue(_ value: Any?) -> Bool {
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return false }
            return number.boolValue
        }
    }
#endif
