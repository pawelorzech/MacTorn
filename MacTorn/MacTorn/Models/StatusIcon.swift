import Foundation

/// Filterable category groups for Torn's active player status icons.
enum StatusIconCategory: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case health
    case financial
    case activities
    case membership
    case account
    case other

    var id: String { rawValue }

    var label: String {
        switch self {
        case .health: return "Health & Addiction"
        case .financial: return "Property & Finance"
        case .activities: return "Books, Wars & Activities"
        case .membership: return "Faction & Company"
        case .account: return "Account & Badges"
        case .other: return "Other"
        }
    }

    var systemImage: String {
        switch self {
        case .health: return "cross.case.fill"
        case .financial: return "dollarsign.circle"
        case .activities: return "book.fill"
        case .membership: return "building.2"
        case .account: return "person.badge.shield.checkmark"
        case .other: return "info.circle"
        }
    }
}

/// Structured drug addiction tier parsed from Torn's `icon57`–`icon61` status icons.
enum AddictionTier: Int, Comparable, CaseIterable, Equatable, Sendable {
    case mild = 57
    case moderate = 58
    case heavy = 59
    case severe = 60
    case extreme = 61

    var iconKey: String { "icon\(rawValue)" }

    /// Lower bound of the battle-stat addiction reduction range (%).
    var minPercent: Int {
        switch self {
        case .mild: return 1
        case .moderate: return 5
        case .heavy: return 11
        case .severe: return 21
        case .extreme: return 30
        }
    }

    /// Upper bound of the battle-stat addiction reduction range (%), or `nil` for 30%+.
    var maxPercent: Int? {
        switch self {
        case .mild: return 4
        case .moderate: return 10
        case .heavy: return 20
        case .severe: return 30
        case .extreme: return nil
        }
    }

    /// Midpoint/conservative percentage used for Switzerland rehab estimation when exact
    /// company addiction penalty is unavailable.
    var estimatedPercent: Double {
        switch self {
        case .mild: return 2.5
        case .moderate: return 7.5
        case .heavy: return 15.5
        case .severe: return 25.5
        case .extreme: return 35.0
        }
    }

    var label: String {
        switch self {
        case .mild: return "Mild"
        case .moderate: return "Moderate"
        case .heavy: return "Heavy"
        case .severe: return "Severe"
        case .extreme: return "Extreme"
        }
    }

    var rangeLabel: String {
        switch self {
        case .mild: return "-1% to -4%"
        case .moderate: return "-5% to -10%"
        case .heavy: return "-11% to -20%"
        case .severe: return "-21% to -30%"
        case .extreme: return "-30%+"
        }
    }

    var displayLabel: String {
        "\(label) (\(rangeLabel))"
    }

    static func < (lhs: AddictionTier, rhs: AddictionTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Static catalog metadata for a Torn status icon key (e.g. `"icon57"`).
struct StatusIconDefinition: Equatable, Sendable {
    let systemImage: String
    let tone: Board.Tone
    let category: StatusIconCategory
    let destination: URL
}

/// One resolved active status icon ready to display in `StatusView`.
struct StatusIconItem: Identifiable, Equatable, Sendable {
    let id: String
    let description: String
    let systemImage: String
    let tone: Board.Tone
    let category: StatusIconCategory
    let destination: URL
}

/// Maps Torn `user?selections=icons` keys (`icon3`–`icon86` plus future unknown keys) to native
/// SF Symbols, semantic `Board.Tone` urgency states, filter categories, and `TornLink` targets.
enum StatusIconCatalog {
    static let fallback = StatusIconDefinition(
        systemImage: "info.circle",
        tone: .idle,
        category: .other,
        destination: TornLink.home
    )

    private static let donatorURL = TornLink.page("donator.php")
    private static let jailURL = TornLink.page("jailview.php")
    private static let jobsURL = TornLink.page("jobs.php")
    private static let loanURL = TornLink.page("loan.php")
    private static let auctionURL = TornLink.page("amarket.php")

    private static let definitions: [String: StatusIconDefinition] = {
        var map: [String: StatusIconDefinition] = [:]

        // Account & Badges
        map["icon1"] = StatusIconDefinition(systemImage: "circle.fill", tone: .idle, category: .account, destination: TornLink.home)
        map["icon2"] = StatusIconDefinition(systemImage: "checkmark.seal.fill", tone: .idle, category: .account, destination: TornLink.home)
        map["icon3"] = StatusIconDefinition(systemImage: "star.fill", tone: .ready, category: .account, destination: donatorURL)
        map["icon4"] = StatusIconDefinition(systemImage: "star.circle.fill", tone: .ready, category: .account, destination: donatorURL)
        map["icon5"] = StatusIconDefinition(systemImage: "arrow.up.circle.fill", tone: .ready, category: .account, destination: TornLink.home)
        map["icon6"] = StatusIconDefinition(systemImage: "person.fill", tone: .idle, category: .account, destination: TornLink.home)
        map["icon7"] = StatusIconDefinition(systemImage: "person.fill", tone: .idle, category: .account, destination: TornLink.home)
        map["icon8"] = StatusIconDefinition(systemImage: "heart.fill", tone: .idle, category: .account, destination: TornLink.properties)
        map["icon10"] = StatusIconDefinition(systemImage: "checkmark.seal.fill", tone: .idle, category: .account, destination: TornLink.home)
        map["icon11"] = StatusIconDefinition(systemImage: "wrench.and.screwdriver.fill", tone: .idle, category: .account, destination: TornLink.home)
        map["icon62"] = StatusIconDefinition(systemImage: "circle.fill", tone: .idle, category: .account, destination: TornLink.home)
        map["icon69"] = StatusIconDefinition(systemImage: "sparkles", tone: .idle, category: .account, destination: TornLink.home)
        map["icon72"] = StatusIconDefinition(systemImage: "sparkles", tone: .idle, category: .account, destination: TornLink.home)
        map["icon77"] = StatusIconDefinition(systemImage: "star.fill", tone: .idle, category: .account, destination: TornLink.home)

        // Faction & Company membership
        map["icon9"] = StatusIconDefinition(systemImage: "shield.fill", tone: .idle, category: .membership, destination: TornLink.faction)
        for id in 21...26 {
            map["icon\(id)"] = StatusIconDefinition(systemImage: "briefcase.fill", tone: .idle, category: .membership, destination: jobsURL)
        }
        map["icon27"] = StatusIconDefinition(systemImage: "building.2.fill", tone: .idle, category: .membership, destination: TornLink.company)
        map["icon28"] = StatusIconDefinition(systemImage: "building.2.fill", tone: .idle, category: .membership, destination: TornLink.company)
        map["icon73"] = StatusIconDefinition(systemImage: "building.2.fill", tone: .idle, category: .membership, destination: TornLink.company)
        map["icon74"] = StatusIconDefinition(systemImage: "shield.fill", tone: .idle, category: .membership, destination: TornLink.faction)
        map["icon81"] = StatusIconDefinition(systemImage: "shield.fill", tone: .idle, category: .membership, destination: TornLink.faction)
        map["icon83"] = StatusIconDefinition(systemImage: "building.2.fill", tone: .idle, category: .membership, destination: TornLink.company)

        // Health, Status & Cooldowns
        map["icon12"] = StatusIconDefinition(systemImage: "heart.slash.fill", tone: .alert, category: .health, destination: TornLink.hospital)
        map["icon13"] = StatusIconDefinition(systemImage: "clock.fill", tone: .idle, category: .activities, destination: TornLink.home)
        map["icon15"] = StatusIconDefinition(systemImage: "cross.case.fill", tone: .alert, category: .health, destination: TornLink.hospital)
        map["icon16"] = StatusIconDefinition(systemImage: "lock.fill", tone: .alert, category: .health, destination: jailURL)
        map["icon70"] = StatusIconDefinition(systemImage: "lock.fill", tone: .alert, category: .health, destination: TornLink.home)

        // Booster, Medical & Drug cooldowns
        for id in 39...43 {
            map["icon\(id)"] = StatusIconDefinition(systemImage: "bolt.fill", tone: .counting, category: .activities, destination: TornLink.boosterItems)
        }
        for id in 44...48 {
            map["icon\(id)"] = StatusIconDefinition(systemImage: "bandage.fill", tone: .counting, category: .health, destination: TornLink.medicalItems)
        }
        for id in 49...53 {
            map["icon\(id)"] = StatusIconDefinition(systemImage: "pills.fill", tone: .counting, category: .health, destination: TornLink.drugItems)
        }

        // Drug Addiction (icon57-icon61: 1% to 30%+ tiers)
        for id in 57...61 {
            map["icon\(id)"] = StatusIconDefinition(systemImage: "syringe.fill", tone: .alert, category: .health, destination: TornLink.travelAgency)
        }

        // Radiation Poisoning (icon63-icon67)
        for id in 63...67 {
            map["icon\(id)"] = StatusIconDefinition(systemImage: "staroflife.fill", tone: .alert, category: .health, destination: TornLink.items)
        }

        // Books, Education, Racing, Travel & Wars
        map["icon17"] = StatusIconDefinition(systemImage: "flag.checkered", tone: .counting, category: .activities, destination: TornLink.racing)
        map["icon18"] = StatusIconDefinition(systemImage: "flag.checkered", tone: .ready, category: .activities, destination: TornLink.racing)
        map["icon19"] = StatusIconDefinition(systemImage: "graduationcap.fill", tone: .counting, category: .activities, destination: TornLink.education)
        map["icon20"] = StatusIconDefinition(systemImage: "graduationcap.fill", tone: .ready, category: .activities, destination: TornLink.education)
        map["icon68"] = StatusIconDefinition(systemImage: "book.fill", tone: .counting, category: .activities, destination: TornLink.items)
        map["icon71"] = StatusIconDefinition(systemImage: "airplane", tone: .counting, category: .activities, destination: TornLink.travelAgency)
        map["icon75"] = StatusIconDefinition(systemImage: "flame.fill", tone: .alert, category: .activities, destination: TornLink.factionWars)
        map["icon76"] = StatusIconDefinition(systemImage: "shield.lefthalf.filled", tone: .alert, category: .activities, destination: TornLink.factionWars)
        map["icon85"] = StatusIconDefinition(systemImage: "target", tone: .counting, category: .activities, destination: TornLink.factionCrimes)
        map["icon86"] = StatusIconDefinition(systemImage: "trophy.fill", tone: .counting, category: .activities, destination: TornLink.faction)

        // Property & Finance
        map["icon29"] = StatusIconDefinition(systemImage: "banknote.fill", tone: .counting, category: .financial, destination: TornLink.bank)
        map["icon30"] = StatusIconDefinition(systemImage: "banknote.fill", tone: .ready, category: .financial, destination: TornLink.bank)
        map["icon31"] = StatusIconDefinition(systemImage: "exclamationmark.triangle.fill", tone: .alert, category: .financial, destination: loanURL)
        map["icon32"] = StatusIconDefinition(systemImage: "exclamationmark.circle.fill", tone: .alert, category: .financial, destination: loanURL)
        map["icon33"] = StatusIconDefinition(systemImage: "dollarsign.circle.fill", tone: .alert, category: .financial, destination: loanURL)
        map["icon34"] = StatusIconDefinition(systemImage: "hammer.fill", tone: .counting, category: .financial, destination: auctionURL)
        map["icon35"] = StatusIconDefinition(systemImage: "cart.fill", tone: .idle, category: .financial, destination: TornLink.bazaar)
        map["icon36"] = StatusIconDefinition(systemImage: "tag.fill", tone: .idle, category: .financial, destination: TornLink.itemMarket)
        map["icon37"] = StatusIconDefinition(systemImage: "arrow.left.arrow.right", tone: .counting, category: .financial, destination: TornLink.trades)
        map["icon38"] = StatusIconDefinition(systemImage: "chart.line.uptrend.xyaxis", tone: .idle, category: .financial, destination: TornLink.stocks)
        map["icon54"] = StatusIconDefinition(systemImage: "cart.fill", tone: .idle, category: .financial, destination: TornLink.itemMarket)
        map["icon55"] = StatusIconDefinition(systemImage: "hammer.fill", tone: .counting, category: .financial, destination: auctionURL)
        map["icon56"] = StatusIconDefinition(systemImage: "tag.fill", tone: .idle, category: .financial, destination: TornLink.itemMarket)

        // Property upkeep due (icon78-icon80)
        for id in 78...80 {
            map["icon\(id)"] = StatusIconDefinition(systemImage: "house.fill", tone: .alert, category: .financial, destination: TornLink.properties)
        }
        map["icon82"] = StatusIconDefinition(systemImage: "house.fill", tone: .idle, category: .financial, destination: TornLink.properties)

        // Stock dividend ready (icon84)
        map["icon84"] = StatusIconDefinition(systemImage: "chart.line.uptrend.xyaxis", tone: .ready, category: .financial, destination: TornLink.stocks)

        return map
    }()

    /// Looks up the typed definition for a Torn icon key, falling back to a neutral symbol and
    /// Torn home link for any unknown future icon key.
    static func definition(for key: String) -> StatusIconDefinition {
        definitions[key] ?? fallback
    }

    /// Extracts the active drug addiction tier (`icon57`–`icon61`) from Torn's `icons` map,
    /// returning the highest severity tier if multiple addiction keys are ever present.
    static func addictionTier(from icons: [String: String]?) -> AddictionTier? {
        guard let icons, !icons.isEmpty else { return nil }
        for tier in AddictionTier.allCases.reversed() {
            if icons[tier.iconKey] != nil {
                return tier
            }
        }
        return nil
    }

    /// Resolves, filters, and sorts active Torn status icons by urgency
    /// (`.alert` -> `.counting` -> `.ready` -> `.idle`), with deterministic numeric-ID tie-breaking.
    static func resolve(
        icons: [String: String]?,
        hiddenCategories: Set<StatusIconCategory> = []
    ) -> [StatusIconItem] {
        guard let icons, !icons.isEmpty else { return [] }

        return icons
            .compactMap { key, rawDescription -> StatusIconItem? in
                let def = definition(for: key)
                guard !hiddenCategories.contains(def.category) else { return nil }
                let cleaned = rawDescription.sanitizedForDisplay(limit: 240)
                let description = cleaned.isEmpty ? key : cleaned
                return StatusIconItem(
                    id: key,
                    description: description,
                    systemImage: def.systemImage,
                    tone: def.tone,
                    category: def.category,
                    destination: def.destination
                )
            }
            .sorted { lhs, rhs in
                let lhsRank = urgencyRank(for: lhs.tone)
                let rhsRank = urgencyRank(for: rhs.tone)
                if lhsRank != rhsRank { return lhsRank < rhsRank }
                switch (numericSuffix(of: lhs.id), numericSuffix(of: rhs.id)) {
                case let (l?, r?) where l != r:
                    return l < r
                default:
                    return lhs.id < rhs.id
                }
            }
    }

    static func urgencyRank(for tone: Board.Tone) -> Int {
        switch tone {
        case .alert: return 0
        case .counting: return 1
        case .ready: return 2
        case .idle: return 3
        }
    }

    private static func numericSuffix(of key: String) -> Int? {
        guard key.hasPrefix("icon") else { return nil }
        return Int(key.dropFirst(4))
    }
}
