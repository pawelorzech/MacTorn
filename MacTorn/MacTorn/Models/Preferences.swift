import Foundation

/// UserDefaults keys shared across views, stores, and utilities via `PreferencesStore`.
/// A key that only one type touches stays private to that type.
enum StoredPreference {
    static let appearanceMode = "appearanceMode"
    static let reduceTransparency = "reduceTransparency"
    static let preferredBrowser = "preferredBrowser"
    static let boosterCooldownTarget = "boosterCooldownTarget"
    static let liveForeignStocksEnabled = "liveForeignStocksEnabled"
    static let npcLootTimersEnabled = "npcLootTimersEnabled"
    static let travelItemCapacity = "travelItemCapacity"
    static let foreignStockWatchRules = "foreignStockWatchRules"
    static let foreignStockFilterPreferences = "foreignStockFilterPreferences"
    static let menuBarActiveChain = "menuBarActiveChain"
    static let menuBarNextEvent = "menuBarNextEvent"
    static let menuBarStyle = "menuBarStyle"
    static let travelFlightMethod = "travelFlightMethod"
    static let hiddenStatusIconCategories = "hiddenStatusIconCategories"
    static let hiddenNextActionCategories = "hiddenNextActionCategories"
}

/// How much the menu-bar label says when it shows an active chain or the next Next Action event.
enum MenuBarStyle: String, CaseIterable {
    case compact
    case verbose

    var title: String { self == .compact ? "Compact" : "Verbose" }
}

enum AppearanceMode: String, CaseIterable {
    case system = "System"
    case light = "Light"
    case dark = "Dark"
}

/// Which items page the booster cooldown links to: some players reset it with alcohol.
enum BoosterCooldownTarget: String, CaseIterable {
    case boosters
    case alcohol

    var title: String { rawValue.capitalized }
    var itemsURL: URL {
        switch self {
        case .boosters: return TornLink.boosterItems
        case .alcohol: return TornLink.alcoholItems
        }
    }
}

struct TravelNotificationSetting: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let secondsBefore: Int
    var enabled: Bool

    /// The pending-notification id the landing alert is scheduled under.
    var notificationIdentifier: String { "\(id)_alert" }

    var displayName: String {
        if secondsBefore >= 60 {
            return "\(secondsBefore / 60) min before"
        }
        return "\(secondsBefore) sec before"
    }

    /// "2 min", "30 sec": compact label when the surrounding heading already says "before landing".
    var shortDisplayName: String {
        displayName.replacingOccurrences(of: " before", with: "")
    }

    static let defaults: [TravelNotificationSetting] = [
        TravelNotificationSetting(id: "travel_2min", secondsBefore: 120, enabled: false),
        TravelNotificationSetting(id: "travel_1min", secondsBefore: 60, enabled: true),
        TravelNotificationSetting(id: "travel_30sec", secondsBefore: 30, enabled: false),
        TravelNotificationSetting(id: "travel_10sec", secondsBefore: 10, enabled: false)
    ]
}

/// See "Tolerant decoding for persisted preferences" above `WatchedThread`.
extension TravelNotificationSetting {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let shipped = Self.defaults.first { $0.id == id }
        self.id = id
        // `secondsBefore` is what the setting *means*, so a partial row rebuilds as the
        // shipped lead time for its id rather than as zero — which would schedule the
        // "landing soon" alert for the moment of landing.
        secondsBefore = try container.decodeIfPresent(Int.self, forKey: .secondsBefore)
            ?? shipped?.secondsBefore ?? 0
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
            ?? shipped?.enabled ?? false
    }
}

struct NotificationRule: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var barType: BarType
    var threshold: Int  // Percentage 0-100
    var enabled: Bool
    var soundName: String
    
    enum BarType: String, Codable, CaseIterable, Sendable {
        case energy = "Energy"
        case nerve = "Nerve"
        case happy = "Happy"
        case life = "Life"
    }
    
    /// Whether this rule fires when the bar falls to or below `threshold` rather than rising to or above it.
    var isFallingThreshold: Bool {
        id == "life_low"
    }

    static let risingThresholdPresets: [Int] = [80, 90, 95, 100]
    static let fallingThresholdPresets: [Int] = [10, 20, 40, 60]

    /// Quick-pick threshold percentages shown as preset chips in Settings -> Alerts.
    var thresholdPresets: [Int] {
        isFallingThreshold ? Self.fallingThresholdPresets : Self.risingThresholdPresets
    }

    /// The rule's own sound, or nil to use the global alert sound ("default" or an unknown name).
    var soundOverride: NotificationSound? {
        guard let sound = NotificationSound(rawValue: soundName), sound != .default else { return nil }
        return sound
    }

    var displayTitle: String {
        switch id {
        case "energy_full": return "Energy full"
        case "energy_high": return "Energy high"
        case "nerve_full": return "Nerve full"
        case "happy_full": return "Happy full"
        case "life_low": return "Life low"
        default: return barType.rawValue
        }
    }

    static let defaults: [NotificationRule] = [
        NotificationRule(id: "energy_full", barType: .energy, threshold: 100, enabled: true, soundName: "default"),
        NotificationRule(id: "energy_high", barType: .energy, threshold: 80, enabled: false, soundName: "default"),
        NotificationRule(id: "nerve_full", barType: .nerve, threshold: 100, enabled: true, soundName: "default"),
        NotificationRule(id: "happy_full", barType: .happy, threshold: 100, enabled: false, soundName: "default"),
        NotificationRule(id: "life_low", barType: .life, threshold: 20, enabled: false, soundName: "default")
    ]

}

/// See "Tolerant decoding for persisted preferences" above `WatchedThread`.
extension NotificationRule {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // The rule id is the identity, and every rule the app defines has one.
        let id = try container.decode(String.self, forKey: .id)
        // A missing field falls back to the shipped rule with the same id, which is a
        // truer reconstruction of a partial row than a bare zero would be.
        let shipped = Self.defaults.first { $0.id == id }
        self.id = id
        // Decoded through the raw value rather than as `BarType`: `decodeIfPresent` still
        // throws when the key is present but holds a raw value this build does not know,
        // so retiring or renaming a bar in a later release would throw here and take
        // every other rule down with it.
        let rawBarType = try container.decodeIfPresent(String.self, forKey: .barType)
        barType = rawBarType.flatMap(BarType.init(rawValue:)) ?? shipped?.barType ?? .energy
        threshold = try container.decodeIfPresent(Int.self, forKey: .threshold)
            ?? shipped?.threshold ?? 100
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
            ?? shipped?.enabled ?? false
        soundName = try container.decodeIfPresent(String.self, forKey: .soundName)
            ?? shipped?.soundName ?? "default"
    }
}

enum NotificationSound: String, Codable, CaseIterable, Sendable {
    case `default` = "default"
    case ping = "Ping"
    case glass = "Glass"
    case hero = "Hero"
    case pop = "Pop"
    case submarine = "Submarine"
    case none = "None"
    
    var displayName: String {
        switch self {
        case .default: return "Default"
        case .ping: return "Ping"
        case .glass: return "Glass"
        case .hero: return "Hero"
        case .pop: return "Pop"
        case .submarine: return "Submarine"
        case .none: return "None"
        }
    }
}

struct ChainAlertSetting: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let secondsRemaining: Int
    var enabled: Bool

    /// Compact chip label ("180s", "60s", "30s").
    var shortDisplayName: String { "\(secondsRemaining)s" }

    /// Spoken label for VoiceOver ("180 seconds remaining").
    var displayName: String { "\(secondsRemaining) seconds remaining" }

    static let defaults: [ChainAlertSetting] = [
        ChainAlertSetting(id: "chain_180s", secondsRemaining: 180, enabled: false),
        ChainAlertSetting(id: "chain_120s", secondsRemaining: 120, enabled: false),
        ChainAlertSetting(id: "chain_90s", secondsRemaining: 90, enabled: false),
        ChainAlertSetting(id: "chain_60s", secondsRemaining: 60, enabled: true),
        ChainAlertSetting(id: "chain_30s", secondsRemaining: 30, enabled: false)
    ]
}

/// See "Tolerant decoding for persisted preferences" above `WatchedThread`.
extension ChainAlertSetting {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        let shipped = Self.defaults.first { $0.id == id }
        self.id = id
        secondsRemaining = try container.decodeIfPresent(Int.self, forKey: .secondsRemaining)
            ?? shipped?.secondsRemaining ?? 0
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled)
            ?? shipped?.enabled ?? false
    }
}

enum BannerSnoozeDuration: Int, CaseIterable, Codable, Identifiable, Sendable {
    case fiveMinutes = 5
    case tenMinutes = 10
    case fifteenMinutes = 15

    var id: Int { rawValue }
    var minutes: Int { rawValue }
    var timeInterval: TimeInterval { TimeInterval(rawValue * 60) }
    var shortTitle: String { "\(rawValue)m" }
    var displayName: String { "\(rawValue) min" }
    var actionTitle: String { "Snooze \(rawValue) min" }
}

enum QuickMutePreset: String, CaseIterable, Identifiable, Sendable {
    case thirtyMinutes
    case oneHour
    case twoHours
    case untilEightAM

    var id: String { rawValue }

    var menuTitle: String {
        menuTitle(locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent)
    }

    var chipTitle: String {
        chipTitle(locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent)
    }

    var accessibilityLabel: String {
        accessibilityLabel(locale: .autoupdatingCurrent, calendar: .autoupdatingCurrent)
    }

    func menuTitle(locale: Locale, calendar: Calendar = .autoupdatingCurrent) -> String {
        switch self {
        case .thirtyMinutes: return "Mute 30 min"
        case .oneHour: return "Mute 1 hour"
        case .twoHours: return "Mute 2 hours"
        case .untilEightAM:
            return "Mute until \(Self.formattedEightAM(locale: locale, calendar: calendar))"
        }
    }

    func chipTitle(locale: Locale, calendar: Calendar = .autoupdatingCurrent) -> String {
        switch self {
        case .thirtyMinutes: return "30m"
        case .oneHour: return "1h"
        case .twoHours: return "2h"
        case .untilEightAM:
            return "Until \(Self.formattedEightAM(locale: locale, calendar: calendar))"
        }
    }

    func accessibilityLabel(locale: Locale, calendar: Calendar = .autoupdatingCurrent) -> String {
        switch self {
        case .thirtyMinutes: return "Mute alerts for 30 minutes"
        case .oneHour: return "Mute alerts for 1 hour"
        case .twoHours: return "Mute alerts for 2 hours"
        case .untilEightAM:
            return "Mute alerts until \(Self.formattedEightAM(locale: locale, calendar: calendar))"
        }
    }

    private static func formattedEightAM(locale: Locale, calendar: Calendar) -> String {
        let eightAM = AlertSuppressionEvaluator.localDate(
            forMinutesOfDay: 8 * 60,
            on: Date(timeIntervalSinceReferenceDate: 0),
            calendar: calendar
        )
        return AlertSuppressionEvaluator.formattedTime(
            eightAM,
            locale: locale,
            timeZone: calendar.timeZone
        )
    }

    /// Computes the local resume timestamp for this preset relative to `now`.
    func targetDate(from now: Date, calendar: Calendar = .autoupdatingCurrent) -> Date {
        switch self {
        case .thirtyMinutes:
            return now.addingTimeInterval(30 * 60)
        case .oneHour:
            return now.addingTimeInterval(60 * 60)
        case .twoHours:
            return now.addingTimeInterval(2 * 60 * 60)
        case .untilEightAM:
            let components = DateComponents(hour: 8, minute: 0, second: 0)
            if let next = calendar.nextDate(
                after: now,
                matching: components,
                matchingPolicy: .nextTime
            ) {
                return next
            }
            return now.addingTimeInterval(8 * 60 * 60)
        }
    }
}

struct AlertPreferences: Codable, Equatable, Sendable {
    static let minutesPerDay: Int = 24 * 60
    static let defaultQuietHoursStartMinutes: Int = 23 * 60
    static let defaultQuietHoursEndMinutes: Int = 7 * 60

    var masterEnabled: Bool = true
    var mutedUntil: Date? = nil
    var quietHoursEnabled: Bool = false
    var quietHoursStartMinutes: Int = AlertPreferences.defaultQuietHoursStartMinutes
    var quietHoursEndMinutes: Int = AlertPreferences.defaultQuietHoursEndMinutes
    var allowCriticalAlertsDuringQuietHours: Bool = true
    var sound: NotificationSound = .default
    var bannerSnoozeDuration: BannerSnoozeDuration = .fiveMinutes
    var drugReadyEnabled: Bool = true
    var drugReadyLeadSeconds: Int = AlertPreferences.defaultCooldownReleaseLeadSeconds
    var medicalReadyEnabled: Bool = true
    var medicalReadyLeadSeconds: Int = AlertPreferences.defaultCooldownReleaseLeadSeconds
    var boosterReadyEnabled: Bool = true
    var boosterReadyLeadSeconds: Int = AlertPreferences.defaultCooldownReleaseLeadSeconds
    var releasedEnabled: Bool = true
    var releasedLeadSeconds: Int = AlertPreferences.defaultCooldownReleaseLeadSeconds
    var landedEnabled: Bool = true
    var chainExpiringEnabled: Bool = true
    var chainThresholds: [ChainAlertSetting] = ChainAlertSetting.defaults
    var chainSound: NotificationSound? = nil
    var rankedWarAlertsEnabled: Bool = true
    var rankedWarLeadMinutes: [Int] = AlertPreferences.defaultRankedWarLeadMinutes
    var rankedWarStartAlertEnabled: Bool = false
    var rankedWarSound: NotificationSound? = nil
    var ocReadyEnabled: Bool = true
    var ocMissingItemEnabled: Bool = true
    var ocIdleEnabled: Bool = false
    var virusReadyEnabled: Bool = true
    var educationCompleteEnabled: Bool = true
    var raceFinishedEnabled: Bool = true
    var racingIdleEnabled: Bool = false
    var bountyOnMeEnabled: Bool = true
    var cityBankReadyEnabled: Bool = true
    var foreignStockRestockEnabled: Bool = true
    var stakeoutEnabled: Bool = true
    static let refillReminderHourRange: ClosedRange<Int> = 16...23
    static let defaultRefillReminderHourTCT: Int = 22
    static let companyResetLeadOptions: [Int] = [30, 60, 120, 180]
    static let defaultCompanyResetLeadMinutes: Int = 120
    static let companyAddictionThresholdRange: ClosedRange<Int> = 1...30
    static let defaultCompanyAddictionThreshold: Int = 5
    static let companyInactiveDaysThresholdRange: ClosedRange<Int> = 1...14
    static let defaultCompanyInactiveDaysThreshold: Int = 2
    static let companyLowStockDaysThresholdRange: ClosedRange<Int> = 1...7
    static let defaultCompanyLowStockDaysThreshold: Int = 2
    static let propertyRentLeadDayOptions: [Int] = [1, 3, 7]
    static let defaultPropertyRentLeadDays: Int = 3
    static let missionExpiringLeadHourOptions: [Int] = [24, 6, 1]
    static let defaultMissionExpiringLeadHours: [Int] = [24, 6, 1]
    static let rankedWarLeadMinuteOptions: [Int] = [360, 60, 30, 10, 1]
    static let defaultRankedWarLeadMinutes: [Int] = [360, 60, 30, 10]
    static let calendarEventLeadMinutesOptions: [Int] = [0, 15, 60, 1440]
    static let defaultCalendarEventLeadMinutes: Int = 60
    static let cooldownLeadSecondOptions: [Int] = [0, 60, 120, 300, 600]
    static let releaseLeadSecondOptions: [Int] = [0, 30, 60, 120, 300]
    static let defaultCooldownReleaseLeadSeconds: Int = 0

    /// Validated advance lead time in seconds for drug cooldown alerts (`0` = off).
    var effectiveDrugReadyLeadSeconds: Int {
        Self.validatedCooldownLeadSeconds(drugReadyLeadSeconds)
    }

    /// Validated advance lead time in seconds for medical cooldown alerts (`0` = off).
    var effectiveMedicalReadyLeadSeconds: Int {
        Self.validatedCooldownLeadSeconds(medicalReadyLeadSeconds)
    }

    /// Validated advance lead time in seconds for booster cooldown alerts (`0` = off).
    var effectiveBoosterReadyLeadSeconds: Int {
        Self.validatedCooldownLeadSeconds(boosterReadyLeadSeconds)
    }

    /// Validated advance lead time in seconds for hospital/jail release alerts (`0` = off).
    var effectiveReleasedLeadSeconds: Int {
        Self.validatedReleaseLeadSeconds(releasedLeadSeconds)
    }

    /// Whether any cooldown or release alert has a non-zero advance lead time configured.
    var hasAnyCooldownOrReleaseAdvanceAlertEnabled: Bool {
        (drugReadyEnabled && effectiveDrugReadyLeadSeconds > 0)
            || (medicalReadyEnabled && effectiveMedicalReadyLeadSeconds > 0)
            || (boosterReadyEnabled && effectiveBoosterReadyLeadSeconds > 0)
            || (releasedEnabled && effectiveReleasedLeadSeconds > 0)
    }

    func isCooldownAlertEnabled(for kind: CooldownKind) -> Bool {
        switch kind {
        case .drug:    return drugReadyEnabled
        case .medical: return medicalReadyEnabled
        case .booster: return boosterReadyEnabled
        }
    }

    func effectiveCooldownLeadSeconds(for kind: CooldownKind) -> Int {
        switch kind {
        case .drug:    return effectiveDrugReadyLeadSeconds
        case .medical: return effectiveMedicalReadyLeadSeconds
        case .booster: return effectiveBoosterReadyLeadSeconds
        }
    }

    static func validatedCooldownLeadSeconds(_ seconds: Int) -> Int {
        cooldownLeadSecondOptions.contains(seconds) ? seconds : defaultCooldownReleaseLeadSeconds
    }

    static func validatedReleaseLeadSeconds(_ seconds: Int) -> Int {
        releaseLeadSecondOptions.contains(seconds) ? seconds : defaultCooldownReleaseLeadSeconds
    }

    static func leadTimeShortLabel(_ seconds: Int) -> String {
        guard seconds > 0 else { return "Off" }
        if seconds < 60 {
            return "\(seconds)s"
        }
        return "\(seconds / 60)m"
    }

    static func leadTimeSpokenLabel(_ seconds: Int) -> String {
        guard seconds > 0 else { return "Off" }
        if seconds < 60 {
            return "\(seconds) \(seconds == 1 ? "second" : "seconds")"
        }
        let minutes = seconds / 60
        return "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
    }

    var propertyRentExpiringEnabled: Bool = true
    var propertyRentLeadDays: Int = AlertPreferences.defaultPropertyRentLeadDays
    var propertyRentIncludeTenants: Bool = false

    /// Validated property rent warning threshold in days (1, 3, or 7).
    var effectivePropertyRentLeadDays: Int {
        Self.validatedPropertyRentLeadDays(propertyRentLeadDays)
    }

    static func validatedPropertyRentLeadDays(_ days: Int) -> Int {
        propertyRentLeadDayOptions.contains(days) ? days : defaultPropertyRentLeadDays
    }

    var missionExpiringEnabled: Bool = true
    var missionExpiringLeadHours: [Int] = AlertPreferences.defaultMissionExpiringLeadHours
    var missionContractLimitEnabled: Bool = true
    var missionRewardExpiringEnabled: Bool = true

    var calendarEventEnabled: Bool = true
    var calendarEventLeadMinutes: Int = AlertPreferences.defaultCalendarEventLeadMinutes

    /// Validated calendar event alert lead time in minutes (`0` = at start, `15`, `60`, or `1440`).
    var effectiveCalendarEventLeadMinutes: Int {
        Self.validatedCalendarEventLeadMinutes(calendarEventLeadMinutes)
    }

    static func validatedCalendarEventLeadMinutes(_ minutes: Int) -> Int {
        calendarEventLeadMinutesOptions.contains(minutes) ? minutes : defaultCalendarEventLeadMinutes
    }

    static func calendarEventLeadShortLabel(_ minutes: Int) -> String {
        switch minutes {
        case 0: return "At start"
        case 15: return "15m"
        case 60: return "1h"
        case 1440: return "24h"
        default:
            if minutes >= 60 && minutes % 60 == 0 {
                return "\(minutes / 60)h"
            }
            return "\(minutes)m"
        }
    }

    static func calendarEventLeadSpokenLabel(_ minutes: Int) -> String {
        switch minutes {
        case 0: return "at event start"
        case 15: return "15 minutes before"
        case 60: return "1 hour before"
        case 1440: return "24 hours before"
        default: return "\(minutes) minutes before"
        }
    }

    /// Validated mission expiry warning checkpoints in hours, deduplicated and sorted descending.
    var effectiveMissionExpiringLeadHours: [Int] {
        Self.validatedMissionExpiringLeadHours(missionExpiringLeadHours)
    }

    static func validatedMissionExpiringLeadHours(_ hours: [Int]) -> [Int] {
        let allowed = Set(missionExpiringLeadHourOptions)
        return Set(hours.filter { allowed.contains($0) }).sorted(by: >)
    }

    var newMessagesEnabled: Bool = true
    var newEventsEnabled: Bool = true
    var menuBarUnreadBadgeEnabled: Bool = true
    var npcLootLevel4Enabled: Bool = false
    var npcLootLevel5Enabled: Bool = false
    var lootRangersEnabled: Bool = false
    var npcLootLeadMinutes: Int = NPCLootLimits.defaultLeadMinutes

    /// Whether any NPC loot or Loot Rangers advance alert is enabled.
    var hasAnyNPCLootAlertEnabled: Bool {
        npcLootLevel4Enabled || npcLootLevel5Enabled || lootRangersEnabled
    }

    /// Validated lead time in minutes (3, 6, or 10).
    var effectiveNPCLootLeadMinutes: Int {
        NPCLootLimits.validatedLeadMinutes(npcLootLeadMinutes)
    }
    var refillReminderEnabled: Bool = false
    var refillEnergyEnabled: Bool = true
    var refillNerveEnabled: Bool = true
    var refillTokenEnabled: Bool = false
    var refillReminderHourTCT: Int = AlertPreferences.defaultRefillReminderHourTCT
    var companyAddictionAlertEnabled: Bool = false
    var companyAddictionThreshold: Int = AlertPreferences.defaultCompanyAddictionThreshold
    var companyInactiveEmployeesAlertEnabled: Bool = false
    var companyInactiveDaysThreshold: Int = AlertPreferences.defaultCompanyInactiveDaysThreshold
    var companyLowStockAlertEnabled: Bool = false
    var companyLowStockDaysThreshold: Int = AlertPreferences.defaultCompanyLowStockDaysThreshold
    var companyResetLeadMinutes: Int = AlertPreferences.defaultCompanyResetLeadMinutes

    /// Enabled chain thresholds sorted descending (e.g. 180, 120, 60, 30) so higher
    /// stepped warnings are evaluated in chronological countdown order.
    var enabledChainThresholds: [ChainAlertSetting] {
        chainThresholds
            .filter { $0.enabled && $0.secondsRemaining > 0 }
            .sorted { $0.secondsRemaining > $1.secondsRemaining }
    }

    /// The chain-specific sound override, or `nil` to inherit the global alert sound.
    /// `.default` explicitly selects the macOS system notification chime.
    var effectiveChainSound: NotificationSound? {
        chainSound
    }

    /// Validated Ranked War pre-start lead times in minutes, deduplicated and sorted descending.
    var effectiveRankedWarLeadMinutes: [Int] {
        Self.validatedRankedWarLeadMinutes(rankedWarLeadMinutes)
    }

    /// Whether at least one Ranked War pre-start lead time or the kickoff alert is selected.
    var hasAnyRankedWarAlertSelected: Bool {
        !effectiveRankedWarLeadMinutes.isEmpty || rankedWarStartAlertEnabled
    }

    /// The Ranked War sound override, or `nil` to inherit the global alert sound.
    var effectiveRankedWarSound: NotificationSound? {
        rankedWarSound
    }

    static func validatedRankedWarLeadMinutes(_ minutes: [Int]) -> [Int] {
        let allowed = Set(rankedWarLeadMinuteOptions)
        return Set(minutes.filter { allowed.contains($0) }).sorted(by: >)
    }

    static func rankedWarLeadShortLabel(_ minutes: Int) -> String {
        if minutes >= 60, minutes % 60 == 0 {
            return "\(minutes / 60)h"
        }
        return "\(minutes)m"
    }

    static func rankedWarLeadSpokenLabel(_ minutes: Int) -> String {
        if minutes >= 60, minutes % 60 == 0 {
            let hours = minutes / 60
            return "\(hours) \(hours == 1 ? "hour" : "hours")"
        }
        return "\(minutes) \(minutes == 1 ? "minute" : "minutes")"
    }

    var hasSelectedRefillReminders: Bool {
        refillEnergyEnabled || refillNerveEnabled || refillTokenEnabled
    }

    var clampedRefillReminderHourTCT: Int {
        Self.clampRefillReminderHourTCT(refillReminderHourTCT)
    }

    static func clampRefillReminderHourTCT(_ hour: Int) -> Int {
        min(refillReminderHourRange.upperBound, max(refillReminderHourRange.lowerBound, hour))
    }

    static func normalizedMinutesOfDay(_ minutes: Int) -> Int {
        min(minutesPerDay - 1, max(0, minutes))
    }

    var hasAnyCompanyAlertEnabled: Bool {
        companyAddictionAlertEnabled || companyInactiveEmployeesAlertEnabled || companyLowStockAlertEnabled
    }

    var clampedCompanyAddictionThreshold: Int {
        Self.clampCompanyAddictionThreshold(companyAddictionThreshold)
    }

    var clampedCompanyInactiveDaysThreshold: Int {
        Self.clampCompanyInactiveDaysThreshold(companyInactiveDaysThreshold)
    }

    var clampedCompanyLowStockDaysThreshold: Int {
        Self.clampCompanyLowStockDaysThreshold(companyLowStockDaysThreshold)
    }

    var effectiveCompanyResetLeadMinutes: Int {
        Self.validatedCompanyResetLeadMinutes(companyResetLeadMinutes)
    }

    static func clampCompanyAddictionThreshold(_ value: Int) -> Int {
        min(companyAddictionThresholdRange.upperBound, max(companyAddictionThresholdRange.lowerBound, value))
    }

    static func clampCompanyInactiveDaysThreshold(_ value: Int) -> Int {
        min(companyInactiveDaysThresholdRange.upperBound, max(companyInactiveDaysThresholdRange.lowerBound, value))
    }

    static func clampCompanyLowStockDaysThreshold(_ value: Int) -> Int {
        min(companyLowStockDaysThresholdRange.upperBound, max(companyLowStockDaysThresholdRange.lowerBound, value))
    }

    static func validatedCompanyResetLeadMinutes(_ value: Int) -> Int {
        companyResetLeadOptions.contains(value) ? value : defaultCompanyResetLeadMinutes
    }
}

/// See "Tolerant decoding for persisted preferences" above `WatchedThread`.
extension AlertPreferences {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        masterEnabled = try container.decodeIfPresent(Bool.self, forKey: .masterEnabled) ?? true
        mutedUntil = try container.decodeIfPresent(Date.self, forKey: .mutedUntil)
        quietHoursEnabled = try container.decodeIfPresent(Bool.self, forKey: .quietHoursEnabled) ?? false
        let decodedQuietStart = try container.decodeIfPresent(Int.self, forKey: .quietHoursStartMinutes)
            ?? Self.defaultQuietHoursStartMinutes
        quietHoursStartMinutes = Self.normalizedMinutesOfDay(decodedQuietStart)
        let decodedQuietEnd = try container.decodeIfPresent(Int.self, forKey: .quietHoursEndMinutes)
            ?? Self.defaultQuietHoursEndMinutes
        quietHoursEndMinutes = Self.normalizedMinutesOfDay(decodedQuietEnd)
        allowCriticalAlertsDuringQuietHours = try container.decodeIfPresent(
            Bool.self,
            forKey: .allowCriticalAlertsDuringQuietHours
        ) ?? true
        // Decoded through raw String so an unrecognised sound from another build falls back
        // to `.default` instead of throwing and discarding all other alert toggles.
        let rawSound = try container.decodeIfPresent(String.self, forKey: .sound)
        sound = rawSound.flatMap(NotificationSound.init(rawValue:)) ?? .default
        let rawSnoozeMinutes = try container.decodeIfPresent(Int.self, forKey: .bannerSnoozeDuration)
        bannerSnoozeDuration = rawSnoozeMinutes.flatMap(BannerSnoozeDuration.init(rawValue:)) ?? .fiveMinutes
        drugReadyEnabled = try container.decodeIfPresent(Bool.self, forKey: .drugReadyEnabled) ?? true
        let rawDrugReadyLeadSeconds = try container.decodeIfPresent(Int.self, forKey: .drugReadyLeadSeconds)
            ?? Self.defaultCooldownReleaseLeadSeconds
        drugReadyLeadSeconds = Self.validatedCooldownLeadSeconds(rawDrugReadyLeadSeconds)
        medicalReadyEnabled = try container.decodeIfPresent(Bool.self, forKey: .medicalReadyEnabled) ?? true
        let rawMedicalReadyLeadSeconds = try container.decodeIfPresent(Int.self, forKey: .medicalReadyLeadSeconds)
            ?? Self.defaultCooldownReleaseLeadSeconds
        medicalReadyLeadSeconds = Self.validatedCooldownLeadSeconds(rawMedicalReadyLeadSeconds)
        boosterReadyEnabled = try container.decodeIfPresent(Bool.self, forKey: .boosterReadyEnabled) ?? true
        let rawBoosterReadyLeadSeconds = try container.decodeIfPresent(Int.self, forKey: .boosterReadyLeadSeconds)
            ?? Self.defaultCooldownReleaseLeadSeconds
        boosterReadyLeadSeconds = Self.validatedCooldownLeadSeconds(rawBoosterReadyLeadSeconds)
        releasedEnabled = try container.decodeIfPresent(Bool.self, forKey: .releasedEnabled) ?? true
        let rawReleasedLeadSeconds = try container.decodeIfPresent(Int.self, forKey: .releasedLeadSeconds)
            ?? Self.defaultCooldownReleaseLeadSeconds
        releasedLeadSeconds = Self.validatedReleaseLeadSeconds(rawReleasedLeadSeconds)
        landedEnabled = try container.decodeIfPresent(Bool.self, forKey: .landedEnabled) ?? true
        chainExpiringEnabled = try container.decodeIfPresent(Bool.self, forKey: .chainExpiringEnabled) ?? true
        chainThresholds = try container.decodeIfPresent([ChainAlertSetting].self, forKey: .chainThresholds)
            ?? ChainAlertSetting.defaults
        let rawChainSound = try container.decodeIfPresent(String.self, forKey: .chainSound)
        chainSound = rawChainSound.flatMap(NotificationSound.init(rawValue:))
        rankedWarAlertsEnabled = try container.decodeIfPresent(Bool.self, forKey: .rankedWarAlertsEnabled) ?? true
        let rawRankedWarLeadMinutes = try container.decodeIfPresent([Int].self, forKey: .rankedWarLeadMinutes)
            ?? Self.defaultRankedWarLeadMinutes
        rankedWarLeadMinutes = Self.validatedRankedWarLeadMinutes(rawRankedWarLeadMinutes)
        rankedWarStartAlertEnabled = try container.decodeIfPresent(Bool.self, forKey: .rankedWarStartAlertEnabled) ?? false
        let rawRankedWarSound = try container.decodeIfPresent(String.self, forKey: .rankedWarSound)
        rankedWarSound = rawRankedWarSound.flatMap(NotificationSound.init(rawValue:))
        ocReadyEnabled = try container.decodeIfPresent(Bool.self, forKey: .ocReadyEnabled) ?? true
        ocMissingItemEnabled = try container.decodeIfPresent(Bool.self, forKey: .ocMissingItemEnabled) ?? true
        ocIdleEnabled = try container.decodeIfPresent(Bool.self, forKey: .ocIdleEnabled) ?? false
        virusReadyEnabled = try container.decodeIfPresent(Bool.self, forKey: .virusReadyEnabled) ?? true
        educationCompleteEnabled = try container.decodeIfPresent(Bool.self, forKey: .educationCompleteEnabled) ?? true
        raceFinishedEnabled = try container.decodeIfPresent(Bool.self, forKey: .raceFinishedEnabled) ?? true
        racingIdleEnabled = try container.decodeIfPresent(Bool.self, forKey: .racingIdleEnabled) ?? false
        bountyOnMeEnabled = try container.decodeIfPresent(Bool.self, forKey: .bountyOnMeEnabled) ?? true
        cityBankReadyEnabled = try container.decodeIfPresent(Bool.self, forKey: .cityBankReadyEnabled) ?? true
        foreignStockRestockEnabled = try container.decodeIfPresent(Bool.self, forKey: .foreignStockRestockEnabled) ?? true
        stakeoutEnabled = try container.decodeIfPresent(Bool.self, forKey: .stakeoutEnabled) ?? true
        newMessagesEnabled = try container.decodeIfPresent(Bool.self, forKey: .newMessagesEnabled) ?? true
        newEventsEnabled = try container.decodeIfPresent(Bool.self, forKey: .newEventsEnabled) ?? true
        menuBarUnreadBadgeEnabled = try container.decodeIfPresent(Bool.self, forKey: .menuBarUnreadBadgeEnabled) ?? true
        npcLootLevel4Enabled = try container.decodeIfPresent(Bool.self, forKey: .npcLootLevel4Enabled) ?? false
        npcLootLevel5Enabled = try container.decodeIfPresent(Bool.self, forKey: .npcLootLevel5Enabled) ?? false
        lootRangersEnabled = try container.decodeIfPresent(Bool.self, forKey: .lootRangersEnabled) ?? false
        let rawLeadMinutes = try container.decodeIfPresent(Int.self, forKey: .npcLootLeadMinutes)
            ?? NPCLootLimits.defaultLeadMinutes
        npcLootLeadMinutes = NPCLootLimits.validatedLeadMinutes(rawLeadMinutes)
        refillReminderEnabled = try container.decodeIfPresent(Bool.self, forKey: .refillReminderEnabled) ?? false
        refillEnergyEnabled = try container.decodeIfPresent(Bool.self, forKey: .refillEnergyEnabled) ?? true
        refillNerveEnabled = try container.decodeIfPresent(Bool.self, forKey: .refillNerveEnabled) ?? true
        refillTokenEnabled = try container.decodeIfPresent(Bool.self, forKey: .refillTokenEnabled) ?? false
        let decodedRefillHour = try container.decodeIfPresent(Int.self, forKey: .refillReminderHourTCT)
            ?? Self.defaultRefillReminderHourTCT
        refillReminderHourTCT = Self.clampRefillReminderHourTCT(decodedRefillHour)
        companyAddictionAlertEnabled = try container.decodeIfPresent(Bool.self, forKey: .companyAddictionAlertEnabled) ?? false
        let decodedAddictionThreshold = try container.decodeIfPresent(Int.self, forKey: .companyAddictionThreshold)
            ?? Self.defaultCompanyAddictionThreshold
        companyAddictionThreshold = Self.clampCompanyAddictionThreshold(decodedAddictionThreshold)
        companyInactiveEmployeesAlertEnabled = try container.decodeIfPresent(Bool.self, forKey: .companyInactiveEmployeesAlertEnabled) ?? false
        let decodedInactiveDays = try container.decodeIfPresent(Int.self, forKey: .companyInactiveDaysThreshold)
            ?? Self.defaultCompanyInactiveDaysThreshold
        companyInactiveDaysThreshold = Self.clampCompanyInactiveDaysThreshold(decodedInactiveDays)
        companyLowStockAlertEnabled = try container.decodeIfPresent(Bool.self, forKey: .companyLowStockAlertEnabled) ?? false
        let decodedLowStockDays = try container.decodeIfPresent(Int.self, forKey: .companyLowStockDaysThreshold)
            ?? Self.defaultCompanyLowStockDaysThreshold
        companyLowStockDaysThreshold = Self.clampCompanyLowStockDaysThreshold(decodedLowStockDays)
        let decodedCompanyLead = try container.decodeIfPresent(Int.self, forKey: .companyResetLeadMinutes)
            ?? Self.defaultCompanyResetLeadMinutes
        companyResetLeadMinutes = Self.validatedCompanyResetLeadMinutes(decodedCompanyLead)
        propertyRentExpiringEnabled = try container.decodeIfPresent(Bool.self, forKey: .propertyRentExpiringEnabled) ?? true
        let rawPropertyRentLeadDays = try container.decodeIfPresent(Int.self, forKey: .propertyRentLeadDays)
            ?? Self.defaultPropertyRentLeadDays
        propertyRentLeadDays = Self.validatedPropertyRentLeadDays(rawPropertyRentLeadDays)
        propertyRentIncludeTenants = try container.decodeIfPresent(Bool.self, forKey: .propertyRentIncludeTenants) ?? false
        missionExpiringEnabled = try container.decodeIfPresent(Bool.self, forKey: .missionExpiringEnabled) ?? true
        let rawMissionExpiringLeadHours = try container.decodeIfPresent([Int].self, forKey: .missionExpiringLeadHours)
            ?? Self.defaultMissionExpiringLeadHours
        missionExpiringLeadHours = Self.validatedMissionExpiringLeadHours(rawMissionExpiringLeadHours)
        missionContractLimitEnabled = try container.decodeIfPresent(Bool.self, forKey: .missionContractLimitEnabled) ?? true
        missionRewardExpiringEnabled = try container.decodeIfPresent(Bool.self, forKey: .missionRewardExpiringEnabled) ?? true
        calendarEventEnabled = try container.decodeIfPresent(Bool.self, forKey: .calendarEventEnabled) ?? true
        let rawCalendarEventLeadMinutes = try container.decodeIfPresent(Int.self, forKey: .calendarEventLeadMinutes)
            ?? Self.defaultCalendarEventLeadMinutes
        calendarEventLeadMinutes = Self.validatedCalendarEventLeadMinutes(rawCalendarEventLeadMinutes)
    }
}

struct AppFeedbackState: Codable, Sendable {
    var firstLaunchDate: Date
    var hasResponded: Bool
    var dismissCount: Int
    var lastDismissedDate: Date?
}

struct WatchedThread: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    var title: String
    var notificationsEnabled: Bool
    var lastKnownPostCount: Int
    var lastChecked: Date?
    var error: String?
    var isFactionThread: Bool

    init(id: Int, title: String, notificationsEnabled: Bool = true, lastKnownPostCount: Int = 0, lastChecked: Date? = nil, error: String? = nil, isFactionThread: Bool = false) {
        self.id = id
        self.title = title
        self.notificationsEnabled = notificationsEnabled
        self.lastKnownPostCount = lastKnownPostCount
        self.lastChecked = lastChecked
        self.error = error
        self.isFactionThread = isFactionThread
    }

}

// MARK: - Tolerant decoding for persisted preferences
//
// Swift's synthesized `init(from:)` throws on a missing key instead of falling back to a default,
// so adding a field to a persisted type would make every existing user's stored blob fail to
// decode. These types therefore decode field by field in extensions, which also keeps the
// synthesized memberwise initialiser (an explicit `init` in the struct body would suppress it).
// `encode(to:)` stays synthesized.

extension WatchedThread {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // The thread id is the identity. A row without one is not a watched thread.
        id = try container.decode(Int.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? "Unknown"
        notificationsEnabled =
            try container.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? true
        // Zero is the honest answer for a row that never stored a count: `apply`'s `previousCount > 0`
        // guard then re-baselines silently on the next poll, costing one missed alert, never a false one.
        lastKnownPostCount =
            try container.decodeIfPresent(Int.self, forKey: .lastKnownPostCount) ?? 0
        lastChecked = try container.decodeIfPresent(Date.self, forKey: .lastChecked)
        error = try container.decodeIfPresent(String.self, forKey: .error)
        isFactionThread =
            try container.decodeIfPresent(Bool.self, forKey: .isFactionThread) ?? false
    }
}

struct ForumWatchConfig: Codable, Equatable, Sendable {
    /// The forum poll cadences Settings offers, in seconds.
    static let pollingIntervals = [120, 180, 300]
    static let defaultPollingInterval = 180

    var factionForumAutoMonitor: Bool
    var factionForumCategoryId: Int?
    var pollingIntervalSeconds: Int
    /// Thread ids already seen in the watched category, most recently seen first.
    ///
    /// Ordered and cumulative, not a snapshot of the last page. The listing is capped at one page of
    /// rows, so replacing this with each page would forget threads that scrolled off, and the next
    /// reply that bumped one back to the top would be announced as new.
    var seenFactionThreadIds: [Int]
    /// The category `seenFactionThreadIds` was gathered from.
    ///
    /// Without it, a listing in flight when the user edits the Category ID would write the old
    /// category's ids under the new category's id and announce a page of months-old threads.
    var seededCategoryId: Int?
    /// Whether the category has been read at least once.
    ///
    /// Separate from the id list because an empty list is ambiguous: "never looked" and "looked, and the
    /// category was empty" differ, and conflating them would swallow the first thread posted to a quiet
    /// category.
    var hasSeededFactionThreads: Bool

    /// Ceiling on remembered ids. A category holds far fewer threads in practice; the cap only keeps the
    /// preference from growing forever, and evicts the least recently seen first because those are the
    /// least likely to be bumped back to the top.
    static let maximumSeenThreadIds = 500

    init(factionForumAutoMonitor: Bool = false,
         factionForumCategoryId: Int? = nil,
         pollingIntervalSeconds: Int = ForumWatchConfig.defaultPollingInterval,
         seenFactionThreadIds: [Int] = [],
         seededCategoryId: Int? = nil,
         hasSeededFactionThreads: Bool = false) {
        self.factionForumAutoMonitor = factionForumAutoMonitor
        self.factionForumCategoryId = factionForumCategoryId
        self.pollingIntervalSeconds = pollingIntervalSeconds
        self.seenFactionThreadIds = seenFactionThreadIds
        self.seededCategoryId = seededCategoryId
        self.hasSeededFactionThreads = hasSeededFactionThreads
    }

    private enum CodingKeys: String, CodingKey {
        case factionForumAutoMonitor, factionForumCategoryId, pollingIntervalSeconds
        case seenFactionThreadIds, seededCategoryId, hasSeededFactionThreads
        /// Written by 1.12.0/1.12.1. Read for migration, never written again.
        case knownFactionThreadIds
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(factionForumAutoMonitor, forKey: .factionForumAutoMonitor)
        try container.encodeIfPresent(factionForumCategoryId, forKey: .factionForumCategoryId)
        try container.encode(pollingIntervalSeconds, forKey: .pollingIntervalSeconds)
        try container.encode(seenFactionThreadIds, forKey: .seenFactionThreadIds)
        try container.encodeIfPresent(seededCategoryId, forKey: .seededCategoryId)
        try container.encode(hasSeededFactionThreads, forKey: .hasSeededFactionThreads)
    }

    /// Forgets the watched category. Used when the user turns the watch off or points it
    /// somewhere else — remembered ids from one category say nothing about another.
    mutating func forgetSeenThreads() {
        seenFactionThreadIds = []
        seededCategoryId = nil
        hasSeededFactionThreads = false
    }

    /// Decoded field by field so a config written by an older build, which has no
    /// `hasSeededFactionThreads` key, still loads instead of resetting every forum preference.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        factionForumAutoMonitor =
            try container.decodeIfPresent(Bool.self, forKey: .factionForumAutoMonitor) ?? false
        factionForumCategoryId =
            try container.decodeIfPresent(Int.self, forKey: .factionForumCategoryId)
        pollingIntervalSeconds =
            try container.decodeIfPresent(Int.self, forKey: .pollingIntervalSeconds) ?? Self.defaultPollingInterval

        // `knownFactionThreadIds` was an unordered Set written by 1.12.0 and 1.12.1. Decoding it keeps
        // those installs from re-announcing their whole category; order is unrecoverable from a Set, but
        // the ids are all equally "already seen" and the next listing re-establishes it.
        if let ordered = try container.decodeIfPresent([Int].self, forKey: .seenFactionThreadIds) {
            seenFactionThreadIds = ordered
        } else {
            seenFactionThreadIds =
                Array(try container.decodeIfPresent(Set<Int>.self, forKey: .knownFactionThreadIds) ?? [])
        }
        // An older config that already has ids was plainly seeded by an older build.
        let seeded = try container.decodeIfPresent(Bool.self, forKey: .hasSeededFactionThreads)
            ?? !seenFactionThreadIds.isEmpty
        hasSeededFactionThreads = seeded
        // Derived from the flag, not from list emptiness: a 1.12.1 install that seeded an empty category
        // has `hasSeededFactionThreads: true` with no ids, and inferring from the list would re-seed it
        // silently and swallow the first thread posted to that quiet category.
        seededCategoryId =
            try container.decodeIfPresent(Int.self, forKey: .seededCategoryId)
            ?? (seeded ? factionForumCategoryId : nil)
    }
}

struct QuickLinkPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let url: String
}

enum QuickLinkValidationError: Error, Equatable, LocalizedError {
    case emptyName
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .emptyName:
            return "Enter a label for this link."
        case .invalidURL:
            return "Enter a valid http:// or https:// URL, or a Torn page path like racing.php."
        }
    }
}

/// The Torn quick links on the Status tab. Stored under `customShortcuts` so existing users
/// keep any customized list across upgrades; everyone else gets `KeyboardShortcut.defaults`.
enum QuickLinks {
    static let storageKey = "customShortcuts"
    static let triHubURL = URL(string: "https://hub.tri.ovh")!

    static let presets: [QuickLinkPreset] = [
        QuickLinkPreset(id: "racing", name: "Racing", url: TornLink.racing.absoluteString),
        QuickLinkPreset(id: "company", name: "Company", url: TornLink.company.absoluteString),
        QuickLinkPreset(id: "bazaar", name: "Bazaar", url: TornLink.bazaar.absoluteString),
        QuickLinkPreset(id: "bank", name: "Bank", url: TornLink.bank.absoluteString),
        QuickLinkPreset(id: "stocks", name: "Stock Market", url: TornLink.stocks.absoluteString),
        QuickLinkPreset(id: "item_market", name: "Item Market", url: TornLink.itemMarket.absoluteString),
        QuickLinkPreset(id: "faction_armoury", name: "Faction Armory", url: TornLink.factionArmoury.absoluteString),
        QuickLinkPreset(id: "properties", name: "Properties", url: TornLink.properties.absoluteString),
        QuickLinkPreset(id: "education", name: "Education", url: TornLink.education.absoluteString),
        QuickLinkPreset(id: "casino", name: "Casino", url: TornLink.casino.absoluteString),
        QuickLinkPreset(id: "tri_hub", name: "TRI Hub", url: triHubURL.absoluteString),
    ]

    static func load(from defaults: UserDefaults = .standard) -> [KeyboardShortcut] {
        guard let data = defaults.data(forKey: storageKey),
              let saved = try? JSONDecoder().decode([KeyboardShortcut].self, from: data) else {
            return KeyboardShortcut.defaults
        }
        return saved
    }

    static func save(_ shortcuts: [KeyboardShortcut], to defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(shortcuts) else { return }
        defaults.set(data, forKey: storageKey)
    }

    static func reset(in defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }

    /// Normalizes a full web URL or a bare Torn page path (such as `racing.php`) and validates
    /// that the result passes `BrowserManager.isWebURL`.
    static func normalizedURL(from rawInput: String) -> Result<URL, QuickLinkValidationError> {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              !trimmed.hasPrefix("//") else {
            return .failure(.invalidURL)
        }

        let candidateString: String
        if hasSchemePrefix(trimmed) {
            candidateString = trimmed
        } else {
            let relativePath = trimmed.drop(while: { $0 == "/" })
            candidateString = "https://www.torn.com/\(relativePath)"
        }

        guard let url = URL(string: candidateString), BrowserManager.isWebURL(url) else {
            return .failure(.invalidURL)
        }
        return .success(url)
    }

    /// Canonical comparison key for matching two quick link URLs (e.g. preset deduplication).
    /// Normalizes via `normalizedURL(from:)`, lowercases scheme and host, and strips a bare
    /// trailing slash on root URLs so `https://hub.tri.ovh` and `https://hub.tri.ovh/` match.
    static func canonicalURLKey(for rawInput: String) -> String? {
        guard case .success(let url) = normalizedURL(from: rawInput) else {
            return nil
        }
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            return url.absoluteString
        }
        components.scheme = components.scheme?.lowercased()
        components.host = components.host?.lowercased()
        if components.path == "/" && components.query == nil && components.fragment == nil {
            components.path = ""
        }
        return components.string ?? url.absoluteString
    }

    /// Returns whether `preset` already exists in `shortcuts` by normalized URL.
    static func containsPreset(_ preset: QuickLinkPreset, in shortcuts: [KeyboardShortcut]) -> Bool {
        guard let presetKey = canonicalURLKey(for: preset.url) else { return false }
        return shortcuts.contains { canonicalURLKey(for: $0.url) == presetKey }
    }

    /// Validation error for Quick Links forms (Add Custom Link and inline edit).
    /// Defers URL and empty-label errors until the user attempts to submit or finishes
    /// editing the URL field, and clears immediately once edited into a valid state.
    static func customFormValidationError(
        name: String,
        url: String,
        attemptedSubmit: Bool,
        hasFinishedEditingURL: Bool
    ) -> QuickLinkValidationError? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)

        if attemptedSubmit {
            if trimmedName.isEmpty {
                return .emptyName
            }
            if case .failure(let error) = normalizedURL(from: url) {
                return error
            }
            return nil
        }

        if hasFinishedEditingURL {
            if !trimmedURL.isEmpty {
                if case .failure(let error) = normalizedURL(from: url) {
                    return error
                }
                return nil
            }
            if !trimmedName.isEmpty {
                return .invalidURL
            }
        }

        return nil
    }

    /// Compact display string for the Quick Links editor subtitle.
    static func displayURL(for urlString: String) -> String {
        let tornPrefix = "https://www.torn.com/"
        if urlString == tornPrefix || urlString == "https://www.torn.com" {
            return "torn.com"
        }
        if urlString.hasPrefix(tornPrefix) {
            return String(urlString.dropFirst(tornPrefix.count))
        }
        if urlString.hasPrefix("https://") {
            let stripped = String(urlString.dropFirst("https://".count))
            return stripped.hasSuffix("/") ? String(stripped.dropLast()) : stripped
        }
        if urlString.hasPrefix("http://") {
            let stripped = String(urlString.dropFirst("http://".count))
            return stripped.hasSuffix("/") ? String(stripped.dropLast()) : stripped
        }
        return urlString
    }

    private static func hasSchemePrefix(_ value: String) -> Bool {
        guard let colonIndex = value.firstIndex(of: ":") else { return false }
        let prefix = value[..<colonIndex]
        if prefix.isEmpty { return true }
        if prefix.contains("/") || prefix.contains("?") || prefix.contains("#") {
            return false
        }
        return true
    }
}

struct KeyboardShortcut: Identifiable, Codable, Equatable, Sendable {
    let id: String
    var name: String
    var url: String
    var keyEquivalent: String
    var modifiers: [String]
    
    static let defaults: [KeyboardShortcut] = [
        KeyboardShortcut(id: "home", name: "Home", url: TornLink.home.absoluteString, keyEquivalent: "h", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "items", name: "Items", url: TornLink.items.absoluteString, keyEquivalent: "i", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "gym", name: "Gym", url: TornLink.gym.absoluteString, keyEquivalent: "g", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "crimes", name: "Crimes", url: TornLink.crimes.absoluteString, keyEquivalent: "c", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "mission", name: "Missions", url: TornLink.missions.absoluteString, keyEquivalent: "m", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "travel", name: "Travel", url: TornLink.travelAgency.absoluteString, keyEquivalent: "t", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "hospital", name: "Hospital", url: TornLink.hospital.absoluteString, keyEquivalent: "o", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "faction", name: "Faction", url: TornLink.page("factions.php").absoluteString, keyEquivalent: "f", modifiers: ["command", "shift"]),
        KeyboardShortcut(id: "tri_hub", name: "TRI Hub", url: QuickLinks.triHubURL.absoluteString, keyEquivalent: "", modifiers: [])
    ]
}

/// See "Tolerant decoding for persisted preferences" above `WatchedThread`.
///
/// These are hand-authored names, URLs and hotkeys with no other copy anywhere, so a decode
/// failure must not be allowed to discard them.
extension KeyboardShortcut {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let id = try container.decode(String.self, forKey: .id)
        // A shortcut the user created themselves has no shipped counterpart, so the
        // fallbacks below degrade rather than invent: an unnamed row shows its id, and a
        // row with no URL simply does not open anything.
        let shipped = Self.defaults.first { $0.id == id }
        self.id = id
        name = try container.decodeIfPresent(String.self, forKey: .name)
            ?? shipped?.name ?? id
        url = try container.decodeIfPresent(String.self, forKey: .url)
            ?? shipped?.url ?? ""
        keyEquivalent = try container.decodeIfPresent(String.self, forKey: .keyEquivalent)
            ?? shipped?.keyEquivalent ?? ""
        modifiers = try container.decodeIfPresent([String].self, forKey: .modifiers)
            ?? shipped?.modifiers ?? []
    }
}

/// Recurring foreign stock filter and sort preferences persisted across tab switches and launches.
/// Transient query fields (`search` and session-scoped `selectedCountry`) are deliberately excluded.
struct ForeignStockFilterPreferences: Codable, Equatable, Sendable {
    var itemType: ForeignStockItemType = .all
    var inStockOnly: Bool = false
    var watchedOnly: Bool = false
    var fitsTimerWindow: Bool = false
    var sort: ForeignStockSort = .profitPerHour
}

/// See "Tolerant decoding for persisted preferences" above `WatchedThread`.
extension ForeignStockFilterPreferences {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let rawItemType = try? container.decodeIfPresent(String.self, forKey: .itemType),
           let decodedItemType = ForeignStockItemType(rawValue: rawItemType) {
            itemType = decodedItemType
        } else {
            itemType = .all
        }
        inStockOnly = (try? container.decodeIfPresent(Bool.self, forKey: .inStockOnly)) ?? false
        watchedOnly = (try? container.decodeIfPresent(Bool.self, forKey: .watchedOnly)) ?? false
        fitsTimerWindow = (try? container.decodeIfPresent(Bool.self, forKey: .fitsTimerWindow)) ?? false
        if let rawSort = try? container.decodeIfPresent(String.self, forKey: .sort),
           let decodedSort = ForeignStockSort(rawValue: rawSort) {
            sort = decodedSort
        } else {
            sort = .profitPerHour
        }
    }
}
