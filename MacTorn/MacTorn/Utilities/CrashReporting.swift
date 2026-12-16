import Foundation
import os.log

#if canImport(FirebaseCore) && canImport(FirebaseCrashlytics)
import FirebaseCore
import FirebaseCrashlytics
#endif

private let logger = Logger(subsystem: TornConstants.logSubsystem, category: "CrashReporting")

/// The user's choice to send crash reports. On by default (decision 2026-12-16); the Settings
/// switch flips it, and `CrashReporting.apply(enabled:)` carries it to Crashlytics.
enum CrashReportsPreference {
    static let key = "crashReportsEnabled"

    /// A missing value means the user has never chosen, which counts as on.
    static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static func set(_ enabled: Bool, in defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key)
    }
}

/// Crash reporting through Firebase Crashlytics (Crashlytics only, no Analytics).
///
/// `GoogleService-Info.plist` is not in the public repository: the build copies it into the
/// app bundle from `~/.config/mactorn/` when it exists (see CLAUDE.md, Build). Without it
/// there is nothing to configure, so the app runs and simply reports nothing.
enum CrashReporting {
    static let configResource = "GoogleService-Info"

    private static var isConfigured = false

    static var hasConfigFile: Bool {
        Bundle.main.path(forResource: configResource, ofType: "plist") != nil
    }

    /// Pure startup policy, separate from the SDK so it can be pinned without starting it.
    /// Debug builds never report: a crash while developing is not a field crash.
    static func shouldConfigure(hasConfigFile: Bool, isIsolated: Bool, isDebugBuild: Bool) -> Bool {
        hasConfigFile && !isIsolated && !isDebugBuild
    }

    /// Call once at launch. Configures Firebase, then hands it the user's choice.
    static func startIfPossible(defaults: UserDefaults = .standard) {
        #if DEBUG
        let isDebugBuild = true
        #else
        let isDebugBuild = false
        #endif
        guard shouldConfigure(hasConfigFile: hasConfigFile,
                              isIsolated: UITestConfiguration.isIsolated,
                              isDebugBuild: isDebugBuild) else { return }
        #if canImport(FirebaseCore) && canImport(FirebaseCrashlytics)
        guard !isConfigured else { return }
        FirebaseApp.configure()
        isConfigured = true
        apply(enabled: CrashReportsPreference.isEnabled(in: defaults))
        logger.info("Crashlytics configured")
        #endif
    }

    /// Carries the preference to Crashlytics. Call on every change of the Settings switch.
    static func apply(enabled: Bool) {
        #if canImport(FirebaseCore) && canImport(FirebaseCrashlytics)
        guard isConfigured else { return }
        Crashlytics.crashlytics().setCrashlyticsCollectionEnabled(enabled)
        logger.info("Crash report collection \(enabled ? "on" : "off")")
        #endif
    }
}

/// The words next to the Settings switch, in the user's language. MacTorn's interface is
/// English only, but this sentence is a privacy promise, so Polish speakers get it in Polish.
struct CrashReportsCopy: Equatable {
    let title: String
    let detail: String

    static let english = CrashReportsCopy(
        title: "Send crash reports",
        detail: "Only to catch bugs. A report holds the crash details, Mac model and app version, never your data."
    )

    static let polish = CrashReportsCopy(
        title: "Wysyłaj raporty o błędach",
        detail: "Tylko po to, żeby łapać błędy. Raport zawiera opis awarii, model Maca i wersję apki, nigdy Twoich danych."
    )

    static func forLanguages(_ languages: [String] = Locale.preferredLanguages) -> CrashReportsCopy {
        languages.first?.lowercased().hasPrefix("pl") == true ? .polish : .english
    }
}
