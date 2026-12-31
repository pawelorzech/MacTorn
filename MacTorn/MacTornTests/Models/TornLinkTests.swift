import XCTest
@testable import MacTorn

final class TornLinkTests: XCTestCase {
    func testCreateAPIKey_defaultPrefillsMacTornAndRequiredAccessLevel() {
        let url = TornLink.createAPIKey()

        XCTAssertEqual(
            url.absoluteString,
            "https://www.torn.com/preferences.php#tab=api?&step=addNewKey&title=MacTorn&type=\(TornEndpointRegistry.requiredAccessLevel.rawValue)"
        )
        XCTAssertEqual(
            url.absoluteString,
            "https://www.torn.com/preferences.php#tab=api?&step=addNewKey&title=MacTorn&type=3"
        )
        XCTAssertTrue(BrowserManager.isWebURL(url))
    }

    func testCreateAPIKey_percentEncodesCustomTitlesWithSpacesAndReservedCharacters() {
        let spacedURL = TornLink.createAPIKey(title: "MacTorn Work")
        XCTAssertEqual(
            spacedURL.absoluteString,
            "https://www.torn.com/preferences.php#tab=api?&step=addNewKey&title=MacTorn%20Work&type=3"
        )
        XCTAssertTrue(BrowserManager.isWebURL(spacedURL))

        let reservedURL = TornLink.createAPIKey(title: "Mac & Torn=1#2?3")
        XCTAssertEqual(
            reservedURL.absoluteString,
            "https://www.torn.com/preferences.php#tab=api?&step=addNewKey&title=Mac%20%26%20Torn%3D1%232%3F3&type=3"
        )
        XCTAssertTrue(BrowserManager.isWebURL(reservedURL))
    }

    func testCreateAPIKey_supportsAllAccessLevels() {
        for level in TornKeyAccessLevel.allCases {
            let url = TornLink.createAPIKey(title: "MacTorn", accessLevel: level)
            XCTAssertEqual(
                url.absoluteString,
                "https://www.torn.com/preferences.php#tab=api?&step=addNewKey&title=MacTorn&type=\(level.rawValue)"
            )
            XCTAssertTrue(BrowserManager.isWebURL(url))
        }
    }

    func testReadyActionLinks_matchExpectedTornPages() {
        XCTAssertEqual(TornLink.points.absoluteString, "https://www.torn.com/page.php?sid=points")
        XCTAssertEqual(TornLink.drugItems.absoluteString, "https://www.torn.com/item.php#drugs-items")
        XCTAssertEqual(TornLink.medicalItems.absoluteString, "https://www.torn.com/item.php#medical-items")
        XCTAssertEqual(TornLink.boosterItems.absoluteString, "https://www.torn.com/item.php#boosters-items")
        XCTAssertEqual(TornLink.alcoholItems.absoluteString, "https://www.torn.com/item.php#alcohol-items")
        XCTAssertEqual(BoosterCooldownTarget.boosters.itemsURL, TornLink.boosterItems)
        XCTAssertEqual(BoosterCooldownTarget.alcohol.itemsURL, TornLink.alcoholItems)
    }

    func testAttackLink_targetsPlayerAttackLoader() {
        let url = TornLink.attack(123456)
        XCTAssertEqual(url.absoluteString, "https://www.torn.com/loader.php?sid=attack&user2ID=123456")
        XCTAssertTrue(BrowserManager.isWebURL(url))
    }

    func testInboxNotificationLinks_matchMessagesAndEventsPages() {
        XCTAssertEqual(TornLink.messages.absoluteString, "https://www.torn.com/messages.php")
        XCTAssertEqual(TornLink.events.absoluteString, "https://www.torn.com/events.php")
        XCTAssertEqual(NotificationType.newMessage.url, TornLink.messages)
        XCTAssertEqual(NotificationType.newEvent.url, TornLink.events)
    }

    func testRacingNotificationLinks_matchRacingPage() {
        XCTAssertEqual(TornLink.racing.absoluteString, "https://www.torn.com/page.php?sid=racing")
        XCTAssertEqual(NotificationType.raceFinished.url, TornLink.racing)
        XCTAssertEqual(NotificationType.racingIdle.url, TornLink.racing)
    }

    func testRefillReminderNotificationLink_matchesPointsBuilding() {
        XCTAssertEqual(NotificationType.refillReminder.url, TornLink.points)
    }

    func testPropertyRentNotificationLink_matchesPropertiesPage() {
        XCTAssertEqual(TornLink.properties.absoluteString, "https://www.torn.com/properties.php")
        XCTAssertEqual(NotificationType.propertyRentExpiring.url, TornLink.properties)
    }

    func testOCNotificationLinks_matchFactionCrimesAndItemMarket() {
        XCTAssertEqual(NotificationType.ocReady.url, TornLink.factionCrimes)
        XCTAssertEqual(NotificationType.ocIdle.url, TornLink.factionCrimes)
        XCTAssertEqual(NotificationType.ocMissingItem.url, TornLink.itemMarket)
        XCTAssertEqual(
            TornLink.itemMarket(itemID: 206).absoluteString,
            "https://www.torn.com/page.php?sid=ItemMarket#/market/view=item&itemID=206"
        )
    }

    func testFactionArmouryAndNewsLinks_matchVerifiedSubTabs() {
        XCTAssertEqual(
            TornLink.factionArmoury.absoluteString,
            "https://www.torn.com/factions.php?step=your#/tab=armoury"
        )
        XCTAssertEqual(
            TornLink.factionArmouryDrugs.absoluteString,
            "https://www.torn.com/factions.php?step=your#/tab=armoury&start=0&sub=drugs"
        )
        XCTAssertEqual(
            TornLink.factionArmouryPoints.absoluteString,
            "https://www.torn.com/factions.php?step=your#/tab=armoury&start=0&sub=points"
        )
        XCTAssertEqual(
            TornLink.factionArmouryUtilities.absoluteString,
            "https://www.torn.com/factions.php?step=your#/tab=armoury&start=0&sub=utilities"
        )
        XCTAssertEqual(
            TornLink.factionNews.absoluteString,
            "https://www.torn.com/factions.php?step=your#/tab=main"
        )

        let armouryQuickUseURLs = [
            TornLink.factionArmouryDrugs,
            TornLink.factionArmouryPoints,
            TornLink.factionArmouryUtilities,
        ]
        XCTAssertEqual(Set(armouryQuickUseURLs).count, 3)
        for url in armouryQuickUseURLs + [TornLink.factionNews] {
            XCTAssertFalse(url.absoluteString.contains("sub=donate"))
            XCTAssertTrue(BrowserManager.isWebURL(url))
        }
    }
}
