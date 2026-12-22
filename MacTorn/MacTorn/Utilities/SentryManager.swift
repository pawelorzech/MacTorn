import Foundation
import Sentry
import os.log

private let logger = Logger(subsystem: TornConstants.logSubsystem, category: "SentryManager")

/// Opt-in crash + error reporting via the Sentry SDK, sent to a self-hosted GlitchTip.
///
/// Off by default. User must enable explicitly via Settings or the one-time opt-in prompt.
/// All breadcrumbs and event URLs run through `tornRedactedURL` to strip the `key=`
/// query value before egress — Torn API keys must never leave the device.
enum SentryManager {
    static let enabledKey = "sentryEnabled"
    static let promptDecisionRecordedKey = "sentryPromptDecisionRecorded"
    static let legacyPromptShownVersionKey = "sentryPromptShownVersion"

    /// Shared plain-text privacy disclosure used by both the opt-in modal and Privacy settings.
    static let privacyDisclosureSummary =
        "Reports go to a self-hosted GlitchTip server in Germany (EU). No IP address is stored, and reports are deleted after 30 days."

    /// Public DSN — safe to embed in client builds (ingest endpoint, not a secret).
    /// Points at the developer's self-hosted GlitchTip (Sentry-compatible), org `orzech`, project `mactorn`.
    private static let dsn = "https://662094879e864ed0a29a945268be70cb@errors.orzech.me/19"

    private static var isStarted = false

    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey)
    }

    /// Returns whether the user has already answered the crash reporting prompt or toggled
    /// the setting. Any legacy non-empty `sentryPromptShownVersion` value is migrated to
    /// `promptDecisionRecordedKey` so returning users are never re-prompted after upgrading.
    static func hasRecordedPromptDecision(in defaults: UserDefaults = .standard) -> Bool {
        if defaults.bool(forKey: promptDecisionRecordedKey) {
            return true
        }
        if hasLegacyPromptDecision(defaults.string(forKey: legacyPromptShownVersionKey)) {
            defaults.set(true, forKey: promptDecisionRecordedKey)
            return true
        }
        return false
    }

    /// The opt-in prompt is offered at most once until the user makes a choice (Keep off,
    /// Enable, Escape, or toggling Settings), never once crash reporting is on, and never
    /// during first-run onboarding or before live Torn data has loaded.
    static func isPromptDue(
        in defaults: UserDefaults = .standard,
        hasLoadedLiveData: Bool = true,
        isDeferringForOnboarding: Bool = false
    ) -> Bool {
        shouldShowPrompt(
            isEnabled: isEnabled(in: defaults),
            hasRecordedDecision: hasRecordedPromptDecision(in: defaults),
            isIsolated: UITestConfiguration.isIsolated,
            hasLoadedLiveData: hasLoadedLiveData,
            isDeferringForOnboarding: isDeferringForOnboarding
        )
    }

    /// Pure prompt-gating policy so onboarding deferral, opt-in defaults, and legacy
    /// version-key migration stay unit-testable even when `UITestConfiguration.isIsolated`
    /// is true under XCTest.
    static func shouldShowPrompt(
        isEnabled: Bool,
        hasRecordedDecision: Bool,
        legacyPromptShownVersion: String? = nil,
        isIsolated: Bool,
        hasLoadedLiveData: Bool,
        isDeferringForOnboarding: Bool
    ) -> Bool {
        let hasPriorDecision = hasRecordedDecision || hasLegacyPromptDecision(legacyPromptShownVersion)
        return !isIsolated
            && !isEnabled
            && hasLoadedLiveData
            && !isDeferringForOnboarding
            && !hasPriorDecision
    }

    static func recordPromptDecision(in defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: promptDecisionRecordedKey)
    }

    private static func hasLegacyPromptDecision(_ version: String?) -> Bool {
        guard let version else { return false }
        return !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Call once at app launch. Starts the SDK only if the user has opted in.
    static func startIfEnabled(in defaults: UserDefaults = .standard) {
        guard shouldStart(isEnabled: isEnabled(in: defaults), isUITesting: UITestConfiguration.isIsolated) else {
            return
        }
        start()
    }

    /// Apply current toggle state. Call after the user flips the Settings switch.
    static func applyState(isEnabled: Bool) {
        // UI tests use fixture-backed networking and must remain completely hermetic,
        // including when a test happens to exercise the Settings toggle.
        guard !UITestConfiguration.isIsolated else { return }
        if isEnabled {
            start()
        } else if isStarted {
            SentrySDK.close()
            isStarted = false
        }
    }

    static func applyState(in defaults: UserDefaults = .standard) {
        applyState(isEnabled: isEnabled(in: defaults))
    }

    private static func start() {
        guard !isStarted else { return }
        isStarted = true

        let release = BuildInfo.appVersion

        SentrySDK.start { options in
            configure(options, release: release, environment: Self.environment())
        }
        logger.info("Sentry started, release \(release)")
    }

    /// Pure startup policy, separated from `SentrySDK.start` so privacy and transport
    /// invariants can be pinned without starting the SDK or making a network request.
    static func configure(_ options: Options, release: String, environment: String) {
        options.dsn = dsn
        options.releaseName = "mactorn@\(release)"
        options.environment = environment

        // Crash + errors only — no perf, no profiling, no replays.
        options.tracesSampleRate = 0.0

        // PII hygiene: never send IP, device name, etc.
        options.sendDefaultPii = false

        // Strip API keys from URLs in events + breadcrumbs.
        options.beforeSend = { event in scrub(event) }
        options.beforeBreadcrumb = { crumb in scrub(crumb) }

        // Redact URLs Sentry might capture from URLSession swizzling.
        options.enableNetworkTracking = false
        options.enableNetworkBreadcrumbs = false
        // Torn API 5xx are upstream noise, not MacTorn bugs — don't auto-capture them.
        options.enableCaptureFailedRequests = false
        // AppHang detection produces only system-frame events for MenuBarExtra apps
        // (CAFenceHandle, SkyLight display state) which are macOS doing its thing on
        // wake/animate, not actionable MacTorn bugs. Crashes still captured.
        options.enableAppHangTracking = false
    }

    static func shouldStart(isEnabled: Bool, isUITesting: Bool) -> Bool {
        isEnabled && !isUITesting
    }

    private static func environment() -> String {
        #if DEBUG
        return "debug"
        #else
        return "release"
        #endif
    }

    // MARK: - Scrubbing

    private static func scrub(_ event: Event) -> Event? {
        if let req = event.request {
            if let urlString = req.url, let url = URL(string: urlString) {
                req.url = tornRedactedURL(url)
            }
            req.queryString = nil
            // The key travels in `Authorization` on API v2. Nothing should attach request headers today
            // (network tracking, breadcrumbs and failed-request capture are disabled above, and sentry-cocoa
            // drops `Authorization` in its own sanitizer), but both are somebody else's decision; dropping
            // headers here makes "the key never reaches Sentry" an invariant MacTorn owns.
            req.headers = nil
            event.request = req
        }
        // Also walk breadcrumbs already attached at send time.
        if let crumbs = event.breadcrumbs {
            event.breadcrumbs = crumbs.compactMap { scrub($0) }
        }
        return event
    }

    private static func scrub(_ crumb: Breadcrumb) -> Breadcrumb? {
        if var data = crumb.data {
            for key in ["url", "request", "to"] {
                if let raw = data[key] as? String, let url = URL(string: raw) {
                    data[key] = tornRedactedURL(url)
                }
            }
            crumb.data = data
        }
        if let msg = crumb.message, msg.contains("key=") {
            // Defensive: if a redacted URL slipped through, drop the message.
            crumb.message = "[redacted url]"
        }
        return crumb
    }
}
