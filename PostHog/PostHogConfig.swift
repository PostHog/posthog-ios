//
//  PostHogConfig.swift
//  PostHog
//
//  Created by Ben White on 07.02.23.
//
import Foundation

/// Callback invoked before an event is persisted or sent.
///
/// Return the event (mutated or unchanged) to continue processing, or `nil` to drop it.
/// Blocks run synchronously on the capture caller's thread and compose in registration order.
///
/// - Parameter event: The event about to be queued.
/// - Returns: The event to queue, or `nil` to drop it.
public typealias BeforeSendBlock = @Sendable (PostHogEvent) -> PostHogEvent?

/// Runtime configuration for a `PostHogSDK` instance.
///
/// Create a config with your project token, mutate any options you need, then pass it to
/// `PostHogSDK.shared.setup(_:)` or `PostHogSDK.with(_:)`. Options that control queues,
/// integrations, or resource attributes should be set before setup; later mutations may not
/// affect already-installed SDK components.
@objc(PostHogConfig) public class PostHogConfig: NSObject {
    enum Defaults {
        #if os(tvOS)
            static let flushAt: Int = 5
            static let maxQueueSize: Int = 100
        #else
            static let flushAt: Int = 20
            static let maxQueueSize: Int = 1000
        #endif
        static let maxBatchSize: Int = 50
        static let flushIntervalSeconds: TimeInterval = 30
        static let pushNotificationSubscriptionMaxRetries: Int = 3
        static let featureFlagRequestMaxRetries: Int = 1
        static let captureAiMaxQueueSize: Int = 100
        static let captureAiTimeout: TimeInterval = 60
        static let captureAiMaxEventBytes: Int = 0
    }

    /// Network connectivity mode required before queued data may be flushed.
    @frozen @objc(PostHogDataMode) public enum PostHogDataMode: Int {
        /// Flush only while the device is connected to Wi-Fi.
        case wifi = 0
        /// Flush while any network connection is available.
        case any = 2
    }

    /// PostHog ingestion host used for all SDK network requests.
    ///
    /// Defaults to `PostHogConfig.defaultHost` when the initializer host is empty or invalid.
    @objc public let host: URL

    /// Your PostHog project token.
    ///
    /// You can find it at:
    /// https://us.posthog.com/settings/project-details#variables
    ///
    /// This field was formerly named `apiKey`.
    @objc public let projectToken: String

    /// Number of queued events that triggers an automatic flush.
    ///
    /// Lower values send data sooner but can increase battery and network usage.
    /// Default: `20` (`5` on tvOS).
    @objc public var flushAt: Int = Defaults.flushAt

    /// Maximum number of events kept in the on-disk queue before older events are dropped.
    ///
    /// Default: `1000` (`100` on tvOS).
    @objc public var maxQueueSize: Int = Defaults.maxQueueSize

    /// Maximum number of events included in a single batch request.
    ///
    /// Default: `50`.
    @objc public var maxBatchSize: Int = Defaults.maxBatchSize

    /// Interval, in seconds, between periodic queue flush checks.
    ///
    /// Lower values deliver events closer to real time but can increase battery usage.
    /// Default: `30`.
    @objc public var flushIntervalSeconds: TimeInterval = Defaults.flushIntervalSeconds

    /// Maximum number of retries for push-subscription registration failures.
    ///
    /// This limit does not apply to event, replay, or log ingestion. Retryable ingestion
    /// failures retain queued records for later flush triggers, subject to backoff.
    /// Use `maxQueueSize` for events and replay, and `logs.maxBufferSize` for logs.
    ///
    /// Default: `3`.
    @objc public var pushNotificationSubscriptionMaxRetries: Int = Defaults.pushNotificationSubscriptionMaxRetries

    /// Maximum number of retries for feature flag requests after transient network errors or retryable HTTP responses.
    /// Defaults to 1. Set to 0 to disable feature flag request retries.
    @objc public var featureFlagRequestMaxRetries: Int = Defaults.featureFlagRequestMaxRetries
    /// Required network connectivity mode for flushing queued data.
    ///
    /// Only `.wifi` restricts flushing.
    /// Default: `.any`.
    @objc public var dataMode: PostHogDataMode = .any

    /// Whether feature flag lookups automatically capture `$feature_flag_called` events.
    ///
    /// Individual lookup calls can override this value with their `sendFeatureFlagEvent` parameter.
    /// Default: `true`.
    @objc public var sendFeatureFlagEvent: Bool = true

    /// Whether feature flags are loaded automatically during SDK setup.
    ///
    /// The preload is started automatically during `setup()` and is **not** ordered against
    /// anything your app does after `setup()`. In particular it can go out before a
    /// `setPersonPropertiesForFlags(...)` call, in which case the first `/flags` response is evaluated
    /// without those overrides and an early flag read can see the pre-override value until the reload
    /// triggered by that call lands. See ``PostHogSDK/setPersonPropertiesForFlags(_:reloadFeatureFlags:)``
    /// for the ordering contract and how to wait for flags evaluated with your overrides.
    ///
    /// Default: `true`.
    @objc public var preloadFeatureFlags: Bool = true

    /// Whether the SDK automatically captures application lifecycle events.
    ///
    /// When enabled, the SDK records events such as `Application Installed`,
    /// `Application Updated`, `Application Opened`, and background/foreground transitions.
    /// Default: `true`.
    @objc public var captureApplicationLifecycleEvents: Bool = true

    /// Automatically captures a `$screen` event whenever the visible screen changes
    /// (via `viewDidAppear` swizzling).
    ///
    /// A split view that shows several columns at once counts as one screen, named
    /// after the split view, so navigating inside one of its columns does not capture
    /// a `$screen` event. Call `PostHogSDK.shared.screen(...)` to track those screens.
    ///
    /// `$screen_name` stamping on subsequent events is a related effect: any
    /// successful `screen()` call — whether fired by this auto-capture path **or
    /// invoked manually** via `PostHogSDK.shared.screen(...)` — caches the screen
    /// name so it lands as `$screen_name` on every later event the SDK captures.
    /// To opt out of `$screen_name` stamping entirely, set this to `false` **and**
    /// avoid calling `screen(...)` manually.
    ///
    /// Default: `true`
    @objc public var captureScreenViews: Bool = true

    /// Enable method swizzling for SDK functionality that depends on it
    ///
    /// When disabled, functionality that require swizzling (like autocapture, screen views, session replay) will not be installed.
    ///
    /// Note: Disabling swizzling will limit session rotation logic to only detect application open and background events.
    /// Session rotation will still work, just with reduced granularity for detecting user activity.
    ///
    /// Default: true
    @objc public var enableSwizzling: Bool = true

    #if os(iOS) || os(macOS)
        /// Automatically register the device's APNs token with PostHog by swizzling
        /// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`, so Workflows can
        /// deliver push notifications.
        ///
        /// - Note: Requires `enableSwizzling` to be `true`. To register tokens without swizzling, call
        ///   `PostHogSDK.registerPushNotificationToken(_:)` from your own
        ///   `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)` implementation.
        ///   Registration is iOS-only in this version.
        ///
        /// Default: true. Set to `false` to opt out.
        @objc public var capturePushNotificationSubscriptions: Bool = true

        /// Automatically capture a `$push_notification_opened` event when the user taps a **remote** push
        /// notification, by swizzling `UNUserNotificationCenterDelegate`. Locally-scheduled notifications
        /// are ignored — capture those yourself with
        /// `PostHogSDK.capturePushNotificationOpened(title:subtitle:body:payload:action:)`, passing the
        /// content you scheduled. `capturePushNotificationOpened(response:)` reads title/subtitle/body
        /// only from notifications PostHog sent (a `posthog` key in `userInfo`), so for a local one it
        /// captures the open with no content.
        ///
        /// A notification sent by PostHog is captured once: a manual `capturePushNotificationOpened`
        /// call for a tap this already captured (same `posthog.invocation_id` and `action_id`, within
        /// 5 minutes) is skipped, and so is the reverse. A resend of that notification is a separate
        /// tap and is captured.
        ///
        /// - Note: Requires `enableSwizzling` to be `true`. To capture opens without swizzling, call
        ///   `PostHogSDK.capturePushNotificationOpened(response:)` from your own
        ///   `userNotificationCenter(_:didReceive:withCompletionHandler:)` implementation.
        ///
        /// Default: true. Set to `false` to opt out.
        ///
        /// Requires your app to set `UNUserNotificationCenter.current().delegate`. Without one, iOS
        /// reports the tap to nobody and no open can be captured, in any app state.
        @objc public var capturePushNotificationOpened: Bool = true
    #endif

    /// Supplies a signed identity token to attach (as `identity_token`) to push subscription
    /// register/unregister requests, for projects that enable identity verification on their push
    /// integration. Invoked with the `distinct_id` and `app_id` the request carries; call `completion`
    /// **exactly once**, from any thread, with a token minted by your backend — or `nil` to send the
    /// request without one. The SDK never mints tokens itself: your backend signs an HS256 JWT with
    /// the project's **secret** API key, claims `sub` = distinct id, `app_id`,
    /// `aud` = "posthog:push_identity", and an `exp`.
    ///
    /// The token is cached in memory per `(distinctId, appId)` and re-requested on identity change, on
    /// the next launch, and once after a 401 rejection. If `completion` isn't called within ~10s the
    /// SDK stops waiting and sends the request without an identity token; where your project requires
    /// identity verification the backend will likely reject it, so make sure your provider always
    /// completes.
    ///
    /// The hook is invoked on a background queue that serializes push-registration work — never on the
    /// calling thread — and `completion` may be called from any thread. Still return promptly: blocking
    /// here stalls the SDK's push retry/offline-resume flow (though not your app's main thread).
    ///
    /// Default: `nil` (requests carry no identity token).
    @objc public var pushIdentityProvider: (@Sendable (_ distinctId: String, _ appId: String, _ completion: @escaping @Sendable (String?) -> Void) -> Void)?

    #if os(iOS) || targetEnvironment(macCatalyst)
        /// Enables UIKit element interaction autocapture on iOS and Mac Catalyst.
        ///
        /// Enable `captureSwiftUIElementInteractions` for better SwiftUI autocapture events.
        /// When that option is disabled, existing SwiftUI gesture capture is preserved.
        /// Requires `enableSwizzling = true`.
        /// Default: `false`.
        @objc public var captureElementInteractions: Bool = false

        /// Enables SwiftUI tap autocapture on iOS and Mac Catalyst.
        ///
        /// Works independently of `captureElementInteractions` and requires `enableSwizzling = true`.
        /// SwiftUI controls backed by UIKit, such as `TextField`, still require
        /// `captureElementInteractions = true` to capture their control interactions.
        /// Uses element labels and accessibility identifiers to resolve SwiftUI taps, replacing
        /// legacy hosting-view tap events. Event counts and element chains can differ from legacy capture.
        /// Unresolved elements are skipped. Configure before SDK setup.
        /// Default: `false`.
        @objc public var captureSwiftUIElementInteractions: Bool = false

        /// Whether autocapture reads control text and selected values. Requires
        /// `captureElementInteractions` to be enabled for regular autocapture events.
        /// Also applies to rage-click events when rage-click detection is enabled independently.
        /// Explicit `postHogLabel` identifiers remain available when disabled.
        /// Manual events and session replay are unaffected. Accessibility labels may still
        /// be read to check exclusion markers. Configure before SDK setup. Defaults to `true`.
        @objc public var captureAutocaptureElementText: Bool = true

        /// Rage click detection configuration.
        @objc public let rageClickConfig: PostHogRageClickConfig = .init()
    #endif

    /// Enables verbose SDK diagnostic logging.
    ///
    /// Default: `false`.
    @objc public var debug: Bool = false

    /// Starts the SDK in an opted-out state when set before setup.
    ///
    /// While opted out, capture calls are ignored and integrations are not installed.
    /// Use `PostHogSDK.optIn()` and `PostHogSDK.optOut()` to change the persisted state at runtime.
    /// A state persisted by an earlier launch wins over this value, unless `reset()` cleared it or
    /// opt-out persistence is turned off.
    /// Default: `false`.
    @objc public var optOut: Bool = false

    /// Whether the SDK stores the opt-out state itself and restores it at setup.
    ///
    /// Default: `true` — `PostHogSDK.optIn()` and `PostHogSDK.optOut()` write the state to disk, and
    /// setup reads it back, where it takes precedence over ``optOut``. A runtime choice made by the
    /// user therefore outlives the app's configured default.
    ///
    /// Set to `false` only when the layer above the SDK keeps its own consent store; leave it `true`
    /// otherwise. The SDK then never reads its own copy and `optIn()`/`optOut()` never write it,
    /// though `reset()` still clears the key. ``optOut`` is the truth at setup, and `optIn()`/`optOut()`
    /// change only the running SDK.
    ///
    /// ```swift
    /// @_spi(PostHogInternal) import PostHog
    ///
    /// let config = PostHogConfig(projectToken: "<ph_project_token>")
    /// config.persistOptOut = false
    /// config.optOut = hostConsentStore.isOptedOut
    /// PostHogSDK.shared.setup(config)
    /// ```
    ///
    /// Set it before `setup()`. Changing it afterwards does not re-resolve the value setup already
    /// read, but does change whether `optIn()`/`optOut()` write to disk.
    ///
    /// SPI, not public API: no stability guarantees.
    @_spi(PostHogInternal) public var persistOptOut: Bool = true

    /// Whether the SDK detects `$app_language` from the app bundle. Wrappers that translate outside of
    /// native resources, such as Flutter, turn this off and report the language they resolved.
    ///
    /// SPI, not public API: no stability guarantees.
    @_spi(PostHogInternal) public var detectAppLanguage: Bool = true

    /// Hook used to customize newly generated anonymous IDs.
    ///
    /// The SDK passes its generated UUID v7 and stores the UUID returned by this closure.
    /// Existing stored anonymous IDs are not regenerated. The closure can be called on any thread,
    /// so it must not read main-actor state.
    ///
    /// - Parameter uuid: The SDK-generated anonymous UUID.
    /// - Returns: The UUID to persist as the anonymous ID.
    @objc public var getAnonymousId: (@Sendable (UUID) -> UUID) = { uuid in uuid }

    /// Pre-seeded identity and feature-flag state applied during setup, before any
    /// network request completes.
    ///
    /// Set this before calling `setup(_:)` so events captured synchronously during
    /// initialization (`Application Installed` / `Application Updated`, pre-identify
    /// lifecycle events) carry a caller-controlled `$distinct_id` rather than the
    /// SDK-generated UUID, and so feature flag reads return caller-provided values
    /// before the first `/flags` response. Mirrors the [`bootstrap` option in `posthog-js`](https://posthog.com/docs/feature-flags/bootstrapping).
    ///
    /// Identity is seeded on a fresh install. For a returning user, an identified bootstrap
    /// (`isIdentifiedId == true`) reconciles against the stored identity — upgrading a
    /// matching anonymous ID to identified, merging a differing anonymous user into the
    /// bootstrapped ID, or preserving a different already-identified user. An anonymous
    /// bootstrap is ignored once an anonymous ID is persisted.
    ///
    /// Feature flags are applied on every initialization and take precedence over the
    /// persisted flag cache. They are a temporary base layer: the first complete `/flags`
    /// response replaces them entirely, while a partial or errored response overlays only
    /// the keys it recomputed.
    ///
    /// Defaults to `nil` (use the SDK-generated UUID and no bootstrapped flags).
    @objc public var bootstrap: PostHogBootstrapConfig?

    /// Flag to reuse the anonymous Id between `reset()` and next `identify()` calls
    ///
    /// If enabled, the anonymous Id will be reused for all anonymous users on this device,
    /// essentially creating a "Guest user Id" as long as this option is enabled.
    ///
    /// Note:
    ///     Events captured *before* call to *identify()* won't be linked to the identified user
    ///     Events captured *after*  call to *reset()* won't be linked to the identified user
    ///
    /// Defaults to false.
    @objc public var reuseAnonymousId: Bool = false

    /// Determines the behavior for processing user profiles.
    @objc public var personProfiles: PostHogPersonProfiles = .identifiedOnly

    /// Automatically set common device and app properties as person properties for feature flag evaluation.
    ///
    /// When enabled, the SDK will automatically set the following person properties:
    /// - $app_version: App version from bundle
    /// - $app_build: App build number from bundle
    /// - $app_namespace: App bundle identifier
    /// - $os_name: Operating system name (iOS, macOS, etc.)
    /// - $os_version: Operating system version
    /// - $device_type: Device type (Mobile, Tablet, Desktop, etc.)
    /// - $lib: SDK name
    /// - $lib_version: SDK version
    ///
    /// This helps ensure feature flags that rely on these properties work correctly
    /// without waiting for server-side processing of identify() calls.
    ///
    /// Default: true
    @objc public var setDefaultPersonProperties: Bool = true

    /// Skip GeoIP enrichment on the server for captured events and feature flag requests.
    ///
    /// When enabled, the server won't infer the user's location from their IP address.
    ///
    /// Default: false
    @objc public var disableGeoIp: Bool = false

    /// Evaluation contexts for feature flags.
    ///
    /// When configured, only feature flags that have at least one matching evaluation tag
    /// will be evaluated. Feature flags with no evaluation tags will always be evaluated
    /// for backward compatibility.
    ///
    /// Example usage:
    /// ```swift
    /// config.evaluationContexts = ["production", "web", "checkout"]
    /// ```
    ///
    /// This helps ensure feature flags are only evaluated in the appropriate contexts
    /// for your SDK instance.
    ///
    /// Default: nil (all flags are evaluated)
    @objc public var evaluationContexts: [String]?

    /// The identifier of the App Group that should be used to store shared analytics data.
    ///
    /// Configure an App Group in Xcode for both the main app and its extension targets.
    /// Set the same identifier in each target before calling `setup`:
    ///
    /// ```swift
    /// config.appGroupIdentifier = "group.com.yourcompany.yourapp"
    /// PostHogSDK.shared.setup(config)
    /// ```
    ///
    /// PostHog uses the shared container when available, otherwise it falls back to the default location.
    /// Default: nil
    @objc public var appGroupIdentifier: String?

    /// Session replay snapshot endpoint path.
    ///
    /// - Warning: This value is managed by the SDK from remote configuration and should not
    ///   be changed by application code.
    @_spi(PostHogInternal) public var snapshotEndpoint: String = "/s/"

    /// Default PostHog ingestion host for US Cloud projects.
    ///
    /// Use `"https://eu.i.posthog.com"` for EU Cloud projects.
    public static let defaultHost: String = "https://us.i.posthog.com"

    #if os(iOS)
        /// When set, PostHog injects tracing headers into `URLSession` requests whose
        /// destination hostname exactly matches one of the configured hostnames.
        ///
        /// Injected headers on iOS:
        /// - `X-POSTHOG-DISTINCT-ID`
        /// - `X-POSTHOG-SESSION-ID`
        ///
        /// Notes:
        /// - Requires `enableSwizzling = true`
        /// - Hostname matching is exact and does not include ports or subdomain wildcards
        /// - iOS does not send `X-POSTHOG-WINDOW-ID` because mobile apps do not have a per-window/tab concept
        /// - Existing values for these headers will be overwritten
        @objc public var tracingHeaders: [String]?
    #endif

    #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
        /// Enable Recording of Session Replays for iOS
        ///
        /// With Swift Package Manager, this is only available with the `SessionReplay` package trait, which is enabled by default.
        ///
        /// Note: Ingestion controls (sampling, feature flags, and event triggers) are currently applied using AND logic.
        /// All configured conditions must be satisfied for recording to start.
        ///
        /// Default: false
        @objc public var sessionReplay: Bool = false
        /// Session Replay configuration
        ///
        /// With Swift Package Manager, this is only available with the `SessionReplay` package trait, which is enabled by default.
        @objc public let sessionReplayConfig: PostHogSessionReplayConfig = .init()
    #endif

    /// Configuration for error tracking.
    ///
    /// See known limitations: https://posthog.com/docs/error-tracking/installation/ios#limitations
    @objc public let errorTrackingConfig: PostHogErrorTrackingConfig = .init()

    /// Configuration for the logs subsystem (manual `captureLog` capture).
    /// Mutate fields on `config.logs` before calling `PostHogSDK.setup(_:)`.
    @objc public let logs: PostHogLogsConfig = .init()

    #if !SWIFT_PACKAGE || Surveys
        /// Enable mobile surveys
        ///
        /// With Swift Package Manager, this is only available with the `Surveys` package trait, which is enabled by default.
        ///
        /// Default: true
        ///
        /// Note: Event triggers will only work with the instance that first enables surveys.
        /// In case of multiple instances, please make sure you are capturing events on the instance that has config.surveys = true
        ///
        /// The React Native plugin finds this setter at runtime by its Objective-C selector `setSurveys:` to turn off
        /// native surveys, so keep the name and `@objc`. A rename makes the plugin silently leave native surveys on.
        @available(watchOS, unavailable, message: "Surveys are only available on iOS")
        @available(macOS, unavailable, message: "Surveys are only available on iOS")
        @available(tvOS, unavailable, message: "Surveys are only available on iOS")
        @available(visionOS, unavailable, message: "Surveys are only available on iOS")
        @objc public var surveys: Bool {
            get { _surveys }
            set { _surveys = newValue }
        }

        /// Configuration for mobile survey presentation and localization.
        ///
        /// Mutate fields on `config.surveysConfig` or replace this object before calling setup.
        /// With Swift Package Manager, this is only available with the `Surveys` package trait, which is enabled by default.
        @available(watchOS, unavailable, message: "Surveys are only available on iOS")
        @available(macOS, unavailable, message: "Surveys are only available on iOS")
        @available(tvOS, unavailable, message: "Surveys are only available on iOS")
        @available(visionOS, unavailable, message: "Surveys are only available on iOS")
        @objc public var surveysConfig: PostHogSurveysConfig {
            get { _surveysConfig }
            set { _surveysConfig = newValue }
        }
    #endif

    /// Optional custom URLSessionConfiguration for network requests
    /// If not set, uses URLSessionConfiguration.default
    /// Useful for testing, proxying, or custom network configurations
    @objc public var urlSessionConfiguration: URLSessionConfiguration?

    /// Custom headers to send with every request to the PostHog API.
    /// Useful for reverse-proxy setups that require authentication, e.g. an `X-Proxy-Token` header.
    ///
    /// Event capture requests always send `Authorization: Bearer <projectToken>`, which replaces any
    /// `Authorization` header set here, so authenticate your proxy with a different header.
    /// Read once when the SDK is set up; changes after setup are ignored.
    @objc public var requestHeaders: [String: String]?

    /// How the SDK compresses request bodies before sending them to the PostHog API.
    ///
    /// Set this to `.none` when the network between the app and PostHog changes or re-encodes
    /// the compressed body, e.g. on a managed work profile, which makes the server reject the request.
    /// `captureAi` requests use `captureAiCompression` instead.
    ///
    /// Default: `.gzip`.
    @objc public var compression: PostHogCompression = .gzip

    /// How the SDK compresses `captureAi` request bodies, separately from `compression`.
    ///
    /// Default: `.gzip`.
    @objc public var captureAiCompression: PostHogCompression = .gzip

    /// Maximum number of `captureAi` events kept in their on-disk queue before older events are dropped.
    ///
    /// AI events can be megabytes, so this is lower than `maxQueueSize`. The queue also keeps at most
    /// 50 MiB of AI events, whatever this is set to. A value of `0` or less uses the default.
    /// Default: `100`.
    @objc public var captureAiMaxQueueSize: Int = Defaults.captureAiMaxQueueSize

    /// How long, in seconds, a `captureAi` request can go without network activity before it times out.
    ///
    /// AI requests can carry several MB, so this is longer than for other requests, which time out
    /// after 10 seconds. A value of `0` or less uses the default.
    /// Default: `60`.
    @objc public var captureAiTimeout: TimeInterval = Defaults.captureAiTimeout

    /// The largest `captureAi` event, in bytes of properties, that you want to send. PostHog may lower it.
    ///
    /// Until PostHog reports your project's cap, the SDK sends events up to this value, or up to
    /// `12000000` when it's unset. Once PostHog reports a cap, the SDK uses the smaller of the two, so
    /// a value above your project's cap is only a hint for the first requests and logs a warning when
    /// `debug` is on. An event over the limit, or one PostHog refuses for its size, is sent again without
    /// its content (`$ai_input`, `$ai_output`, `$ai_output_choices`, `$ai_input_state`,
    /// `$ai_output_state` and `$ai_tools`), so its metadata survives. The value caps the serialized
    /// properties, like PostHog's own cap, and the SDK allows 64 KiB more for the rest of the event.
    /// In earlier 4.x releases the value capped the whole serialized event and defaulted to `8454144`, so a
    /// small value now lets up to 64 KiB more through.
    /// A value above `48000000` uses `48000000` and logs a warning when `debug` is on. A value of `0` or
    /// less leaves it unset.
    /// Default: unset (`0`).
    @objc public var captureAiMaxEventBytes: Int = Defaults.captureAiMaxEventBytes

    // only internal
    var disableReachabilityForTesting: Bool = false
    var disableQueueTimerForTesting: Bool = false
    var disableFlushOnBackgroundForTesting: Bool = false
    var disableRemoteConfigForTesting: Bool = false
    /// Storage manager used by this configuration.
    ///
    /// - Warning: This is an SDK extension point used internally to share identity storage
    ///   with SDK integrations and tests. Application code should not normally replace it.
    @_spi(PostHogInternal) public var storageManager: PostHogStorageManager?

    private static func normalizeProjectToken(_ projectToken: String) -> String {
        projectToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Creates a configuration using the default PostHog host.
    ///
    /// - Parameter projectToken: Your PostHog project token. Leading and trailing whitespace is trimmed.
    @objc(projectToken:)
    public init(
        projectToken: String
    ) {
        self.projectToken = Self.normalizeProjectToken(projectToken)
        host = URL(string: PostHogConfig.defaultHost)!
    }

    /// Creates a configuration with an explicit PostHog ingestion host.
    ///
    /// - Parameters:
    ///   - projectToken: Your PostHog project token. Leading and trailing whitespace is trimmed.
    ///   - host: PostHog ingestion host, for example `"https://us.i.posthog.com"` or
    ///     `"https://eu.i.posthog.com"`. Empty or invalid values fall back to `defaultHost`.
    @objc(projectToken:host:)
    public init(
        projectToken: String,
        host: String = defaultHost
    ) {
        let normalizedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)

        self.projectToken = Self.normalizeProjectToken(projectToken)
        self.host = URL(string: normalizedHost.isEmpty ? PostHogConfig.defaultHost : normalizedHost) ?? URL(string: PostHogConfig.defaultHost)!
    }

    /// Returns an array of integrations to be installed based on current configuration
    func getIntegrations() -> [PostHogIntegration] {
        var integrations: [PostHogIntegration] = []

        #if (os(iOS) || os(macOS) || os(tvOS)) && (!SWIFT_PACKAGE || CrashReporting)
            if errorTrackingConfig.autoCapture {
                integrations.append(PostHogErrorTrackingAutoCaptureIntegration())
            }
            #if (os(iOS) || os(tvOS)) && !targetEnvironment(macCatalyst)
                if errorTrackingConfig.captureLowMemoryKills, !errorTrackingConfig.autoCapture {
                    hedgeLog("captureLowMemoryKills is ignored: it requires errorTrackingConfig.autoCapture")
                }
            #endif
        #endif

        if captureScreenViews {
            integrations.append(PostHogScreenViewIntegration())
        }

        integrations.append(PostHogAppLifeCycleIntegration())

        #if os(iOS)
            if tracingHeaders?.isEmpty == false {
                integrations.append(PostHogTracingHeadersIntegration())
            }
        #endif

        #if os(iOS) && (!SWIFT_PACKAGE || SessionReplay)
            if sessionReplay {
                integrations.append(PostHogReplayIntegration())
            }
        #endif

        #if os(iOS) && (!SWIFT_PACKAGE || Surveys)
            if _surveys {
                integrations.append(PostHogSurveyIntegration())
            }
        #endif

        #if os(iOS) || targetEnvironment(macCatalyst)
            if captureElementInteractions || captureSwiftUIElementInteractions {
                integrations.append(PostHogAutocaptureIntegration())
            }

            if rageClickConfig.enabled {
                integrations.append(PostHogRageClickIntegration())
            }
        #endif

        #if os(iOS) || os(macOS)
            // Token registration is iOS-only in v1 (the backend rejects `macos`); opened-capture
            // works on both platforms.
            #if os(iOS)
                if capturePushNotificationSubscriptions {
                    integrations.append(PostHogPushNotificationSubscriptionIntegration())
                }
            #endif
            if installsPushNotificationOpenIntegration {
                integrations.append(PostHogPushNotificationOpenIntegration())
            }
        #endif

        return integrations
    }

    #if os(iOS) || os(macOS)
        /// `setup()`'s prewarm-discard gate is the negation of this, and the discard is the only thing
        /// that releases a prewarm the config did not want. Both read this property so a new reason
        /// not to install cannot be added on one side only.
        var installsPushNotificationOpenIntegration: Bool {
            capturePushNotificationOpened && enableSwizzling && !optOut
        }
    #endif

    #if !SWIFT_PACKAGE || Surveys
        var _surveys: Bool = true // swiftlint:disable:this identifier_name

        var _surveysConfig: PostHogSurveysConfig = .init() // swiftlint:disable:this identifier_name
    #endif

    /// Hook that allows to sanitize the event
    /// The hook is called before the event is cached or sent over the wire
    private var beforeSend = BeforeSendChain<PostHogEvent>()

    /// Replaces the event `beforeSend` chain with the provided blocks.
    ///
    /// Blocks run synchronously in array order before an event is cached or sent. Returning
    /// `nil` from any block drops the event and skips the remaining blocks.
    ///
    /// Prefer sampling or modifying your own custom events. Preserve PostHog internal events
    /// unchanged, since core features can require every event to work correctly.
    ///
    /// To sample an event, return `nil` for the share you drop. On the events you keep, set `$sample_type` to
    /// `["sampleByEvent"]`, `$sample_threshold` to the rate you keep, and `$sampled_events` to the sampled event names.
    ///
    /// - Parameter blocks: Ordered callbacks that can mutate or drop events.
    public func setBeforeSend(_ blocks: [BeforeSendBlock]) {
        beforeSend.set(blocks)
    }

    /// Replaces the event `beforeSend` chain with the provided blocks.
    ///
    /// - Parameter blocks: Ordered callbacks that can mutate or drop events.
    public func setBeforeSend(_ blocks: BeforeSendBlock...) {
        setBeforeSend(blocks)
    }

    /// Replaces the event `beforeSend` chain with blocks from an array typed
    /// `[(PostHogEvent) -> PostHogEvent?]`.
    ///
    /// The blocks can run on any thread, so they must be safe to call from any thread.
    ///
    /// - Parameter blocks: Ordered callbacks that can mutate or drop events.
    @_disfavoredOverload
    public func setBeforeSend(_ blocks: [(PostHogEvent) -> PostHogEvent?]) {
        setBeforeSend(BeforeSendChain<PostHogEvent>.wrapping(blocks))
    }

    /// Replaces the event `beforeSend` chain from Objective-C boxed callbacks.
    ///
    /// - Parameter blocks: Ordered Objective-C callback boxes.
    @available(swift, obsoleted: 1.0, message: "Use setBeforeSend(_ blocks: BeforeSendBlock...) instead")
    @objc public func setBeforeSend(_ blocks: [BoxedBeforeSendBlock]) {
        setBeforeSend(blocks.map { box in
            { @Sendable event in box.invokeSafely(with: event) }
        })
    }

    func runBeforeSend(_ event: PostHogEvent) -> PostHogEvent? {
        beforeSend.run(event)
    }
}
