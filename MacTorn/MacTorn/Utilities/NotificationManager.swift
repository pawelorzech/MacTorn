import Foundation
import AppKit
import UserNotifications
import os.log

private let logger = Logger(subsystem: TornConstants.logSubsystem, category: "NotificationManager")

enum NotificationType: String {
    case drugReady
    case medicalReady
    case boosterReady
    case landed
    case chainExpiring
    case released
    case energy
    case nerve
    case happy
    case life
    case travelApproaching
    case priceAlert
    case ocReady
    case bountyOnMe
    case forumNewPosts
    case factionNewThread
    case ocOpportunity, stockBonus, stockPriceAlert, tradeChanged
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

    var url: URL {
        switch self {
        case .drugReady, .medicalReady, .boosterReady:
            return TornLink.items
        case .landed, .travelApproaching:
            return TornLink.itemMarket
        case .chainExpiring:
            return TornLink.factionWars
        case .released:
            return TornLink.home
        case .energy, .happy:
            return TornLink.gym
        case .nerve:
            return TornLink.crimes
        case .life:
            return TornLink.hospital
        case .priceAlert:
            return TornLink.itemMarket
        case .stockBonus, .stockPriceAlert:
            return TornLink.stocks
        case .tradeChanged:
            return TornLink.trades
        case .ocReady, .ocOpportunity:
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

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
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
            content.userInfo["customURL"] = url.absoluteString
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
        let components = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let request = UNNotificationRequest(
            identifier: identifier,
            content: Self.scheduledContent(title: title, body: body, type: type, url: url, sound: sound),
            trigger: UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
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
        makeContent(title: title, body: body, type: type, systemSound: sound == .default ? .default : nil)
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
            content.userInfo["customURL"] = url.absoluteString
        }
        return content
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
        let content = response.notification.request.content
        if let customURLString = content.userInfo["customURL"] as? String,
           let customURL = URL(string: customURLString) {
            BrowserManager.shared.open(customURL)
        } else if let type = NotificationType(rawValue: content.categoryIdentifier) {
            BrowserManager.shared.open(type.url)
        }
        completionHandler()
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let options: UNNotificationPresentationOptions =
            notification.request.content.sound == nil ? [.banner] : [.banner, .sound]
        completionHandler(options)
    }
}
