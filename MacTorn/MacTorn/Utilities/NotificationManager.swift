import Foundation
import AppKit
import UserNotifications
import os.log

private let logger = Logger(subsystem: TornConstants.logSubsystem, category: "NotificationManager")

enum NotificationType: String, CaseIterable, Sendable {
    case drugReady
    case medicalReady
    case boosterReady
    case landed
    case chainExpiring
    case rankedWarStarting
    case rankedWarStarted
    case released
    case energy
    case nerve
    case happy
    case life
    case travelApproaching
    case priceAlert
    case ocReady
    case ocMissingItem
    case ocIdle
    case bountyOnMe
    case forumNewPosts
    case factionNewThread
    case ocOpportunity, stockBonus, stockPriceAlert, tradeChanged, listingSold
    case virusReady
    case cityBankReady
    case educationComplete
    case foreignStockRestock
    case stakeout
    case newMessage
    case newEvent
    case raceFinished
    case racingIdle
    case npcLoot
    case lootRangers
    case refillReminder
    case companyAddiction
    case companyInactiveEmployees
    case companyLowStock
    case propertyRentExpiring
    case missionExpiring
    case missionContractLimit
    case missionRewardExpiring
    case calendarEvent

    var url: URL {
        switch self {
        case .drugReady, .medicalReady, .boosterReady:
            return TornLink.items
        case .landed, .travelApproaching:
            return TornLink.itemMarket
        case .chainExpiring, .rankedWarStarting, .rankedWarStarted:
            return TornLink.factionWars
        case .released:
            return TornLink.home
        case .energy, .happy:
            return TornLink.gym
        case .nerve:
            return TornLink.crimes
        case .life:
            return TornLink.hospital
        case .priceAlert, .ocMissingItem:
            return TornLink.itemMarket
        case .stockBonus, .stockPriceAlert:
            return TornLink.stocks
        case .tradeChanged:
            return TornLink.trades
        case .listingSold:
            return TornLink.itemMarket
        case .ocReady, .ocIdle, .ocOpportunity:
            return TornLink.factionCrimes
        case .bountyOnMe:
            return TornLink.bounties
        case .forumNewPosts, .factionNewThread:
            return TornLink.forums
        case .virusReady:
            return TornLink.crimes
        case .cityBankReady:
            return TornLink.bank
        case .educationComplete:
            return TornLink.education
        case .foreignStockRestock:
            return TornLink.travelAgency
        case .stakeout:
            return TornLink.hospital
        case .newMessage:
            return TornLink.messages
        case .newEvent:
            return TornLink.events
        case .raceFinished, .racingIdle:
            return TornLink.racing
        case .npcLoot, .lootRangers:
            return TornLink.hospital
        case .refillReminder:
            return TornLink.points
        case .companyAddiction, .companyInactiveEmployees, .companyLowStock:
            return TornLink.company
        case .propertyRentExpiring:
            return TornLink.properties
        case .missionExpiring, .missionContractLimit, .missionRewardExpiring:
            return TornLink.missions
        case .calendarEvent:
            return TornLink.calendar
        }
    }
}

/// The real `Notifying`: posts through `UNUserNotificationCenter` and opens the right
/// torn.com page when a banner is clicked.
@MainActor
final class NotificationManager: NSObject, Notifying, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    /// Torn text reaches banners verbatim, so titles and bodies are sanitised and capped;
    /// banners only surface ~120 characters anyway.
    static let notificationTitleMaxLength = 80
    static let notificationBodyMaxLength = 200

    private nonisolated let snoozeCoordinator = PendingSnoozeCoordinator()

    private override init() {
        super.init()
        let initialPreferences = UserDefaults.standard
            .decoded(AlertPreferences.self, forKey: NotificationSettingsStore.alertPreferencesKey)
            ?? AlertPreferences()
        snoozeCoordinator.updateAlertPreferences(initialPreferences)
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        Self.registerNotificationCategories(using: snoozeCoordinator, on: center)
    }

    func updateBannerSnoozeDuration(_ duration: BannerSnoozeDuration) {
        snoozeCoordinator.updateBannerSnoozeDuration(duration)
        Self.registerNotificationCategories(using: snoozeCoordinator, on: UNUserNotificationCenter.current())
    }

    func updateAlertPreferences(_ preferences: AlertPreferences) {
        snoozeCoordinator.updateAlertPreferences(preferences)
    }

    func reconcilePendingSnoozes(preferences: AlertPreferences, now: Date, calendar: Calendar) {
        snoozeCoordinator.reconcilePendingSnoozes(
            preferences: preferences,
            now: now,
            calendar: calendar,
            center: .live(UNUserNotificationCenter.current())
        ) { removedIdentifiers in
            logger.info("Cancelled \(removedIdentifiers.count) suppressed pending snooze notification(s)")
        }
    }

    /// The duration is read when the callback runs, so overlapping registrations all
    /// end on the latest setting.
    private nonisolated static func registerNotificationCategories(
        using coordinator: PendingSnoozeCoordinator,
        on center: UNUserNotificationCenter
    ) {
        center.getNotificationCategories { existing in
            let own = NotificationActionRouter.categories(
                snoozeDuration: coordinator.currentPreferences().bannerSnoozeDuration
            )
            center.setNotificationCategories(NotificationActionRouter.merging(own, into: existing))
        }
    }

    func requestPermission() async {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            if granted {
                logger.info("Notification permission granted")
            }
        } catch {
            logger.error("Notification permission error: \(error.localizedDescription)")
        }
    }

    func authorizationStatusDescription() async -> String {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized: return "authorized"
        case .denied: return "denied"
        case .notDetermined: return "not requested"
        case .provisional: return "provisional"
        case .ephemeral: return "ephemeral"
        @unknown default: return "unknown"
        }
    }

    func send(title: String, body: String, type: NotificationType, url: URL?, sound: NotificationSound, identifier: String?) {
        let content = Self.immediateContent(title: title, body: body, type: type, sound: sound)
        if let url {
            content.userInfo[NotificationUserInfoKey.customURL] = url.absoluteString
        }
        let request = UNNotificationRequest(identifier: identifier ?? UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("Notification error: \(error.localizedDescription)")
            }
        }
        // Named sounds play via NSSound while the banner carries `sound = nil`, so the
        // system default chime never overlaps the chosen alert sound.
        if sound != .none && sound != .default {
            play(sound)
        }
    }

    func schedule(title: String, body: String, type: NotificationType, at date: Date, identifier: String, url: URL?, sound: NotificationSound) {
        let request = UNNotificationRequest(
            identifier: identifier,
            content: Self.scheduledContent(title: title, body: body, type: type, url: url, sound: sound),
            trigger: Self.scheduledTrigger(for: date)
        )
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                logger.error("Scheduled notification error: \(error.localizedDescription)")
            } else {
                logger.info("Scheduled notification '\(identifier)' for \(date)")
            }
        }
    }

    func cancelPending(identifiers: [String]) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
    }

    func play(_ sound: NotificationSound) {
        switch sound {
        case .none: return
        case .default: NSSound.beep()
        default:
            if let systemSound = NSSound(named: sound.rawValue) {
                systemSound.play()
            } else {
                NSSound.beep()
            }
        }
    }

    /// Builds banner content for an immediate notification. `.default` lets macOS play its
    /// standard notification chime; `.none` and named sounds leave `content.sound` nil so
    /// silence stays silent and named sounds played via `NSSound` never overlap the chime.
    /// `internal` for `@testable` verification without touching `UNUserNotificationCenter`.
    static func immediateContent(
        title: String,
        body: String,
        type: NotificationType,
        sound: NotificationSound
    ) -> UNMutableNotificationContent {
        let content = makeContent(title: title, body: body, type: type, systemSound: sound == .default ? .default : nil)
        if sound != .none {
            content.userInfo[NotificationUserInfoKey.audible] = true
        }
        return content
    }

    /// Builds banner content for a scheduled notification, where `NSSound` cannot be
    /// triggered synchronously at fire time. `.none` stays silent; any audible setting uses
    /// the system notification sound.
    static func scheduledContent(
        title: String,
        body: String,
        type: NotificationType,
        url: URL? = nil,
        sound: NotificationSound
    ) -> UNMutableNotificationContent {
        let content = makeContent(title: title, body: body, type: type, systemSound: sound == .none ? nil : .default)
        if let url {
            content.userInfo[NotificationUserInfoKey.customURL] = url.absoluteString
        }
        return content
    }

    /// Builds a calendar trigger anchored to the exact fire instant by including `.timeZone`
    /// in the date components so pending requests do not drift across system time zone changes.
    /// `internal` for `@testable` verification without touching `UNUserNotificationCenter`.
    static func scheduledTrigger(
        for date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> UNCalendarNotificationTrigger {
        let components = calendar.dateComponents(
            [.timeZone, .year, .month, .day, .hour, .minute, .second],
            from: date
        )
        return UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
    }

    private static func makeContent(
        title: String,
        body: String,
        type: NotificationType,
        systemSound: UNNotificationSound?
    ) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title.sanitizedForDisplay(limit: notificationTitleMaxLength)
        content.body = body.sanitizedForDisplay(limit: notificationBodyMaxLength)
        content.sound = systemSound
        content.categoryIdentifier = type.rawValue
        return content
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let request = response.notification.request
        let content = request.content
        let route = NotificationActionRouter.route(
            actionIdentifier: response.actionIdentifier,
            categoryIdentifier: content.categoryIdentifier,
            requestIdentifier: request.identifier,
            title: content.title,
            body: content.body,
            userInfo: content.userInfo
        )

        switch route {
        case .openBrowser(let url):
            DispatchQueue.main.async { BrowserManager.shared.open(url) }
        case .openPanel(let url):
            DispatchQueue.main.async { _ = NSWorkspace.shared.open(url) }
        case .snooze(let payload):
            let snoozeRequest = snoozeCoordinator.replaceSnooze(
                payload: payload,
                sound: content.sound,
                now: Date(),
                calendar: .autoupdatingCurrent,
                center: .live(center)
            ) { error in
                if let error {
                    logger.error("Snooze notification error: \(error.localizedDescription)")
                } else {
                    logger.info("Snoozed notification '\(payload.requestIdentifier)'")
                }
            }
            if snoozeRequest == nil {
                logger.info("Suppressed snooze notification '\(payload.requestIdentifier)' under active alert suppression policy")
            }
        case .ignore:
            break
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let preferences = snoozeCoordinator.currentPreferences()
        let options = NotificationActionRouter.presentationOptions(
            for: notification.request,
            preferences: preferences,
            now: Date(),
            calendar: .autoupdatingCurrent
        )
        completionHandler(options)
    }
}

/// Lightweight adapter over the `UNUserNotificationCenter` pending-snooze operations so
/// `PendingSnoozeCoordinator` can be tested deterministically with delayed/reordered callbacks.
struct PendingSnoozeCenter: @unchecked Sendable {
    let getPendingRequests: (@escaping ([UNNotificationRequest]) -> Void) -> Void
    let removePendingRequests: ([String]) -> Void
    let addRequest: (UNNotificationRequest, ((Error?) -> Void)?) -> Void

    static func live(_ center: UNUserNotificationCenter) -> PendingSnoozeCenter {
        PendingSnoozeCenter(
            getPendingRequests: { completion in
                center.getPendingNotificationRequests(completionHandler: completion)
            },
            removePendingRequests: { identifiers in
                center.removePendingNotificationRequests(withIdentifiers: identifiers)
            },
            addRequest: { request, completion in
                center.add(request, withCompletionHandler: completion)
            }
        )
    }
}

/// Serializes `AlertPreferences` updates, snooze replacement, and asynchronous pending-snooze
/// reconciliation against a monotonic version so delayed or reordered
/// `getPendingNotificationRequests` callbacks never remove currently permitted or replacement
/// snooze requests under stale state.
final class PendingSnoozeCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private var preferences = AlertPreferences()
    private var version: UInt64 = 0
    private var latestReconcileVersion: UInt64 = 0

    func currentPreferences() -> AlertPreferences {
        lock.withLock { preferences }
    }

    func updateAlertPreferences(_ newValue: AlertPreferences) {
        lock.withLock {
            preferences = newValue
            version &+= 1
        }
    }

    func updateBannerSnoozeDuration(_ duration: BannerSnoozeDuration) {
        lock.withLock {
            preferences.bannerSnoozeDuration = duration
        }
    }

    /// Replaces any existing pending snooze for `payload.requestIdentifier` under the latest
    /// serialized policy, bumping `version` so any in-flight reconciliation snapshot is invalidated.
    @discardableResult
    func replaceSnooze(
        payload: NotificationSnoozePayload,
        sound: UNNotificationSound?,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent,
        center: PendingSnoozeCenter,
        addCompletion: ((Error?) -> Void)? = nil
    ) -> UNNotificationRequest? {
        lock.withLock {
            let currentPreferences = preferences
            let duration = currentPreferences.bannerSnoozeDuration
            version &+= 1
            center.removePendingRequests([payload.requestIdentifier])
            guard let snoozeRequest = NotificationActionRouter.snoozeRequestIfAllowed(
                from: payload,
                duration: duration,
                sound: sound,
                preferences: currentPreferences,
                now: now,
                calendar: calendar
            ) else {
                return nil
            }
            center.addRequest(snoozeRequest, addCompletion)
            return snoozeRequest
        }
    }

    func reconcilePendingSnoozes(
        preferences newValue: AlertPreferences,
        now: Date,
        calendar: Calendar,
        center: PendingSnoozeCenter,
        onRemoved: (([String]) -> Void)? = nil
    ) {
        let expectedVersion: UInt64 = lock.withLock {
            preferences = newValue
            version &+= 1
            latestReconcileVersion = version
            return version
        }

        enqueueReconcile(
            expectedVersion: expectedVersion,
            now: now,
            calendar: calendar,
            center: center,
            onRemoved: onRemoved
        )
    }

    private func enqueueReconcile(
        expectedVersion: UInt64,
        now: Date,
        calendar: Calendar,
        center: PendingSnoozeCenter,
        onRemoved: (([String]) -> Void)?
    ) {
        center.getPendingRequests { [weak self] requests in
            guard let self else { return }

            enum Outcome {
                case discard
                case removed([String])
                case retry(UInt64)
            }

            let outcome: Outcome = self.lock.withLock {
                if self.version != expectedVersion {
                    // A newer reconciliation was already scheduled; discard this stale callback.
                    guard self.latestReconcileVersion == expectedVersion else {
                        return .discard
                    }
                    // A policy update or snooze replacement interleaved while this snapshot was in
                    // flight without starting a new reconciliation; discard the stale snapshot and
                    // re-query against fresh pending requests and the latest preferences.
                    self.version &+= 1
                    self.latestReconcileVersion = self.version
                    return .retry(self.version)
                }

                let suppressedIdentifiers = NotificationActionRouter.suppressedPendingSnoozeIdentifiers(
                    in: requests,
                    preferences: self.preferences,
                    now: now,
                    calendar: calendar
                )
                guard !suppressedIdentifiers.isEmpty else {
                    return .discard
                }
                center.removePendingRequests(suppressedIdentifiers)
                return .removed(suppressedIdentifiers)
            }

            switch outcome {
            case .discard:
                break
            case .removed(let identifiers):
                onRemoved?(identifiers)
            case .retry(let retryVersion):
                self.enqueueReconcile(
                    expectedVersion: retryVersion,
                    now: now,
                    calendar: calendar,
                    center: center,
                    onRemoved: onRemoved
                )
            }
        }
    }
}
