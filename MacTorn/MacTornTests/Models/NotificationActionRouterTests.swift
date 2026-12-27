import XCTest
import UserNotifications
@testable import MacTorn

final class NotificationActionRouterTests: XCTestCase {

    // MARK: - Category registration & coverage

    func testCategoriesCoverEveryNotificationTypeAndGroup() {
        let categories = NotificationActionRouter.categories(snoozeDuration: .fiveMinutes)
        let byIdentifier = Dictionary(uniqueKeysWithValues: categories.map { ($0.identifier, $0) })

        XCTAssertEqual(categories.count, NotificationType.allCases.count)

        var coveredGroups = Set<NotificationCategoryGroup>()
        for type in NotificationType.allCases {
            coveredGroups.insert(type.categoryGroup)
            guard let category = byIdentifier[type.rawValue] else {
                XCTFail("Missing UNNotificationCategory for NotificationType.\(type.rawValue)")
                continue
            }
            XCTAssertEqual(
                category.actions.map(\.identifier),
                [
                    NotificationActionIdentifier.primary,
                    NotificationActionIdentifier.openPanel,
                    NotificationActionIdentifier.snooze
                ],
                "Unexpected action identifiers for \(type.rawValue)"
            )
            XCTAssertTrue(category.actions.allSatisfy { !$0.title.isEmpty })
        }

        XCTAssertEqual(coveredGroups, Set(NotificationCategoryGroup.allCases))
    }

    func testStakeoutCategoryActionsAndSnoozeTitleUpdates() {
        XCTAssertEqual(NotificationType.stakeout.panelTab, .attacks)
        XCTAssertEqual(NotificationType.stakeout.panelActionTitle, "Open Attacks")
        XCTAssertEqual(NotificationType.ocMissingItem.panelTab, .faction)
        XCTAssertEqual(NotificationType.ocMissingItem.categoryGroup, .general)
        XCTAssertEqual(NotificationType.ocIdle.panelTab, .faction)
        XCTAssertEqual(NotificationType.ocIdle.categoryGroup, .general)
        XCTAssertEqual(NotificationType.rankedWarStarting.url, TornLink.factionWars)
        XCTAssertEqual(NotificationType.rankedWarStarting.panelTab, .faction)
        XCTAssertEqual(NotificationType.rankedWarStarting.categoryGroup, .combat)
        XCTAssertEqual(NotificationType.rankedWarStarted.url, TornLink.factionWars)
        XCTAssertEqual(NotificationType.rankedWarStarted.panelTab, .faction)
        XCTAssertEqual(NotificationType.rankedWarStarted.categoryGroup, .combat)

        for duration in BannerSnoozeDuration.allCases {
            let categories = NotificationActionRouter.categories(snoozeDuration: duration)
            let stakeout = categories.first { $0.identifier == NotificationType.stakeout.rawValue }
            XCTAssertNotNil(stakeout)
            XCTAssertEqual(
                stakeout?.actions.map(\.title),
                ["Attack in Torn", "Open Attacks", duration.actionTitle]
            )
        }
    }

    func testRegistrationKeepsForeignCategoriesAndReplacesOwn() {
        func category(_ identifier: String) -> UNNotificationCategory {
            UNNotificationCategory(identifier: identifier, actions: [], intentIdentifiers: [], options: [])
        }
        let own = NotificationActionRouter.categories(snoozeDuration: .tenMinutes)
        let merged = NotificationActionRouter.merging(
            own,
            into: [category("someone.else"), category(NotificationType.stakeout.rawValue)]
        )

        XCTAssertEqual(merged.count, own.count + 1)
        XCTAssertTrue(merged.contains { $0.identifier == "someone.else" })
        XCTAssertEqual(merged.first { $0.identifier == NotificationType.stakeout.rawValue }?.actions.count, 3)
    }

    @MainActor
    func testSnoozedReminderStaysAudibleForNamedSounds() {
        func snoozedSound(for setting: NotificationSound) -> UNNotificationSound? {
            let content = NotificationManager.immediateContent(title: "T", body: "B", type: .energy, sound: setting)
            let route = NotificationActionRouter.route(
                actionIdentifier: NotificationActionIdentifier.snooze,
                categoryIdentifier: content.categoryIdentifier,
                requestIdentifier: "energy",
                title: content.title,
                body: content.body,
                userInfo: content.userInfo
            )
            guard case .snooze(let payload) = route else { return nil }
            return NotificationActionRouter
                .makeSnoozeRequest(from: payload, duration: .fiveMinutes, sound: content.sound)
                .content.sound
        }

        XCTAssertNotNil(snoozedSound(for: .glass))
        XCTAssertNotNil(snoozedSound(for: .default))
        XCTAssertNil(snoozedSound(for: .none))
    }

    // MARK: - Default tap & primary action routing

    func testDefaultTapPreservesCustomURLAndFallsBackToTypeURL() {
        let attackURL = TornLink.attack(123456)
        let withCustom = NotificationActionRouter.route(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            categoryIdentifier: NotificationType.stakeout.rawValue,
            requestIdentifier: "stakeout.123456.landed",
            title: "Stakeout: Duke landed",
            body: "Arrived in Torn",
            userInfo: [NotificationUserInfoKey.customURL: attackURL.absoluteString]
        )
        XCTAssertEqual(withCustom, .openBrowser(attackURL))

        let withoutCustom = NotificationActionRouter.route(
            actionIdentifier: UNNotificationDefaultActionIdentifier,
            categoryIdentifier: NotificationType.drugReady.rawValue,
            requestIdentifier: "drug.1",
            title: "Drug Ready!",
            body: "Drug cooldown has ended",
            userInfo: [:]
        )
        XCTAssertEqual(withoutCustom, .openBrowser(NotificationType.drugReady.url))
    }

    func testPrimaryActionRoutesStakeoutAttackURLAndFallsBackOnMalformedCustomURL() {
        let attackURL = TornLink.attack(42)
        let route = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.primary,
            categoryIdentifier: NotificationType.stakeout.rawValue,
            requestIdentifier: "stakeout.42.landed",
            title: "Stakeout: Duke landed",
            body: "Arrived in Torn",
            userInfo: [NotificationUserInfoKey.customURL: attackURL.absoluteString]
        )
        XCTAssertEqual(route, .openBrowser(attackURL))

        let malformed = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.primary,
            categoryIdentifier: NotificationType.stakeout.rawValue,
            requestIdentifier: "stakeout.42.landed",
            title: "Stakeout: Duke landed",
            body: "Arrived in Torn",
            userInfo: [NotificationUserInfoKey.customURL: "file:///etc/passwd"]
        )
        XCTAssertEqual(malformed, .openBrowser(NotificationType.stakeout.url))
    }

    // MARK: - Secondary action routing & fallback

    func testSecondaryActionPrefersSecondaryURLThenCustomURLThenTypeURL() {
        let profileURL = TornLink.profile(42)
        let attackURL = TornLink.attack(42)

        let withSecondary = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.secondary,
            categoryIdentifier: NotificationType.stakeout.rawValue,
            requestIdentifier: "stakeout.42.okay",
            title: "Stakeout: Duke is Okay",
            body: "Left hospital",
            userInfo: [
                NotificationUserInfoKey.customURL: attackURL.absoluteString,
                NotificationUserInfoKey.secondaryURL: profileURL.absoluteString
            ]
        )
        XCTAssertEqual(withSecondary, .openBrowser(profileURL))

        let missingSecondary = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.secondary,
            categoryIdentifier: NotificationType.stakeout.rawValue,
            requestIdentifier: "stakeout.42.okay",
            title: "Stakeout: Duke is Okay",
            body: "Left hospital",
            userInfo: [NotificationUserInfoKey.customURL: attackURL.absoluteString]
        )
        XCTAssertEqual(missingSecondary, .openBrowser(attackURL))

        let malformedBoth = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.secondary,
            categoryIdentifier: NotificationType.drugReady.rawValue,
            requestIdentifier: "drug.2",
            title: "Drug Ready!",
            body: "Cooldown finished",
            userInfo: [
                NotificationUserInfoKey.customURL: "javascript:alert(1)",
                NotificationUserInfoKey.secondaryURL: "not a url"
            ]
        )
        XCTAssertEqual(malformedBoth, .openBrowser(NotificationType.drugReady.url))
    }

    // MARK: - Panel deep links & fallback

    func testPanelActionRoutesToExpectedMacTornTabsAndFallsBackToStatus() {
        let stakeoutPanel = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.openPanel,
            categoryIdentifier: NotificationType.stakeout.rawValue,
            requestIdentifier: "stakeout.42.landed",
            title: "Stakeout: Duke landed",
            body: "Arrived in Torn",
            userInfo: [:]
        )
        XCTAssertEqual(stakeoutPanel, .openPanel(URL(string: "mactorn://attacks")!))

        let npcLootPanel = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.openPanel,
            categoryIdentifier: NotificationType.npcLoot.rawValue,
            requestIdentifier: "npcLoot.4.4",
            title: "Duke Loot IV soon",
            body: "Reaches Loot Level IV in 5m",
            userInfo: [:]
        )
        XCTAssertEqual(npcLootPanel, .openPanel(URL(string: "mactorn://attacks")!))

        let lootRangersPanel = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.openPanel,
            categoryIdentifier: NotificationType.lootRangers.rawValue,
            requestIdentifier: "lootRangers",
            title: "Loot Rangers soon",
            body: "Attack in 5m",
            userInfo: [:]
        )
        XCTAssertEqual(lootRangersPanel, .openPanel(URL(string: "mactorn://attacks")!))

        let propertyRentPanel = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.openPanel,
            categoryIdentifier: NotificationType.propertyRentExpiring.rawValue,
            requestIdentifier: "propertyRent.101",
            title: "Property rent expiring",
            body: "Private Island rent ends in 2 days. Click to open Properties.",
            userInfo: [:]
        )
        XCTAssertEqual(propertyRentPanel, .openPanel(URL(string: "mactorn://properties")!))

        let explicitOverride = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.openPanel,
            categoryIdentifier: NotificationType.drugReady.rawValue,
            requestIdentifier: "drug.1",
            title: "Drug Ready!",
            body: "Cooldown finished",
            userInfo: [NotificationUserInfoKey.panelURL: "mactorn://travel"]
        )
        XCTAssertEqual(explicitOverride, .openPanel(URL(string: "mactorn://travel")!))

        let malformedPanelAndUnknownCategory = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.openPanel,
            categoryIdentifier: "unknownFutureCategory",
            requestIdentifier: "unknown.1",
            title: "Alert",
            body: "Body",
            userInfo: [NotificationUserInfoKey.panelURL: "mactorn://nonexistent"]
        )
        XCTAssertEqual(malformedPanelAndUnknownCategory, .openPanel(URL(string: "mactorn://status")!))
    }

    // MARK: - Snooze routing & request building

    func testSnoozePreservesMetadataAndPreventsDuplicateStacking() {
        let attackURL = TornLink.attack(77)
        let originalUserInfo: [AnyHashable: Any] = [NotificationUserInfoKey.customURL: attackURL.absoluteString]

        let route = NotificationActionRouter.route(
            actionIdentifier: NotificationActionIdentifier.snooze,
            categoryIdentifier: NotificationType.stakeout.rawValue,
            requestIdentifier: "stakeout.77.landed",
            title: "Stakeout: Duke landed",
            body: "Arrived in Torn",
            userInfo: originalUserInfo
        )

        guard case .snooze(let payload) = route else {
            return XCTFail("Expected .snooze route, got \(route)")
        }

        XCTAssertEqual(payload.requestIdentifier, "snooze.stakeout.77.landed")
        XCTAssertEqual(payload.title, "Stakeout: Duke landed")
        XCTAssertEqual(payload.body, "Arrived in Torn")
        XCTAssertEqual(payload.categoryIdentifier, NotificationType.stakeout.rawValue)
        XCTAssertEqual(payload.userInfo[NotificationUserInfoKey.customURL] as? String, attackURL.absoluteString)

        // Snoozing an already-snoozed banner reuses the same identifier instead of stacking.
        XCTAssertEqual(
            NotificationActionRouter.snoozeIdentifier(for: payload.requestIdentifier),
            "snooze.stakeout.77.landed"
        )
        XCTAssertEqual(NotificationActionRouter.snoozeIdentifier(for: "   "), "snooze.default")

        let request = NotificationActionRouter.makeSnoozeRequest(
            from: payload,
            duration: .tenMinutes,
            sound: .default
        )
        XCTAssertEqual(request.identifier, "snooze.stakeout.77.landed")
        XCTAssertEqual(request.content.title, "Stakeout: Duke landed")
        XCTAssertEqual(request.content.body, "Arrived in Torn")
        XCTAssertEqual(request.content.categoryIdentifier, NotificationType.stakeout.rawValue)
        XCTAssertEqual(request.content.userInfo[NotificationUserInfoKey.customURL] as? String, attackURL.absoluteString)
        XCTAssertNotNil(request.content.sound)

        guard let trigger = request.trigger as? UNTimeIntervalNotificationTrigger else {
            return XCTFail("Expected UNTimeIntervalNotificationTrigger")
        }
        XCTAssertEqual(trigger.timeInterval, 600, accuracy: 0.001)
        XCTAssertFalse(trigger.repeats)
    }

    func testDismissAndUnknownActionsAreIgnored() {
        let dismissed = NotificationActionRouter.route(
            actionIdentifier: UNNotificationDismissActionIdentifier,
            categoryIdentifier: NotificationType.drugReady.rawValue,
            requestIdentifier: "drug.1",
            title: "Drug Ready!",
            body: "Cooldown finished",
            userInfo: [:]
        )
        XCTAssertEqual(dismissed, .ignore)

        let unknown = NotificationActionRouter.route(
            actionIdentifier: "com.mactorn.action.unknown",
            categoryIdentifier: NotificationType.drugReady.rawValue,
            requestIdentifier: "drug.1",
            title: "Drug Ready!",
            body: "Cooldown finished",
            userInfo: [:]
        )
        XCTAssertEqual(unknown, .ignore)
    }

    // MARK: - AlertPreferences & NotificationSettingsStore integration

    func testAlertPreferencesDecodesBannerSnoozeDurationTolerantly() throws {
        let missing = try JSONDecoder().decode(AlertPreferences.self, from: Data("{}".utf8))
        XCTAssertEqual(missing.bannerSnoozeDuration, .fiveMinutes)

        let invalid = try JSONDecoder().decode(
            AlertPreferences.self,
            from: Data(#"{"bannerSnoozeDuration": 99}"#.utf8)
        )
        XCTAssertEqual(invalid.bannerSnoozeDuration, .fiveMinutes)

        var prefs = AlertPreferences()
        prefs.bannerSnoozeDuration = .fifteenMinutes
        let encoded = try JSONEncoder().encode(prefs)
        let roundTripped = try JSONDecoder().decode(AlertPreferences.self, from: encoded)
        XCTAssertEqual(roundTripped.bannerSnoozeDuration, .fifteenMinutes)
    }

    @MainActor
    func testNotificationSettingsStoreSyncsSnoozeDurationWithoutTouchingDedupLatches() {
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let time = MutableTimeSource()
        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: time,
            loadPersistedState: true
        )

        // Seed a rising-edge dedup latch and verify snooze preference updates leave it intact.
        XCTAssertFalse(store.shouldFireCooldownReady(.drug, seconds: 0))
        XCTAssertEqual(notifier.updatedSnoozeDurations, [.fiveMinutes])

        store.alertPreferences.bannerSnoozeDuration = .tenMinutes
        XCTAssertEqual(notifier.updatedSnoozeDurations, [.fiveMinutes, .tenMinutes])
        XCTAssertFalse(store.shouldFireCooldownReady(.drug, seconds: 0), "Dedup latch must stay latched")
    }
}
