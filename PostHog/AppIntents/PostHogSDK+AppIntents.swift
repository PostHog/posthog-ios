//
//  PostHogSDK+AppIntents.swift
//  PostHog
//

#if canImport(AppIntents)
    import AppIntents
    import Foundation

    /// Captures App Intent runs, which come from Siri, Shortcuts, Spotlight, Apple Intelligence and other apps' agents.
    @available(iOS 16.0, macOS 13.0, tvOS 16.0, watchOS 9.0, visionOS 1.0, *)
    public extension PostHogSDK {
        /// Runs an App Intent's `perform()` body and captures it as one `$app_action_invoked` event.
        ///
        /// Siri, Shortcuts, Spotlight, Apple Intelligence and other apps' agents run your app's
        /// actions through App Intents, without opening your UI. iOS gives an SDK no hook into
        /// `perform()`, so wrap its body once per intent to see those runs.
        ///
        /// The event records:
        /// - `$app_action_name`: the intent's `persistentIdentifier`, which is its type name unless
        ///   you override it.
        /// - `$app_action_title`: its title in your app's development language.
        /// - `$app_action_outcome`: `success`, `error`, or `cancelled` when the body threw a
        ///   `CancellationError`. `$app_action_is_error` is `true` only for `error`.
        /// - `$app_action_error_type`: for an `error`, a label for Apple's `AppIntentError`s on iOS 18+
        ///   (such as `permission_required_siri` or `entity_not_found`), `domain:code` for an `NSError`,
        ///   or the error's type name. Errors that ask the user for a value, such as `needsValueError`,
        ///   count too, and the system's next run sends another event.
        /// - `$app_action_duration_ms`: how long the body took, including any time spent waiting for the
        ///   user to confirm or supply a value.
        /// - `$app_action_process`: where it ran: `app`, `app_intents_extension`, `widget_extension`
        ///   (widget, Control or Live Activity buttons), or another extension's point identifier.
        /// - `$app_action_mode`: on iOS 26+, whether it started in the `foreground` or `background`.
        ///   When your own code calls `perform()` rather than the system, it's sent and reads `background`.
        /// - `$app_action_is_voice_only`: on iOS 27+ when built with Xcode 27 or later, whether the system ran it voice-only.
        ///
        /// iOS doesn't tell an intent who invoked it, so the event can't either.
        ///
        /// Parameter values are not sent by default, since they can hold what the user typed or said.
        /// Pass the ones you want in `parameters`; they're sent as `$app_action_parameters`. Values are sent
        /// the way `capture` sends properties: dates and URLs become strings, and values that
        /// can't be serialized are dropped.
        ///
        /// The body's result and error come back unchanged; this method never throws on its own. It
        /// starts sending right after capturing, because the system can suspend the process as soon
        /// as `perform()` returns.
        ///
        /// Intents can run outside your app: in an App Intents extension, or in your widget extension
        /// when a widget, Control or Live Activity button runs them. Set up the SDK in each of those
        /// extensions too, or their runs aren't captured. Use your app's `appGroupIdentifier` so the
        /// events carry the app's `distinct_id`, and turn off `captureApplicationLifecycleEvents` and
        /// `preloadFeatureFlags` there so an extension launch isn't counted as an app install or open.
        /// An extension that's already running keeps the `distinct_id` it started with, so an
        /// `identify()` or `reset()` in the app reaches it after it next launches.
        ///
        /// ```swift
        /// struct OpenNoteIntent: AppIntent {
        ///     static let title: LocalizedStringResource = "Open Note"
        ///     @Parameter(title: "Note") var note: NoteEntity
        ///
        ///     func perform() async throws -> some IntentResult {
        ///         try await PostHogSDK.shared.captureAppIntent(self, parameters: ["note_id": note.id.uuidString]) {
        ///             try await NotesStore.shared.open(note.id)
        ///         }
        ///         return .result()
        ///     }
        /// }
        /// ```
        ///
        /// - Parameters:
        ///   - intent: The intent being performed, usually `self`.
        ///   - parameters: Parameter values to send. Defaults to `nil`, which sends none.
        ///   - body: The intent's work. Its result is returned and its error rethrown.
        /// - Returns: What `body` returns.
        nonisolated(nonsending) func captureAppIntent<Intent: AppIntent, Output>(
            _ intent: Intent,
            parameters: [String: Any]? = nil,
            _ body: () async throws -> Output
        ) async rethrows -> Output {
            let mode = Self.appIntentMode(intent)
            let start = ProcessInfo.processInfo.systemUptime
            do {
                let result = try await body()
                captureAppIntentEvent(intent, parameters: parameters, mode: mode, start: start, error: nil)
                return result
            } catch {
                captureAppIntentEvent(intent, parameters: parameters, mode: mode, start: start, error: error)
                throw error
            }
        }

        private static func appIntentProcess() -> String {
            let info = Bundle.main.infoDictionary
            let point = (info?["NSExtension"] as? [String: Any])?["NSExtensionPointIdentifier"] as? String
                ?? (info?["EXAppExtensionAttributes"] as? [String: Any])?["EXExtensionPointIdentifier"] as? String
            switch point {
            case nil:
                return isExtension() ? "extension" : "app"
            case "com.apple.appintents-extension":
                return "app_intents_extension"
            case "com.apple.widgetkit-extension":
                return "widget_extension"
            case let point?:
                return point
            }
        }

        private static func appIntentErrorType(_ error: Error) -> String {
            if #available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *),
               let error = error as? AppIntentError
            {
                return appIntentErrorLabels.first { $0.error == error }?.label ?? "AppIntentError"
            }
            let name = String(describing: type(of: error))
            guard name == "NSError" else { return name }
            let nsError = error as NSError
            return "\(nsError.domain):\(nsError.code)"
        }

        @available(iOS 18.0, macOS 15.0, tvOS 18.0, watchOS 11.0, visionOS 2.0, *)
        private static var appIntentErrorLabels: [(error: AppIntentError, label: String)] {
            [
                (.restartPerform, "restart_perform"),
                (.UserActionRequired.signin, "signin_required"),
                (.UserActionRequired.accountSetup, "account_setup_required"),
                (.UserActionRequired.confirmation, "confirmation_required"),
                (.PermissionRequired.siri, "permission_required_siri"),
                (.PermissionRequired.localNetwork, "permission_required_local_network"),
                (.PermissionRequired.bluetooth, "permission_required_bluetooth"),
                (.PermissionRequired.photos, "permission_required_photos"),
                (.PermissionRequired.contacts, "permission_required_contacts"),
                (.PermissionRequired.location(), "permission_required_location"),
                (.PermissionRequired.location(precise: true), "permission_required_location"),
                (.Unrecoverable.networkFailure, "network_failure"),
                (.Unrecoverable.partialFailure, "partial_failure"),
                (.Unrecoverable.notAllowed, "not_allowed"),
                (.Unrecoverable.unsupportedOnDevice, "unsupported_on_device"),
                (.Unrecoverable.featureCurrentlyRestricted, "feature_currently_restricted"),
                (.Unrecoverable.entityNotFound, "entity_not_found"),
            ]
        }

        private static func appIntentMode<Intent: AppIntent>(_ intent: Intent) -> String? {
            if #available(iOS 26.0, macOS 26.0, tvOS 26.0, watchOS 26.0, visionOS 26.0, *) {
                return intent.systemContext.currentMode == .background ? "background" : "foreground"
            }
            return nil
        }

        private func captureAppIntentEvent<Intent: AppIntent>(
            _ intent: Intent,
            parameters: [String: Any]?,
            mode: String?,
            start: TimeInterval,
            error: Error?
        ) {
            guard isSetUp else {
                hedgeLogWarning("\(Intent.persistentIdentifier) ran before PostHog was set up in this process, so it wasn't captured. "
                    + "Set up the SDK in every extension that runs App Intents.")
                return
            }
            if isExtension(), config.appGroupIdentifier == nil {
                hedgeLog("\(Intent.persistentIdentifier) ran in an extension without appGroupIdentifier, so its events don't share the app's distinct_id.")
            }
            let outcome = error == nil ? "success" : error is CancellationError ? "cancelled" : "error"
            var title = Intent.title
            title.locale = Locale(identifier: Bundle.main.developmentLocalization ?? "en")
            var properties: [String: Any] = [
                "$app_action_surface": "app_intent",
                "$app_action_name": Intent.persistentIdentifier,
                "$app_action_title": String(localized: title),
                "$app_action_outcome": outcome,
                "$app_action_is_error": outcome == "error",
                "$app_action_duration_ms": Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded()),
                "$app_action_process": Self.appIntentProcess(),
            ]
            if let error, outcome == "error" {
                properties["$app_action_error_type"] = Self.appIntentErrorType(error)
            }
            if let parameters, !parameters.isEmpty {
                properties["$app_action_parameters"] = parameters
            }
            if let mode {
                properties["$app_action_mode"] = mode
            }
            // isVoiceOnly is in the iOS 27 SDK, which needs Swift 6.4.
            #if compiler(>=6.4)
                if #available(iOS 27.0, macOS 27.0, tvOS 27.0, watchOS 27.0, visionOS 27.0, *) {
                    properties["$app_action_is_voice_only"] = intent.systemContext.isVoiceOnly
                }
            #endif

            capture("$app_action_invoked", properties: properties)
            flush()
        }
    }
#endif
