import Foundation
import Observation

enum AppGroup: String, CaseIterable {
    case now = "Now"
    case account = "Account"
    case watch = "Watch"

    /// Display order within the group, and — flattened — the order of the ⌘1…⌘9 shortcuts.
    var tabs: [AppTab] {
        switch self {
        case .now: return [.status, .travel, .attacks]
        case .account: return [.money, .stocks, .company, .faction]
        case .watch: return [.watchlist, .forums]
        }
    }

    static func group(of tab: AppTab) -> AppGroup {
        allCases.first { $0.tabs.contains(tab) } ?? .now
    }
}

enum AppTab: String, CaseIterable {
    case status = "Status"
    case travel = "Travel"
    case money = "Money"
    case stocks = "Stocks"
    case company = "Company"
    case attacks = "Attacks"
    case faction = "Faction"
    case watchlist = "Watchlist"
    case forums = "Forums"

    static var inNavigationOrder: [AppTab] { AppGroup.allCases.flatMap(\.tabs) }

    /// `mactorn://travel` and friends: the lowercased tab name.
    /// Legacy `"properties"` / `"Properties"` routes map to `.money`.
    init?(route: String) {
        let normalized = route.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized == "properties" {
            self = .money
            return
        }
        guard let tab = AppTab.allCases.first(where: { $0.rawValue.lowercased() == normalized }) else {
            return nil
        }
        self = tab
    }

    /// Resolves a persisted or deep-linked tab name, mapping legacy `"Properties"` / `"properties"`
    /// values to `.money`.
    static func migrated(from rawValue: String) -> AppTab? {
        AppTab(route: rawValue)
    }

    var icon: String {
        switch self {
        case .status: return "waveform.path.ecg"
        case .travel: return "airplane"
        case .money: return "dollarsign.circle"
        case .stocks: return "chart.line.uptrend.xyaxis"
        case .company: return "briefcase"
        case .attacks: return "scope"
        case .faction: return "person.2"
        case .watchlist: return "tag"
        case .forums: return "bubble.left"
        }
    }

    var group: AppGroup { AppGroup.group(of: self) }
}

/// Specific collapsible sections inside `MoneyView` that navigation can focus and expand.
enum MoneySection: Hashable, Sendable {
    case properties
}

/// The keyboard contract for MacTorn itself, shared by the macOS command menu and the
/// popover's hidden shortcut buttons. Torn website shortcuts are separate and user-customisable.
enum MacTornCommand: Hashable, Identifiable {
    case commandPalette
    case refresh
    case settings
    case go(AppTab)

    static var navigation: [MacTornCommand] { AppTab.inNavigationOrder.map(MacTornCommand.go) }

    var id: String {
        switch self {
        case .commandPalette: return "commandPalette"
        case .refresh: return "refresh"
        case .settings: return "settings"
        case .go(let tab): return "go.\(tab.rawValue)"
        }
    }

    var title: String {
        switch self {
        case .commandPalette: return "Command Palette…"
        case .refresh: return "Refresh"
        case .settings: return "Settings…"
        case .go(let tab): return "Go to \(tab.rawValue)"
        }
    }

    static func keyEquivalent(forPosition position: Int) -> Character? {
        guard (1...9).contains(position) else { return nil }
        return Character(String(position))
    }

    var keyEquivalent: Character? {
        switch self {
        case .commandPalette: return "k"
        case .refresh: return "r"
        case .settings: return ","
        case .go(let tab):
            guard let index = AppTab.inNavigationOrder.firstIndex(of: tab) else { return nil }
            return Self.keyEquivalent(forPosition: index + 1)
        }
    }

    var tab: AppTab? {
        if case .go(let tab) = self { return tab }
        return nil
    }
}

/// Shared by the menu-bar popover and the macOS command menu. Keeping selection and
/// Settings presentation in one observable object prevents keyboard commands and clicks
/// from drifting into different destinations.
@Observable
final class AppNavigationState {
    private(set) var selectedTab: AppTab
    private(set) var isShowingSettings: Bool
    private(set) var isShowingCommandPalette: Bool
    /// Pending Money sub-section focus request (e.g. from `mactorn://properties`,
    /// Status Next Up rent expiry, rent alerts, or Cmd+K `"Properties"`).
    private(set) var pendingMoneySection: MoneySection?
    /// Which Settings section is open. Lives here rather than in the view so a module can
    /// send the player straight to its own switches.
    var settingsSection: SettingsSection = .account

    init(
        selectedTab: AppTab = .status,
        isShowingSettings: Bool = false,
        isShowingCommandPalette: Bool = false
    ) {
        self.selectedTab = selectedTab
        self.isShowingSettings = isShowingSettings
        self.isShowingCommandPalette = isShowingCommandPalette
    }

    func select(_ tab: AppTab) {
        selectedTab = tab
        isShowingSettings = false
        isShowingCommandPalette = false
        pendingMoneySection = nil
    }

    func selectMoneyProperties() {
        selectedTab = .money
        isShowingSettings = false
        isShowingCommandPalette = false
        pendingMoneySection = .properties
    }

    @discardableResult
    func consumePendingMoneySection() -> MoneySection? {
        defer { pendingMoneySection = nil }
        return pendingMoneySection
    }

    /// Routes a deep-link host or persisted tab name, mapping `"properties"` to `.money`
    /// with the Properties section expanded.
    func open(route: String?) {
        guard let route = route?.trimmingCharacters(in: .whitespacesAndNewlines), !route.isEmpty else {
            select(.status)
            return
        }
        if route.caseInsensitiveCompare("properties") == .orderedSame {
            selectMoneyProperties()
            return
        }
        select(AppTab(route: route) ?? .status)
    }

    func open(url: URL) {
        guard url.scheme?.lowercased() == "mactorn" else { return }
        open(route: url.host)
    }

    func showSettings(_ section: SettingsSection? = nil) {
        if let section { settingsSection = section }
        isShowingSettings = true
        isShowingCommandPalette = false
    }

    func toggleSettings() {
        isShowingSettings.toggle()
        isShowingCommandPalette = false
    }

    func showCommandPalette() {
        isShowingCommandPalette = true
    }

    func toggleCommandPalette() {
        isShowingCommandPalette.toggle()
    }

    @discardableResult
    func dismissCommandPalette() -> Bool {
        guard isShowingCommandPalette else { return false }
        isShowingCommandPalette = false
        return true
    }

    @discardableResult
    func dismissSettings(hasConfiguredAccount: Bool) -> Bool {
        guard hasConfiguredAccount, isShowingSettings else { return false }
        isShowingSettings = false
        return true
    }
}

