import Foundation
import UserNotifications

/// Logical grouping of `NotificationType` cases used to organize macOS banner actions.
enum NotificationCategoryGroup: String, CaseIterable, Sendable {
    case stakeout
    case combat
    case cooldown
    case travel
    case market
    case inbox
    case general
}

/// Stable action identifiers registered on every `UNNotificationCategory`.
enum NotificationActionIdentifier {
    static let primary = "com.mactorn.action.primary"
    static let secondary = "com.mactorn.action.secondary"
    static let openPanel = "com.mactorn.action.openPanel"
    static let snooze = "com.mactorn.action.snooze"
}

/// Keys stored in `UNNotificationContent.userInfo` for banner action routing.
enum NotificationUserInfoKey {
    static let customURL = "customURL"
    static let secondaryURL = "secondaryURL"
    static let panelURL = "panelURL"
    /// Set on banners whose sound setting is not "None". Named sounds play through
    /// `NSSound` and leave `content.sound` nil, which a snoozed reminder cannot replay.
    static let audible = "audible"
    /// Scheduled fire timestamp (`TimeInterval` since 1970) recorded on snooze requests
    /// so pending snoozes can be reconciled against mute and quiet-hours windows.
    static let snoozeFireDate = "snoozeFireDate"
}

/// Data needed to schedule a one-shot snooze reminder without mutating deduplication latches.
struct NotificationSnoozePayload: Equatable {
    let requestIdentifier: String
    let title: String
    let body: String
    let categoryIdentifier: String
    let userInfo: [AnyHashable: Any]

    static func == (lhs: NotificationSnoozePayload, rhs: NotificationSnoozePayload) -> Bool {
        lhs.requestIdentifier == rhs.requestIdentifier
            && lhs.title == rhs.title
            && lhs.body == rhs.body
            && lhs.categoryIdentifier == rhs.categoryIdentifier
            && NSDictionary(dictionary: lhs.userInfo).isEqual(to: rhs.userInfo)
    }
}

/// Pure routing decision produced when a user interacts with a macOS notification banner.
enum NotificationActionRoute: Equatable {
    case openBrowser(URL)
    case openPanel(URL)
    case snooze(NotificationSnoozePayload)
    case ignore
}

extension NotificationType {
    /// Category group this notification belongs to.
    var categoryGroup: NotificationCategoryGroup {
        switch self {
        case .stakeout:
            return .stakeout
        case .chainExpiring, .rankedWarStarting, .rankedWarStarted, .bountyOnMe, .released, .life, .npcLoot, .lootRangers:
            return .combat
        case .drugReady, .medicalReady, .boosterReady,
             .energy, .nerve, .happy,
             .virusReady, .educationComplete,
             .raceFinished, .racingIdle, .refillReminder:
            return .cooldown
        case .landed, .travelApproaching, .foreignStockRestock:
            return .travel
        case .priceAlert, .stockBonus, .stockPriceAlert, .tradeChanged, .cityBankReady:
            return .market
        case .newMessage, .newEvent, .forumNewPosts, .factionNewThread:
            return .inbox
        case .ocReady, .ocMissingItem, .ocIdle, .ocOpportunity, .propertyRentExpiring,
             .companyAddiction, .companyInactiveEmployees, .companyLowStock,
             .missionExpiring, .missionContractLimit, .missionRewardExpiring:
            return .general
        }
    }

    /// MacTorn panel tab opened by the banner's panel action.
    var panelTab: AppTab {
        switch self {
        case .priceAlert:
            return .watchlist
        case .stakeout, .bountyOnMe, .npcLoot, .lootRangers:
            return .attacks
        case .chainExpiring, .rankedWarStarting, .rankedWarStarted, .ocReady, .ocMissingItem, .ocIdle, .ocOpportunity:
            return .faction
        case .landed, .travelApproaching, .foreignStockRestock:
            return .travel
        case .stockBonus, .stockPriceAlert:
            return .stocks
        case .tradeChanged, .cityBankReady:
            return .money
        case .propertyRentExpiring:
            return .properties
        case .forumNewPosts, .factionNewThread:
            return .forums
        case .companyAddiction, .companyInactiveEmployees, .companyLowStock:
            return .company
        case .drugReady, .medicalReady, .boosterReady,
             .released, .energy, .nerve, .happy, .life,
             .virusReady, .educationComplete,
             .newMessage, .newEvent,
             .raceFinished, .racingIdle, .refillReminder,
             .missionExpiring, .missionContractLimit, .missionRewardExpiring:
            return .status
        }
    }

    /// Deep link opening `panelTab` in MacTorn via `MacTornApp.onOpenURL`.
    var panelURL: URL {
        NotificationActionRouter.panelURL(for: panelTab)
    }

    /// Title of the primary Torn action shown in the banner's Options menu.
    var primaryActionTitle: String {
        switch categoryGroup {
        case .stakeout:
            return "Attack in Torn"
        case .combat, .cooldown, .travel, .market, .inbox, .general:
            return "Open in Torn"
        }
    }

    /// Title of the MacTorn panel action shown in the banner's Options menu.
    var panelActionTitle: String {
        "Open \(panelTab.rawValue)"
    }
}

/// Pure builder for per-category `UNNotificationCategory` sets, banner action routing,
/// and one-shot snooze requests. Kept side-effect-free so unit tests verify every path
/// without touching `UNUserNotificationCenter`.
enum NotificationActionRouter {
    static let fallbackPanelURL = URL(string: "mactorn://status")!
    private static let snoozePrefix = "snooze."

    static func panelURL(for tab: AppTab) -> URL {
        URL(string: "mactorn://\(tab.rawValue.lowercased())") ?? fallbackPanelURL
    }

    /// Builds `UNNotificationCategory` entries covering every `NotificationType` case.
    static func categories(
        snoozeDuration: BannerSnoozeDuration = .fiveMinutes
    ) -> Set<UNNotificationCategory> {
        Set(NotificationType.allCases.map { type in
            let primaryAction = UNNotificationAction(
                identifier: NotificationActionIdentifier.primary,
                title: type.primaryActionTitle,
                options: []
            )
            let panelAction = UNNotificationAction(
                identifier: NotificationActionIdentifier.openPanel,
                title: type.panelActionTitle,
                options: [.foreground]
            )
            let snoozeAction = UNNotificationAction(
                identifier: NotificationActionIdentifier.snooze,
                title: snoozeDuration.actionTitle,
                options: []
            )
            return UNNotificationCategory(
                identifier: type.rawValue,
                actions: [primaryAction, panelAction, snoozeAction],
                intentIdentifiers: [],
                options: []
            )
        })
    }

    /// `setNotificationCategories` replaces the whole set, so categories that are not
    /// ours are carried over.
    static func merging(
        _ own: Set<UNNotificationCategory>,
        into existing: Set<UNNotificationCategory>
    ) -> Set<UNNotificationCategory> {
        let ownIdentifiers = Set(own.map(\.identifier))
        return own.union(existing.filter { !ownIdentifiers.contains($0.identifier) })
    }

    /// Routes a `UNNotificationResponse` payload to a concrete action.
    static func route(
        actionIdentifier: String,
        categoryIdentifier: String,
        requestIdentifier: String,
        title: String,
        body: String,
        userInfo: [AnyHashable: Any]
    ) -> NotificationActionRoute {
        let type = NotificationType(rawValue: categoryIdentifier)

        switch actionIdentifier {
        case UNNotificationDefaultActionIdentifier, NotificationActionIdentifier.primary:
            if let url = validWebURL(from: userInfo[NotificationUserInfoKey.customURL]) ?? type?.url {
                return .openBrowser(url)
            }
            return .ignore

        case NotificationActionIdentifier.secondary:
            if let url = validWebURL(from: userInfo[NotificationUserInfoKey.secondaryURL])
                ?? validWebURL(from: userInfo[NotificationUserInfoKey.customURL])
                ?? type?.url {
                return .openBrowser(url)
            }
            return .ignore

        case NotificationActionIdentifier.openPanel:
            let panelURL = validPanelURL(from: userInfo[NotificationUserInfoKey.panelURL])
                ?? type?.panelURL
                ?? fallbackPanelURL
            return .openPanel(panelURL)

        case NotificationActionIdentifier.snooze:
            let payload = NotificationSnoozePayload(
                requestIdentifier: snoozeIdentifier(for: requestIdentifier),
                title: title,
                body: body,
                categoryIdentifier: categoryIdentifier,
                userInfo: userInfo
            )
            return .snooze(payload)

        case UNNotificationDismissActionIdentifier:
            return .ignore

        default:
            return .ignore
        }
    }

    static func isSnoozeIdentifier(_ identifier: String) -> Bool {
        identifier.hasPrefix(snoozePrefix)
    }

    /// Deterministic snooze request identifier that replaces any prior pending snooze
    /// for the same notification instead of stacking duplicates.
    static func snoozeIdentifier(for originalIdentifier: String) -> String {
        let trimmed = originalIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return "\(snoozePrefix)default"
        }
        return trimmed.hasPrefix(snoozePrefix) ? trimmed : "\(snoozePrefix)\(trimmed)"
    }

    /// Builds a one-shot `UNTimeIntervalNotificationTrigger` request preserving the original
    /// banner's title, body, category, and `userInfo`, and stamps the expected fire date for
    /// later suppression reconciliation.
    static func makeSnoozeRequest(
        from payload: NotificationSnoozePayload,
        duration: BannerSnoozeDuration,
        sound: UNNotificationSound?,
        now: Date = Date()
    ) -> UNNotificationRequest {
        let interval = max(1, duration.timeInterval)
        let fireDate = now.addingTimeInterval(interval)
        let content = UNMutableNotificationContent()
        content.title = payload.title
        content.body = payload.body
        content.categoryIdentifier = payload.categoryIdentifier
        var userInfo = payload.userInfo
        userInfo[NotificationUserInfoKey.snoozeFireDate] = fireDate.timeIntervalSince1970
        content.userInfo = userInfo
        let audible = payload.userInfo[NotificationUserInfoKey.audible] as? Bool == true
        content.sound = sound ?? (audible ? .default : nil)

        let trigger = UNTimeIntervalNotificationTrigger(
            timeInterval: interval,
            repeats: false
        )
        return UNNotificationRequest(
            identifier: payload.requestIdentifier,
            content: content,
            trigger: trigger
        )
    }

    /// Resolves the scheduled fire date of a pending snooze request, preferring the explicit
    /// `snoozeFireDate` timestamp recorded at creation time and falling back to the trigger's
    /// `nextTriggerDate()` for legacy requests.
    static func snoozeFireDate(for request: UNNotificationRequest, fallback: Date) -> Date {
        if let timestamp = request.content.userInfo[NotificationUserInfoKey.snoozeFireDate] as? TimeInterval {
            return Date(timeIntervalSince1970: timestamp)
        }
        if let intervalTrigger = request.trigger as? UNTimeIntervalNotificationTrigger,
           let next = intervalTrigger.nextTriggerDate() {
            return next
        }
        if let calendarTrigger = request.trigger as? UNCalendarNotificationTrigger,
           let next = calendarTrigger.nextTriggerDate() {
            return next
        }
        return fallback
    }

    /// Builds a snooze request only when the alert is permitted to deliver at its scheduled
    /// fire date under `preferences`; returns `nil` when suppressed.
    static func snoozeRequestIfAllowed(
        from payload: NotificationSnoozePayload,
        duration: BannerSnoozeDuration,
        sound: UNNotificationSound?,
        preferences: AlertPreferences,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> UNNotificationRequest? {
        let interval = max(1, duration.timeInterval)
        let fireDate = now.addingTimeInterval(interval)
        guard !AlertSuppressionEvaluator.shouldSuppress(
            categoryIdentifier: payload.categoryIdentifier,
            preferences: preferences,
            at: fireDate,
            calendar: calendar
        ) else {
            return nil
        }
        return makeSnoozeRequest(from: payload, duration: duration, sound: sound, now: now)
    }

    /// Returns the identifiers of pending `snooze.*` requests whose scheduled fire date
    /// falls inside an active suppression window. Non-snooze requests and critical snoozes
    /// allowed by `allowCriticalAlertsDuringQuietHours` are left intact.
    static func suppressedPendingSnoozeIdentifiers(
        in pendingRequests: [UNNotificationRequest],
        preferences: AlertPreferences,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> [String] {
        pendingRequests.compactMap { request in
            guard isSnoozeIdentifier(request.identifier) else { return nil }
            let fireDate = snoozeFireDate(for: request, fallback: now)
            let suppressed = AlertSuppressionEvaluator.shouldSuppress(
                categoryIdentifier: request.content.categoryIdentifier,
                preferences: preferences,
                at: fireDate,
                calendar: calendar
            )
            return suppressed ? request.identifier : nil
        }
    }

    /// Determines `UNNotificationPresentationOptions` at delivery time, suppressing banners
    /// and sounds when the notification's type is suppressed under `preferences`.
    static func presentationOptions(
        for request: UNNotificationRequest,
        preferences: AlertPreferences,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> UNNotificationPresentationOptions {
        if AlertSuppressionEvaluator.shouldSuppress(
            categoryIdentifier: request.content.categoryIdentifier,
            preferences: preferences,
            at: now,
            calendar: calendar
        ) {
            return []
        }
        return request.content.sound == nil ? [.banner] : [.banner, .sound]
    }

    private static func validWebURL(from raw: Any?) -> URL? {
        guard let string = raw as? String,
              let url = URL(string: string),
              BrowserManager.isWebURL(url) else {
            return nil
        }
        return url
    }

    private static func validPanelURL(from raw: Any?) -> URL? {
        guard let string = raw as? String,
              let url = URL(string: string),
              url.scheme?.lowercased() == "mactorn",
              let host = url.host,
              let tab = AppTab(route: host) else {
            return nil
        }
        return panelURL(for: tab)
    }
}
