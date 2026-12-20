import AppKit

enum PreferredBrowser: String, CaseIterable, Identifiable, Sendable {
    case system = "System Default"
    case safari = "Safari"
    case chrome = "Google Chrome"
    case firefox = "Firefox"
    case edge = "Microsoft Edge"
    case brave = "Brave"
    case arc = "Arc"
    case vivaldi = "Vivaldi"
    case zen = "Zen"
    case opera = "Opera"
    case duckduckgo = "DuckDuckGo"
    case orion = "Orion"
    case tor = "Tor Browser"
    case chromium = "Chromium"
    case librewolf = "LibreWolf"
    case waterfox = "Waterfox"
    case atlas = "ChatGPT Atlas"

    var id: String { rawValue }

    var bundleIdentifiers: [String]? {
        switch self {
        case .system:
            return nil
        case .safari:
            return ["com.apple.Safari"]
        case .chrome:
            return ["com.google.Chrome"]
        case .firefox:
            return ["org.mozilla.firefox"]
        case .edge:
            return ["com.microsoft.edgemac"]
        case .brave:
            return ["com.brave.Browser"]
        case .arc:
            return ["company.thebrowser.Browser"]
        case .vivaldi:
            return ["com.vivaldi.Vivaldi"]
        case .zen:
            return ["app.zen-browser.zen"]
        case .opera:
            return ["com.operasoftware.Opera"]
        case .duckduckgo:
            return ["com.duckduckgo.macos.browser"]
        case .orion:
            return ["com.kagi.kagimacOS", "com.kagi.kagimacOS.RC"]
        case .tor:
            return ["com.torproject.tor"]
        case .chromium:
            return ["org.chromium.Chromium"]
        case .librewolf:
            return ["io.gitlab.librewolf-community"]
        case .waterfox:
            return ["net.waterfox.waterfox"]
        case .atlas:
            return ["com.openai.atlas"]
        }
    }

    var installedApplicationURL: URL? {
        installedApplicationURL { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    func installedApplicationURL(using bundleLookup: (String) -> URL?) -> URL? {
        guard let bundleIdentifiers else { return nil }
        for bundleIdentifier in bundleIdentifiers {
            if let appURL = bundleLookup(bundleIdentifier) {
                return appURL
            }
        }
        return nil
    }

    var isInstalled: Bool {
        self == .system || installedApplicationURL != nil
    }

    static func availableBrowsers(
        using bundleLookup: ((String) -> URL?)? = nil
    ) -> [PreferredBrowser] {
        let lookup = bundleLookup ?? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
        return PreferredBrowser.allCases.filter { browser in
            browser == .system || browser.installedApplicationURL(using: lookup) != nil
        }
    }

    nonisolated static func loadAvailableBrowsers(
        using bundleLookup: (@Sendable (String) -> URL?)? = nil
    ) async -> [PreferredBrowser] {
        await Task.detached(priority: .userInitiated) {
            PreferredBrowser.availableBrowsers(using: bundleLookup)
        }.value
    }

    /// Initial picker list before the background scan finishes, seeded with `.system`
    /// plus the stored non-system browser so SwiftUI's `Picker` has a matching tag
    /// without running synchronous LaunchServices IPC.
    static func initialBrowsers(storedValue: String?) -> [PreferredBrowser] {
        let stored = PreferredBrowser(storedValue: storedValue)
        return stored == .system ? [.system] : [.system, stored]
    }

    /// Resolves a stored browser raw value against the scanned list, falling back to
    /// `.system` when the previously chosen browser is no longer installed.
    static func resolvedStoredPreference(
        _ storedValue: String,
        availableBrowsers: [PreferredBrowser]
    ) -> String {
        availableBrowsers.contains(where: { $0.rawValue == storedValue })
            ? storedValue
            : PreferredBrowser.system.rawValue
    }

    init(storedValue: String?) {
        guard let storedValue,
              let value = PreferredBrowser(rawValue: storedValue) else {
            self = .system
            return
        }
        self = value
    }
}

final class BrowserManager {
    static let shared = BrowserManager()

    private var defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func configure(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func preferredBrowser() -> PreferredBrowser {
        PreferredBrowser(storedValue: defaults.string(forKey: StoredPreference.preferredBrowser))
    }

    /// True only for `http`/`https` with a non-empty host. Pure, so the policy is
    /// unit-testable without touching `NSWorkspace`.
    static func isWebURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return false
        }
        return true
    }

    /// Opens a web URL, honouring the user's preferred browser. Only `http`/`https` is handed to the
    /// system: the URL can originate from a remote string (the GitHub release check's
    /// `GitHubRelease.htmlUrl`), and opening other schemes would make this a general "open anything"
    /// primitive.
    func open(_ url: URL, preferredBrowser: PreferredBrowser? = nil) {
        guard Self.isWebURL(url) else { return }

        let preference = preferredBrowser ?? self.preferredBrowser()
        guard let appURL = preference.installedApplicationURL else {
            NSWorkspace.shared.open(url)
            return
        }

        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: configuration, completionHandler: nil)
    }
}
