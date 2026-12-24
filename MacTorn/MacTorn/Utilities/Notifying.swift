import Foundation

/// Everything MacTorn says to the user outside its own window: banners, scheduled
/// landing alerts and alert sounds.
///
/// The default everywhere is `SilentNotifier`; only the app's composition root hands
/// out the real `NotificationManager`, so tests and the UI-test host never reach the
/// system notification centre.
@MainActor
protocol Notifying: AnyObject {
    func requestPermission() async
    func authorizationStatusDescription() async -> String
    func send(title: String, body: String, type: NotificationType, url: URL?, sound: NotificationSound, identifier: String?)
    func schedule(title: String, body: String, type: NotificationType, at date: Date, identifier: String, url: URL?, sound: NotificationSound)
    func cancelPending(identifiers: [String])
    func play(_ sound: NotificationSound)
    func updateBannerSnoozeDuration(_ duration: BannerSnoozeDuration)
    func updateAlertPreferences(_ preferences: AlertPreferences)
    func reconcilePendingSnoozes(preferences: AlertPreferences, now: Date, calendar: Calendar)
}

extension Notifying {
    func updateBannerSnoozeDuration(_ duration: BannerSnoozeDuration) {}
    func updateAlertPreferences(_ preferences: AlertPreferences) {}
    func reconcilePendingSnoozes(preferences: AlertPreferences, now: Date, calendar: Calendar) {}

    func send(title: String, body: String, type: NotificationType, url: URL? = nil) {
        send(title: title, body: body, type: type, url: url, sound: .default, identifier: nil)
    }

    func send(title: String, body: String, type: NotificationType, sound: NotificationSound) {
        send(title: title, body: body, type: type, url: nil, sound: sound, identifier: nil)
    }

    func send(title: String, body: String, type: NotificationType, url: URL?, sound: NotificationSound) {
        send(title: title, body: body, type: type, url: url, sound: sound, identifier: nil)
    }

    func schedule(title: String, body: String, type: NotificationType, at date: Date, identifier: String, sound: NotificationSound) {
        schedule(title: title, body: body, type: type, at: date, identifier: identifier, url: nil, sound: sound)
    }

    func schedule(title: String, body: String, type: NotificationType, at date: Date, identifier: String) {
        schedule(title: title, body: body, type: type, at: date, identifier: identifier, url: nil, sound: .default)
    }
}

@MainActor
final class SilentNotifier: Notifying {
    nonisolated init() {}
    func requestPermission() async {}
    func authorizationStatusDescription() async -> String { "not requested" }
    func send(title: String, body: String, type: NotificationType, url: URL?, sound: NotificationSound, identifier: String?) {}
    func schedule(title: String, body: String, type: NotificationType, at date: Date, identifier: String, url: URL?, sound: NotificationSound) {}
    func cancelPending(identifiers: [String]) {}
    func play(_ sound: NotificationSound) {}
}
