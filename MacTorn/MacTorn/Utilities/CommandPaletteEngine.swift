import Foundation

/// Sections displayed in the Cmd+K Command Palette.
enum CommandPaletteSection: String, CaseIterable, Hashable, Sendable {
    case modules = "Modules"
    case readyNow = "Ready now"
    case nextUp = "Next up"
    case settings = "Settings"
    case quickLinks = "Quick links"
    case commands = "Commands"

    var defaultOrder: Int {
        switch self {
        case .modules: return 0
        case .readyNow: return 1
        case .nextUp: return 2
        case .settings: return 3
        case .quickLinks: return 4
        case .commands: return 5
        }
    }
}

/// Concrete action executed when the user activates a Command Palette row.
enum CommandPaletteAction: Equatable, Sendable {
    case selectTab(AppTab)
    case openMoneyProperties
    case openSettings(SettingsSection?)
    case muteAlerts(QuickMutePreset)
    case resumeAlerts
    case refresh
    case quit
    case openURL(URL)
}

/// Lightweight, SwiftUI-independent representation of a "Ready now" action for indexing.
struct CommandPaletteReadyItem: Equatable, Sendable {
    let id: String
    let title: String
    let spoken: String
    let url: URL
}

/// A single searchable command row in the Command Palette.
struct CommandPaletteItem: Identifiable, Equatable, Sendable {
    let id: String
    let section: CommandPaletteSection
    let title: String
    let subtitle: String?
    let keywords: [String]
    let systemImage: String
    let shortcutHint: String?
    let trailingText: String?
    let isExternalLink: Bool
    let isReadyTone: Bool
    let action: CommandPaletteAction

    /// Precomputed lowercased tokens derived once at initialization so search passes
    /// avoid repeated string lowercasing and word splitting.
    let lowercasedTitle: String
    let lowercasedTitleWords: [String]
    let lowercasedSecondaryTokens: [String]

    init(
        id: String,
        section: CommandPaletteSection,
        title: String,
        subtitle: String? = nil,
        keywords: [String] = [],
        systemImage: String,
        shortcutHint: String? = nil,
        trailingText: String? = nil,
        isExternalLink: Bool = false,
        isReadyTone: Bool = false,
        action: CommandPaletteAction
    ) {
        self.id = id
        self.section = section
        self.title = title
        self.subtitle = subtitle
        self.keywords = keywords
        self.systemImage = systemImage
        self.shortcutHint = shortcutHint
        self.trailingText = trailingText
        self.isExternalLink = isExternalLink
        self.isReadyTone = isReadyTone
        self.action = action

        let titleLower = title.lowercased()
        self.lowercasedTitle = titleLower
        self.lowercasedTitleWords = titleLower
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)

        var secondary: [String] = []
        secondary.reserveCapacity((subtitle == nil ? 0 : 1) + keywords.count)
        if let subtitle {
            secondary.append(subtitle.lowercased())
        }
        for keyword in keywords {
            secondary.append(keyword.lowercased())
        }
        self.lowercasedSecondaryTokens = secondary
    }

    static func == (lhs: CommandPaletteItem, rhs: CommandPaletteItem) -> Bool {
        lhs.id == rhs.id &&
            lhs.section == rhs.section &&
            lhs.title == rhs.title &&
            lhs.subtitle == rhs.subtitle &&
            lhs.keywords == rhs.keywords &&
            lhs.systemImage == rhs.systemImage &&
            lhs.shortcutHint == rhs.shortcutHint &&
            lhs.trailingText == rhs.trailingText &&
            lhs.isExternalLink == rhs.isExternalLink &&
            lhs.isReadyTone == rhs.isReadyTone &&
            lhs.action == rhs.action
    }
}

/// A contiguous visual group of Command Palette rows under one section header.
struct CommandPaletteGroup: Identifiable, Equatable, Sendable {
    let section: CommandPaletteSection
    private(set) var items: [CommandPaletteItem]

    init(section: CommandPaletteSection, items: [CommandPaletteItem]) {
        self.section = section
        self.items = items
    }

    var id: CommandPaletteSection { section }

    fileprivate mutating func append(_ item: CommandPaletteItem) {
        items.append(item)
    }
}

/// Tracks the displayed Command Palette snapshot and highlighted command by stable ID
/// so background polls or expiring timers cannot shift Return onto a different command.
struct CommandPaletteSelectionState: Equatable, Sendable {
    private(set) var displayedItems: [CommandPaletteItem]
    private(set) var selectedID: String?
    private(set) var hasSynced: Bool
    /// Title of the previously selected item when a background update or activation check
    /// cleared selection because that item expired/vanished. Cleared on reselection or reset.
    private(set) var expiredItemTitle: String?

    init(
        displayedItems: [CommandPaletteItem] = [],
        selectedID: String? = nil,
        hasSynced: Bool = false,
        expiredItemTitle: String? = nil
    ) {
        self.displayedItems = displayedItems
        self.selectedID = selectedID
        self.hasSynced = hasSynced
        self.expiredItemTitle = expiredItemTitle
    }

    /// Currently highlighted item in the displayed snapshot, if still present.
    var selectedItem: CommandPaletteItem? {
        guard let selectedID else { return nil }
        return displayedItems.first { $0.id == selectedID }
    }

    /// Replaces the displayed snapshot and selects the first item (used on appear and query changes).
    mutating func reset(with items: [CommandPaletteItem]) {
        displayedItems = items
        selectedID = items.first?.id
        hasSynced = true
        expiredItemTitle = nil
    }

    /// Updates the displayed snapshot after a background poll or timer tick without changing the query.
    /// Keeps `selectedID` if it still exists (even if its index shifted); clears selection (`nil`)
    /// if the previously selected item vanished so the user must reselect before activating.
    /// Returns `true` when a previously selected item vanished and cleared selection.
    @discardableResult
    mutating func reconcile(with items: [CommandPaletteItem]) -> Bool {
        let previousTitle = selectedItem?.title
        displayedItems = items
        hasSynced = true
        guard let currentID = selectedID else { return false }
        if !items.contains(where: { $0.id == currentID }) {
            selectedID = nil
            expiredItemTitle = previousTitle
            return true
        }
        return false
    }

    /// Moves keyboard selection within `displayedItems`.
    /// When no item is currently selected (for example, after a selected timer expired),
    /// Down selects the first item and Up selects the last item.
    mutating func moveSelection(by delta: Int) {
        guard !displayedItems.isEmpty else {
            selectedID = nil
            return
        }
        expiredItemTitle = nil
        guard let currentID = selectedID,
              let currentIndex = displayedItems.firstIndex(where: { $0.id == currentID }) else {
            selectedID = delta >= 0 ? displayedItems.first?.id : displayedItems.last?.id
            return
        }
        let nextIndex = (currentIndex + delta + displayedItems.count) % displayedItems.count
        selectedID = displayedItems[nextIndex].id
    }

    /// Resolves and validates a specific command by ID against both the displayed snapshot
    /// and the latest live results (used by both keyboard and pointer activation).
    /// If the item vanished before activation, updates the displayed snapshot, clears selection
    /// (requiring reselection), records `expiredItemTitle`, and returns `nil`.
    mutating func resolveForActivation(
        id: String,
        in liveResults: [CommandPaletteItem]
    ) -> CommandPaletteItem? {
        if !hasSynced {
            displayedItems = liveResults
            hasSynced = true
            guard let liveMatch = liveResults.first(where: { $0.id == id }) else {
                selectedID = nil
                return nil
            }
            selectedID = liveMatch.id
            expiredItemTitle = nil
            return liveMatch
        }
        guard let displayedMatch = displayedItems.first(where: { $0.id == id }) else {
            displayedItems = liveResults
            selectedID = nil
            hasSynced = true
            return nil
        }
        guard let liveMatch = liveResults.first(where: { $0.id == id }) else {
            displayedItems = liveResults
            selectedID = nil
            hasSynced = true
            expiredItemTitle = displayedMatch.title
            return nil
        }
        selectedID = liveMatch.id
        expiredItemTitle = nil
        return liveMatch
    }

    /// Resolves and validates the highlighted command by ID against both the displayed snapshot
    /// and the latest live results. If the highlighted item vanished before activation, updates
    /// the displayed snapshot, clears selection (requiring reselection), and returns `nil`.
    mutating func resolveSelectedForActivation(in liveResults: [CommandPaletteItem]) -> CommandPaletteItem? {
        guard let id = selectedID else {
            displayedItems = liveResults
            selectedID = nil
            hasSynced = true
            return nil
        }
        return resolveForActivation(id: id, in: liveResults)
    }
}

/// Decoupled snapshot of app state fed into `CommandPaletteEngine`.
struct CommandPaletteInput: Equatable, Sendable {
    var hasAPIKey: Bool
    var upcomingEvents: [NextEvent]
    var readyItems: [CommandPaletteReadyItem]
    var quickLinks: [KeyboardShortcut]
    var boosterTarget: BoosterCooldownTarget
    var alertsEnabled: Bool
    var isAlertsTemporarilyMuted: Bool

    init(
        hasAPIKey: Bool = true,
        upcomingEvents: [NextEvent] = [],
        readyItems: [CommandPaletteReadyItem] = [],
        quickLinks: [KeyboardShortcut] = [],
        boosterTarget: BoosterCooldownTarget = .boosters,
        alertsEnabled: Bool = false,
        isAlertsTemporarilyMuted: Bool = false
    ) {
        self.hasAPIKey = hasAPIKey
        self.upcomingEvents = upcomingEvents
        self.readyItems = readyItems
        self.quickLinks = quickLinks
        self.boosterTarget = boosterTarget
        self.alertsEnabled = alertsEnabled
        self.isAlertsTemporarilyMuted = isAlertsTemporarilyMuted
    }
}

/// Pure, deterministic indexing and ranking engine for the Cmd+K Command Palette.
/// Performs no I/O, no network calls, and no SwiftUI view work.
struct CommandPaletteEngine: Sendable {
    private static let propertiesModuleItem = CommandPaletteItem(
        id: "module.properties",
        section: .modules,
        title: "Properties",
        subtitle: "Money · Account",
        keywords: ["money", "account", "property", "rent", "lease", "market value", "tab", "module"],
        systemImage: "house",
        action: .openMoneyProperties
    )

    private static let moduleItems: [CommandPaletteItem] = AppTab.inNavigationOrder.flatMap { tab in
        let shortcut = MacTornCommand.go(tab).keyEquivalent.map { "Cmd+\($0)" }
        let item = CommandPaletteItem(
            id: "module.\(tab.rawValue.lowercased())",
            section: .modules,
            title: tab.rawValue,
            subtitle: tab.group.rawValue,
            keywords: [tab.group.rawValue, "tab", "module"] + (shortcut.map { [$0.lowercased()] } ?? []),
            systemImage: tab.icon,
            shortcutHint: shortcut,
            action: .selectTab(tab)
        )
        return tab == .money ? [item, propertiesModuleItem] : [item]
    }

    private static let settingsItems: [CommandPaletteItem] = SettingsSection.allCases.map(makeSettingsItem(for:))

    private static let accountSettingsItem: CommandPaletteItem = settingsItems.first { $0.id == "settings.\(SettingsSection.account.rawValue)" }
        ?? makeSettingsItem(for: .account)

    private static let resumeAlertsItem = CommandPaletteItem(
        id: "command.alerts.resume",
        section: .commands,
        title: "Resume alerts",
        subtitle: "Unmute notifications",
        keywords: ["unmute", "alerts", "notifications", "sound", "resume", "pause"],
        systemImage: "bell",
        action: .resumeAlerts
    )

    private static let quickMuteItems: [CommandPaletteItem] = QuickMutePreset.allCases.map { preset in
        CommandPaletteItem(
            id: "command.alerts.mute.\(preset.id)",
            section: .commands,
            title: preset.menuTitle,
            subtitle: "Pause notifications",
            keywords: [
                preset.chipTitle.lowercased(),
                preset.accessibilityLabel.lowercased(),
                "mute",
                "pause",
                "snooze",
                "quiet",
                "alerts",
                "notifications",
            ],
            systemImage: "bell.slash",
            action: .muteAlerts(preset)
        )
    }

    private static let quitItem = CommandPaletteItem(
        id: "command.quit",
        section: .commands,
        title: "Quit MacTorn",
        subtitle: "Exit app",
        keywords: ["exit", "close", "terminate", "cmd+q"],
        systemImage: "power",
        shortcutHint: "Cmd+Q",
        action: .quit
    )

    private static let baseCommandItems: [CommandPaletteItem] = [
        CommandPaletteItem(
            id: "command.refresh",
            section: .commands,
            title: "Refresh",
            subtitle: "Reload Torn data",
            keywords: ["reload", "sync", "update", "fetch", "cmd+r"],
            systemImage: "arrow.clockwise",
            shortcutHint: "Cmd+R",
            action: .refresh
        ),
        CommandPaletteItem(
            id: "command.settings",
            section: .commands,
            title: "Settings",
            subtitle: "Preferences",
            keywords: ["preferences", "config", "options", "cmd+,"],
            systemImage: "slider.horizontal.3",
            shortcutHint: "Cmd+,",
            action: .openSettings(nil)
        ),
        quitItem,
    ]

    private static let firstRunItems: [CommandPaletteItem] = [
        accountSettingsItem,
        quitItem,
    ]

    init() {}

    /// Builds the full index of available commands for the current app state.
    /// Before API key setup (`hasAPIKey == false`), only Account settings and Quit appear.
    func items(from input: CommandPaletteInput) -> [CommandPaletteItem] {
        guard input.hasAPIKey else {
            return Self.firstRunItems
        }

        let alertCommandCount = input.alertsEnabled
            ? Self.quickMuteItems.count + (input.isAlertsTemporarilyMuted ? 1 : 0)
            : 0
        var catalog: [CommandPaletteItem] = []
        catalog.reserveCapacity(
            Self.moduleItems.count +
                input.readyItems.count +
                input.upcomingEvents.count +
                Self.settingsItems.count +
                input.quickLinks.count +
                alertCommandCount +
                Self.baseCommandItems.count
        )

        // 1. Every AppTab module with its AppGroup subtitle and the shortcut the menu registers.
        catalog.append(contentsOf: Self.moduleItems)

        // 2. Active "Ready now" items.
        for ready in input.readyItems {
            catalog.append(
                CommandPaletteItem(
                    id: "ready.\(ready.id)",
                    section: .readyNow,
                    title: ready.title,
                    subtitle: ready.spoken,
                    keywords: [ready.spoken, "ready", "now", "open", "torn"],
                    systemImage: "checkmark.circle.fill",
                    trailingText: "Ready",
                    isExternalLink: true,
                    isReadyTone: true,
                    action: .openURL(ready.url)
                )
            )
        }

        // 3. Active upcoming "Next up" timers (soonest first).
        for event in input.upcomingEvents where !event.isReady {
            guard let destination = event.destination(boosterTarget: input.boosterTarget) else { continue }
            let displayTitle: String
            var keywords: [String] = [event.category.label, event.category.destinationLabel, "timer", "next up"]
            if event.category == .booster && input.boosterTarget == .alcohol {
                displayTitle = "Alcohol ready"
                keywords.append("alcohol")
                keywords.append("booster")
            } else {
                displayTitle = event.title
            }

            let action: CommandPaletteAction
            let isExternalLink: Bool
            let subtitle: String
            switch destination.action(hasNavigation: true) {
            case .selectTab(let tab):
                action = .selectTab(tab)
                isExternalLink = false
                subtitle = "Open \(tab.rawValue) tab"
                keywords.append(tab.rawValue)
                keywords.append(tab.group.rawValue)
                keywords.append("tab")
            case .selectMoneyProperties:
                action = .openMoneyProperties
                isExternalLink = false
                subtitle = "Open Properties in Money"
                keywords.append(contentsOf: ["Properties", AppTab.money.rawValue, AppTab.money.group.rawValue, "tab"])
            case .openURL(let url):
                action = .openURL(url)
                isExternalLink = true
                subtitle = event.category.destinationLabel
            }

            let formattedCountdown = event.eta < CountdownSchedule.coarseThresholdSeconds
                ? TornFormatter.clock(event.eta)
                : TornFormatter.coarseDuration(event.eta)

            catalog.append(
                CommandPaletteItem(
                    id: "nextUp.\(event.id)",
                    section: .nextUp,
                    title: displayTitle,
                    subtitle: subtitle,
                    keywords: keywords,
                    systemImage: event.systemImage,
                    trailingText: formattedCountdown,
                    isExternalLink: isExternalLink,
                    action: action
                )
            )
        }

        // 4. All 5 Settings sections.
        catalog.append(contentsOf: Self.settingsItems)

        // 5. User-saved Quick Links with valid web URLs.
        for shortcut in input.quickLinks {
            guard let url = URL(string: shortcut.url), BrowserManager.isWebURL(url) else {
                continue
            }
            let displayURL = QuickLinks.displayURL(for: shortcut.url)
            catalog.append(
                CommandPaletteItem(
                    id: "quickLink.\(shortcut.id)",
                    section: .quickLinks,
                    title: shortcut.name,
                    subtitle: displayURL,
                    keywords: [displayURL, "quick link", "link", "open", "torn"],
                    systemImage: "link",
                    isExternalLink: true,
                    action: .openURL(url)
                )
            )
        }

        // 6. Core commands (Quick Mute / Resume alerts when enabled, Refresh, Settings, Quit).
        if input.alertsEnabled {
            if input.isAlertsTemporarilyMuted {
                catalog.append(Self.resumeAlertsItem)
            }
            catalog.append(contentsOf: Self.quickMuteItems)
        }
        catalog.append(contentsOf: Self.baseCommandItems)

        return catalog
    }

    /// Filters and ranks `items` for `query`, returning results in flat top-to-bottom visual
    /// order grouped by section.
    ///
    /// Ranking tiers (lower is higher priority):
    /// - 0: exact case-insensitive title match
    /// - 1: title prefix match
    /// - 2: word-boundary prefix match within title
    /// - 3: title substring match
    /// - 4: subtitle or keyword prefix match
    /// - 5: subtitle or keyword substring match
    ///
    /// Ties preserve deterministic catalog order. Sections are ordered by their best-ranked
    /// item so the top-ranked match always lands at index 0.
    func search(query: String, in items: [CommandPaletteItem]) -> [CommandPaletteItem] {
        let normalizedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedQuery.isEmpty else {
            return items
        }

        struct ScoredItem {
            let item: CommandPaletteItem
            let score: Int
            let originalIndex: Int
        }

        struct SectionBucket {
            var bestScore: Int = Int.max
            var items: [ScoredItem] = []

            mutating func append(_ entry: ScoredItem) {
                if entry.score < bestScore {
                    bestScore = entry.score
                }
                items.append(entry)
            }
        }

        // Bucket matches by section while tracking each section's minimum score in one pass.
        var bySection: [CommandPaletteSection: SectionBucket] = [:]
        var totalMatched = 0

        for (index, item) in items.enumerated() {
            if let score = matchScore(for: item, normalizedQuery: normalizedQuery) {
                let entry = ScoredItem(item: item, score: score, originalIndex: index)
                bySection[item.section, default: SectionBucket()].append(entry)
                totalMatched += 1
            }
        }

        guard totalMatched > 0 else { return [] }

        let orderedSections = bySection.keys.sorted { lhs, rhs in
            let lhsBest = bySection[lhs]?.bestScore ?? Int.max
            let rhsBest = bySection[rhs]?.bestScore ?? Int.max
            if lhsBest != rhsBest {
                return lhsBest < rhsBest
            }
            return lhs.defaultOrder < rhs.defaultOrder
        }

        var flatResults: [CommandPaletteItem] = []
        flatResults.reserveCapacity(totalMatched)
        for section in orderedSections {
            guard var sectionItems = bySection[section]?.items else { continue }
            sectionItems.sort { lhs, rhs in
                if lhs.score != rhs.score {
                    return lhs.score < rhs.score
                }
                return lhs.originalIndex < rhs.originalIndex
            }
            for entry in sectionItems {
                flatResults.append(entry.item)
            }
        }
        return flatResults
    }

    /// Groups an already-ordered flat result array into contiguous section blocks without
    /// changing item order.
    func grouped(_ items: [CommandPaletteItem]) -> [CommandPaletteGroup] {
        guard !items.isEmpty else { return [] }
        var groups: [CommandPaletteGroup] = []
        groups.reserveCapacity(CommandPaletteSection.allCases.count)
        for item in items {
            if !groups.isEmpty, groups[groups.count - 1].section == item.section {
                groups[groups.count - 1].append(item)
            } else {
                groups.append(CommandPaletteGroup(section: item.section, items: [item]))
            }
        }
        return groups
    }

    /// Spoken VoiceOver announcement describing the current result count.
    static func resultCountAnnouncement(for count: Int) -> String {
        switch count {
        case 0: return "No matching commands"
        case 1: return "1 matching command"
        default: return "\(count) matching commands"
        }
    }

    /// VoiceOver destination hint describing what activating a Command Palette item does.
    static func accessibilityHint(for item: CommandPaletteItem) -> String {
        switch item.action {
        case .selectTab(let tab):
            return "Opens \(tab.rawValue) tab in MacTorn"
        case .openMoneyProperties:
            return "Opens Properties in Money tab in MacTorn"
        case .openSettings(let section):
            if let section {
                return "Opens \(section.title) settings in MacTorn"
            }
            return "Opens Settings in MacTorn"
        case .openURL:
            return "Opens in your browser"
        case .muteAlerts(let preset):
            return preset.accessibilityLabel
        case .resumeAlerts:
            return "Resumes alert notifications"
        case .refresh:
            return "Reloads Torn data"
        case .quit:
            return "Quits MacTorn"
        }
    }

    /// Spoken VoiceOver announcement posted when arrow-key navigation changes the highlighted row.
    static func selectionAnnouncement(for item: CommandPaletteItem, index: Int, total: Int) -> String {
        var parts: [String] = [item.title]
        if let subtitle = item.subtitle, !subtitle.isEmpty {
            parts.append(subtitle)
        } else {
            parts.append(item.section.rawValue)
        }
        if let trailing = item.trailingText, !trailing.isEmpty {
            parts.append(trailing)
        }
        parts.append(accessibilityHint(for: item))
        if total > 0 {
            parts.append("\(index + 1) of \(total)")
        }
        return parts.joined(separator: ", ")
    }

    /// Status notice and VoiceOver announcement shown when a selected timer expires and clears selection.
    static func expiredSelectionAnnouncement(expiredTitle: String?, remainingCount: Int) -> String {
        let subject = expiredTitle.map { "\($0) expired." } ?? "Selected timer expired."
        if remainingCount > 0 {
            return "\(subject) Press Down to select another command."
        }
        return "\(subject) No matching commands remain."
    }

    // MARK: - Helpers

    private static func makeSettingsItem(for section: SettingsSection) -> CommandPaletteItem {
        var keywords = ["settings", section.rawValue.lowercased(), section.compactTitle.lowercased()]
        switch section {
        case .account:
            keywords.append(contentsOf: ["api", "key", "login", "connection", "backup", "restore", "export", "import", "json", "privacy"])
        case .notifications:
            keywords.append(contentsOf: ["notifications", "alerts", "sound", "banner", "mute", "quiet", "quiet hours", "pause", "snooze", "company"])
        case .display:
            keywords.append(contentsOf: ["appearance", "theme", "dark", "light", "menu bar", "browser"])
        case .modules:
            keywords.append(contentsOf: ["polling", "interval", "enable", "disable"])
        case .quickLinks:
            keywords.append(contentsOf: ["quick links", "shortcuts", "about", "credits"])
        }
        return CommandPaletteItem(
            id: "settings.\(section.rawValue)",
            section: .settings,
            title: section.title,
            subtitle: "Settings",
            keywords: keywords,
            systemImage: section.icon,
            action: .openSettings(section)
        )
    }

    private func matchScore(for item: CommandPaletteItem, normalizedQuery: String) -> Int? {
        if item.lowercasedTitle == normalizedQuery {
            return 0
        }
        if item.lowercasedTitle.hasPrefix(normalizedQuery) {
            return 1
        }
        if item.lowercasedTitleWords.contains(where: { $0.hasPrefix(normalizedQuery) }) {
            return 2
        }
        if item.lowercasedTitle.contains(normalizedQuery) {
            return 3
        }
        if item.lowercasedSecondaryTokens.contains(where: { $0.hasPrefix(normalizedQuery) }) {
            return 4
        }
        if item.lowercasedSecondaryTokens.contains(where: { $0.contains(normalizedQuery) }) {
            return 5
        }
        return nil
    }
}
