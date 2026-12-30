import XCTest
import AppKit

/// Deterministic UI tests (Etap G / ISC-20).
///
/// Every launch is hermetic: the app runs under `--uitesting`, which wires it from
/// fixtures + test doubles (see `UITestSupport.swift`) — no real network, Keychain, or
/// notifications. The MenuBarExtra content is surfaced in a real window the runner drives.
final class MacTornUITests: XCTestCase {

    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    // MARK: - Launch helper

    /// Launches the app under the harness with a chosen fixture and optional seeded key.
    private func launch(fixture: String, apiKey: String? = nil,
                        online: Bool = true,
                        accessibilityDisplayOptions: Bool = false,
                        windowHeight: Int? = nil) -> XCUIApplication {
        let app = XCUIApplication()
        var args = ["--uitesting", "-uitest-fixture", fixture,
                    "-uitest-online", online ? "1" : "0",
                    // Fixture assertions pin English accessibility copy and US currency.
                    // Make that contract process-local instead of inheriting the Mac's
                    // locale (which rendered $1,000,000 as `1.000.000 $` in Polish).
                    "-AppleLanguages", "(en)",
                    "-AppleLocale", "en_US"]
        if let apiKey { args += ["-uitest-apikey", apiKey] }
        if let windowHeight {
            args += ["-uitest-window-height", String(windowHeight)]
        }
        if accessibilityDisplayOptions {
            // These are process-local harness inputs. They do not mutate the user's
            // global accessibility preferences.
            args += [
                "-reduceTransparency", "YES",
                "-AppleReduceMotion", "YES",
                "-AppleIncreaseContrast", "YES",
            ]
        }
        app.launchArguments = args
        app.launch()
        return app
    }

    /// The single UI-test window. Waits for it so tests don't race the launch.
    private func window(_ app: XCUIApplication) -> XCUIElement {
        let win = app.windows["MacTorn UI Tests"]
        XCTAssertTrue(win.waitForExistence(timeout: 15), "UI-test window never appeared")
        return win
    }

    func testWidgetTravelLinkOpensTravelWindow() throws {
        let app = launch(fixture: "full", apiKey: "sample-full-user")
        _ = window(app)
        XCTAssertFalse(app.windows["MacTorn"].exists, "Widget window should only open on a link")
        let appURL = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("MacTorn.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: appURL.path))
        let opened = expectation(description: "Widget URL delivered")
        NSWorkspace.shared.open([URL(string: "mactorn://travel")!], withApplicationAt: appURL,
                                configuration: NSWorkspace.OpenConfiguration()) { _, error in
            XCTAssertNil(error)
            opened.fulfill()
        }
        wait(for: [opened], timeout: 10)
        let widgetWindow = app.windows["MacTorn"]
        XCTAssertTrue(widgetWindow.waitForExistence(timeout: 10))
        XCTAssertTrue(widgetWindow.descendants(matching: .any)["uitest.tabContent.Travel"]
            .waitForExistence(timeout: 10))
    }

    // MARK: - Onboarding

    /// With no API key, the app must present onboarding (the key entry), not the tabs.
    func testOnboardingWithoutKeyShowsKeyEntry() throws {
        let app = launch(fixture: "empty", apiKey: nil)
        let win = window(app)

        let keyField = win.descendants(matching: .any)["uitest.apiKeyField"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 10),
                      "API-key field should be shown when no key is configured")

        // The tab bar belongs to the signed-in UI and must be absent during onboarding.
        XCTAssertFalse(win.buttons["uitest.tab.Status"].exists,
                       "Modules must not be shown before a key is entered")
        XCTAssertFalse(win.buttons["uitest.openSettings"].exists,
                       "The rail must not be shown before a key is entered")
    }

    // MARK: - Navigation

    /// Every module is one action away on the rail, and the rail says which one is open.
    func testRailNavigationSwitchesContentAndPreservesSelectedState() throws {
        let app = launch(fixture: "full", apiKey: "sample-full-user")
        let win = window(app)

        let statusTab = win.buttons["uitest.tab.Status"]
        XCTAssertTrue(statusTab.waitForExistence(timeout: 10), "Status tab should exist")
        XCTAssertTrue(statusTab.isSelected, "Status should be selected by default")

        // Status content is the default.
        XCTAssertTrue(win.descendants(matching: .any)["uitest.tabContent.Status"].waitForExistence(timeout: 10),
                      "Status content should be shown by default")

        // One action opens any module, and the previous one stops reporting selected.
        win.buttons["uitest.tab.Watchlist"].click()
        XCTAssertTrue(win.descendants(matching: .any)["uitest.tabContent.Watchlist"].waitForExistence(timeout: 10),
                      "Watchlist content should be shown from the rail")
        XCTAssertTrue(win.buttons["uitest.tab.Watchlist"].isSelected,
                      "Watchlist should report selected in AX")
        XCTAssertFalse(statusTab.isSelected, "Status should no longer report selected")

        win.buttons["uitest.tab.Forums"].click()
        XCTAssertTrue(win.descendants(matching: .any)["uitest.tabContent.Forums"].waitForExistence(timeout: 10),
                      "Forums content should be shown from the rail")
        XCTAssertTrue(win.buttons["uitest.tab.Forums"].isSelected,
                      "Forums should report selected in AX")

        win.buttons["uitest.tab.Money"].click()
        XCTAssertTrue(win.descendants(matching: .any)["uitest.tabContent.Money"].waitForExistence(timeout: 10),
                      "Money content should be shown from the rail")
        XCTAssertTrue(win.buttons["uitest.tab.Money"].isSelected,
                      "Money should report selected in AX")

        // Settings takes the selection away from every module, and a module takes it back.
        let settings = win.buttons["uitest.openSettings"]
        settings.click()
        assertBecomesSelected(settings)
        XCTAssertFalse(win.buttons["uitest.tab.Money"].isSelected,
                       "No module should report selected while Settings is open")
        statusTab.click()
        assertBecomesSelected(statusTab)
    }

    /// The fixed menu-bar surface remains 360 pt wide and the whole rail fits inside it
    /// when reduced transparency and increased contrast are requested.
    func testRailFitsThePanelWithAccessibilityDisplayOptions() throws {
        let app = launch(
            fixture: "full",
            apiKey: "sample-accessibility-user",
            accessibilityDisplayOptions: true
        )
        let win = window(app)
        XCTAssertEqual(win.frame.width, 360, accuracy: 3,
                       "The compact UI-test surface should remain 360 pt wide")

        assertRailFits(in: win)
    }

    /// Financial data is split into focused Account modules, and the longest one
    /// remains scrollable without pushing the footer outside a short display.
    func testAccountModulesFitAndStocksScrollInShortWindow() throws {
        let app = launch(
            fixture: "full",
            apiKey: "sample-short-window-user",
            windowHeight: 480
        )
        let win = window(app)

        XCTAssertLessThan(win.frame.height, 540,
                          "The short-window test must actually exercise a 480 pt content height")

        // The whole rail, Settings included, has to fit a short display without scrolling.
        assertRailFits(in: win)

        win.buttons["uitest.tab.Money"].click()
        let moneyScroll = win.scrollViews["uitest.tabContent.Money"]
        let sendMoney = win.buttons["Send money"]
        for _ in 0..<8 where !sendMoney.isHittable { moneyScroll.swipeUp() }
        XCTAssertTrue(sendMoney.isHittable, "Money actions must be reachable in a short window")

        win.buttons["uitest.tab.Stocks"].click()
        let stocksScroll = win.scrollViews["uitest.tabContent.Stocks"]
        XCTAssertTrue(stocksScroll.waitForExistence(timeout: 10))
        assertContained(stocksScroll, in: win)

        let settings = win.buttons["uitest.openSettings"]
        XCTAssertTrue(settings.isHittable, "Settings should remain reachable on the rail")

        let stockMarket = win.buttons["Stock market"]
        XCTAssertFalse(
            stockMarket.isHittable,
            "The long fixture should start with its bottom action outside the viewport"
        )
        for _ in 0..<12 where !stockMarket.isHittable {
            stocksScroll.swipeUp()
        }
        XCTAssertTrue(
            stockMarket.isHittable,
            "The bottom of a long Stocks module should be reachable by scrolling"
        )
    }

    /// Deep-linking to Properties via Command Palette must expand the Properties section
    /// and scroll its header into view without manual swiping, both cross-tab and same-tab.
    func testPropertiesDeepLinkExpandsAndScrollsIntoViewWithoutManualSwiping() throws {
        let app = launch(
            fixture: "accessibility",
            apiKey: "sample-properties-deeplink-user",
            windowHeight: 480
        )
        let win = window(app)

        func triggerPropertiesDeepLink() {
            let openPalette = win.buttons["uitest.openCommandPalette"]
            XCTAssertTrue(openPalette.waitForExistence(timeout: 10))
            openPalette.click()

            let search = win.textFields["uitest.commandPalette.search"]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            search.click()
            search.typeText("Properties")

            let propertiesRow = win.buttons["uitest.commandPalette.row.module.properties"]
            XCTAssertTrue(propertiesRow.waitForExistence(timeout: 10))
            propertiesRow.click()
        }

        // Cross-tab deep link from Status -> Money (exercises MoneyView.onAppear).
        triggerPropertiesDeepLink()

        let moneyScroll = win.scrollViews["uitest.tabContent.Money"]
        XCTAssertTrue(moneyScroll.waitForExistence(timeout: 10))

        let propertiesToggle = win.buttons["uitest.money.properties.toggle"]
        XCTAssertTrue(propertiesToggle.waitForExistence(timeout: 10))
        assertBecomesHittable(propertiesToggle)

        let propertyCard = win.descendants(matching: .any)["uitest.property.9101"]
        XCTAssertTrue(propertyCard.waitForExistence(timeout: 10),
                      "Properties deep link must expand the Properties section")

        // Collapse Properties and scroll back to the top, then repeat the deep link
        // while MoneyView is already mounted (exercises MoneyView.onChange).
        propertiesToggle.click()
        assertDisappears(propertyCard)

        let totalTracked = win.descendants(matching: .any)["uitest.money.totalTracked"]
        for _ in 0..<8 where !totalTracked.isHittable {
            moneyScroll.swipeDown()
        }
        XCTAssertTrue(totalTracked.isHittable, "Scrolling up should return to the top of Money")

        triggerPropertiesDeepLink()
        assertBecomesHittable(propertiesToggle)
        XCTAssertTrue(propertyCard.waitForExistence(timeout: 10),
                      "Repeated same-tab Properties deep link must re-expand and scroll to Properties")
    }

    /// Pins the AX contract for all nine modules and Settings. Audio order and keyboard
    /// focus still require the manual system-level matrix documented in the QA report.
    func testAllModulesAndSettingsExposeStableAXContract() throws {
        let app = launch(fixture: "full", apiKey: "sample-ax-user")
        let win = window(app)

        // The rail shows icons only, so each button must carry its module's name.
        for module in Self.allModules {
            let moduleButton = win.buttons["uitest.tab.\(module)"]
            XCTAssertTrue(moduleButton.waitForExistence(timeout: 10))
            XCTAssertEqual(moduleButton.label, module)
            moduleButton.click()
            assertBecomesSelected(moduleButton)
            XCTAssertTrue(
                win.descendants(matching: .any)["uitest.tabContent.\(module)"]
                    .waitForExistence(timeout: 10),
                "\(module) content should be reachable through its AX identifier"
            )
        }

        // Return to Status and pin the progress-bar elements exposed by XCUI.
        // On macOS, SwiftUI's accessibilityValue is available to assistive
        // technologies but is omitted from XCUI's snapshot for these `Other`
        // elements; spoken values remain part of the manual VoiceOver matrix.
        win.buttons["uitest.tab.Status"].click()
        let refresh = win.buttons["Refresh Torn data"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 10))
        XCTAssertEqual(refresh.label, "Refresh Torn data")

        let expectedProgressLabels = ["Energy", "Nerve", "Happy", "Life"]
        let statusScroll = win.scrollViews["uitest.tabContent.Status"]
        XCTAssertTrue(statusScroll.waitForExistence(timeout: 10))
        // The requirement is that Status scrolls inside the window and never pushes
        // Settings out of reach, not that it is any particular number of points tall.
        // Status runs to the window's bottom edge on purpose: content clipped there is
        // the cue that there is more below.
        let settingsButton = win.buttons["uitest.openSettings"]
        XCTAssertTrue(settingsButton.waitForExistence(timeout: 10))
        XCTAssertTrue(settingsButton.isHittable, "Settings must stay reachable from Status")
        assertContained(statusScroll, in: win)
        assertContained(settingsButton, in: win)
        XCTAssertLessThanOrEqual(
            settingsButton.frame.maxX,
            statusScroll.frame.minX + 1,
            "Status content must not run under the rail"
        )
        let nextAction = win.descendants(matching: .any)["uitest.nextAction"]
        XCTAssertTrue(nextAction.waitForExistence(timeout: 10))
        XCTAssertLessThanOrEqual(
            nextAction.frame.height,
            52,
            "The nearest item on the board should remain a single compact row"
        )
        for label in expectedProgressLabels {
            let element = statusScroll.otherElements[label]
            XCTAssertTrue(
                element.waitForExistence(timeout: 10),
                "\(label) progress AX element missing"
            )
            XCTAssertEqual(element.label, label)
        }

        win.buttons["uitest.openSettings"].click()
        let keyField = win.secureTextFields["uitest.apiKeyField"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 10))
        XCTAssertEqual(keyField.label, "Torn API Key")
        XCTAssertEqual(win.buttons["uitest.saveKey"].label, "Save & Connect")
        XCTAssertEqual(win.buttons["uitest.testConnection"].label, "Re-test Key")

        let quitButton = win.buttons["uitest.quitApp"]
        XCTAssertTrue(quitButton.waitForExistence(timeout: 10),
                      "Quit MacTorn should remain visible in Settings after onboarding")
        XCTAssertTrue(quitButton.isHittable, "Quit MacTorn footer button must be hittable")
        XCTAssertEqual(quitButton.label, "Quit MacTorn")

        let settingsSections: [(id: String, title: String)] = [
            ("account", "Account"),
            ("notifications", "Alerts"),
            ("display", "Display"),
            ("modules", "Polling & Modules"),
            ("quickLinks", "Links & About"),
        ]
        for section in settingsSections {
            let button = win.buttons["settings.section.\(section.id)"]
            XCTAssertTrue(button.waitForExistence(timeout: 10))
            XCTAssertTrue(button.isHittable)
            XCTAssertEqual(button.label, section.title)
            button.click()
            assertBecomesSelected(button)
            XCTAssertTrue(
                win.descendants(matching: .any)["uitest.settingsContent.\(section.id)"]
                    .waitForExistence(timeout: 10),
                "\(section.title) should replace the current Settings section"
            )
        }
    }

    /// VoiceOver must receive the context hidden by icons, color, and unlabeled
    /// progress bars. The fixture makes every affected surface deterministic.
    func testStatusSurfacesExposeDescriptiveVoiceOverSemantics() throws {
        let app = launch(fixture: "accessibility", apiKey: "sample-ax-semantics-user")
        let win = window(app)

        win.buttons["uitest.tab.Travel"].click()
        let flightProgress = win.descendants(matching: .any)["uitest.travel.progress"]
        XCTAssertTrue(flightProgress.waitForExistence(timeout: 10))
        XCTAssertEqual(flightProgress.label, "Flight progress")
        // macOS XCUITest exposes an empty `value` for these custom SwiftUI
        // accessibility elements. Their VoiceOver values need a manual pass.

        win.buttons["uitest.tab.Attacks"].click()
        let attack = win.descendants(matching: .any)["uitest.attack.fixture-attack"]
        XCTAssertTrue(attack.waitForExistence(timeout: 10))
        XCTAssertTrue(attack.label.contains("Mugged"))
        XCTAssertTrue(attack.label.contains("outgoing attack against Fixture Opponent"))

        let incomingAttack = win.descendants(matching: .any)["uitest.attack.fixture-incoming-attack"]
        XCTAssertTrue(incomingAttack.waitForExistence(timeout: 10))
        XCTAssertTrue(incomingAttack.label.contains("Hospitalized"))
        XCTAssertTrue(incomingAttack.label.contains("incoming attack from Fixture Aggressor"))

        win.buttons["uitest.tab.Faction"].click()

        let ocProgress = win.descendants(matching: .any)["uitest.faction.ocProgress"]
        XCTAssertTrue(ocProgress.waitForExistence(timeout: 10))
        XCTAssertEqual(ocProgress.label, "Organized Crime progress")

        let warProgress = win.descendants(matching: .any)["uitest.faction.warProgress"]
        XCTAssertTrue(warProgress.waitForExistence(timeout: 10))
        XCTAssertEqual(warProgress.label, "Ranked War lead progress")
    }

    /// Sibling of `testStatusSurfacesExposeDescriptiveVoiceOverSemantics` — covers the
    /// batch-45 surfaces that test didn't reach: Battle Stats (AttacksView), Money,
    /// Properties, the Status-tab Chain card + Hospital badge + Events row, and Credits.
    /// Every one of these currently has zero accessibility modifiers, so VoiceOver
    /// reads each `Text`/icon as an unrelated fragment instead of one sentence, and
    /// colour-only meaning (rented badge, chain urgency, hospital state) never reaches
    /// non-visual users. This test pins the combined label each element MUST expose
    /// once issue #45 (and #44 for ChainView's `Color.gray`) is implemented.
    func testFinancialAndEventSurfacesExposeDescriptiveVoiceOverSemantics() throws {
        let app = launch(fixture: "accessibility", apiKey: "sample-ax-financial-user")
        let win = window(app)

        // MARK: Attacks — Battle Stats StatItem grid + Total row.
        // The accessibility fixture's fast-user JSON carries no battlestats keys, so
        // every stat decodes to its documented zero default — deterministic across
        // every poll, not just the first.
        win.buttons["uitest.tab.Attacks"].click()

        let strengthStat = win.descendants(matching: .any)["uitest.battleStats.Strength"]
        XCTAssertTrue(strengthStat.waitForExistence(timeout: 10),
                      "Each battle-stat tile must be one combined accessibility element")
        XCTAssertEqual(strengthStat.label, "Strength: 0",
                       "The stat's value must be read together with its label, not as two separate fragments")

        let totalStat = win.descendants(matching: .any)["uitest.battleStats.total"]
        XCTAssertTrue(totalStat.waitForExistence(timeout: 10))
        XCTAssertEqual(totalStat.label, "Total: 0")

        // MARK: Money — Cash card rows.
        win.buttons["uitest.tab.Money"].click()

        let cashRow = win.descendants(matching: .any)["uitest.money.cash"]
        XCTAssertTrue(cashRow.waitForExistence(timeout: 10),
                      "'On Hand' and its dollar value must combine into one sentence")
        XCTAssertEqual(cashRow.label, "On Hand: $1,000,000")

        let vaultRow = win.descendants(matching: .any)["uitest.money.vault"]
        XCTAssertTrue(vaultRow.waitForExistence(timeout: 10))
        XCTAssertEqual(vaultRow.label, "Vault: $0")

        let pointsRow = win.descendants(matching: .any)["uitest.money.points"]
        XCTAssertTrue(pointsRow.waitForExistence(timeout: 10))
        XCTAssertEqual(pointsRow.label, "Points: 10")

        let tokensRow = win.descendants(matching: .any)["uitest.money.tokens"]
        XCTAssertTrue(tokensRow.waitForExistence(timeout: 10))
        XCTAssertEqual(tokensRow.label, "Tokens: 0")

        // MARK: Properties — PropertyCard inside Money's collapsible Properties section.
        // The "rented out" badge today is colour (orange text) only; the rent countdown's
        // urgency (<=3 days => orange) is also colour-only. Both must be readable from the
        // label text alone.
        XCTAssertFalse(win.buttons["uitest.tab.Properties"].exists,
                       "Properties must no longer appear as a standalone rail tab")
        let moneyScroll = win.scrollViews["uitest.tabContent.Money"]
        let propertiesToggle = win.buttons["uitest.money.properties.toggle"]
        for _ in 0..<8 where !propertiesToggle.isHittable { moneyScroll.swipeUp() }
        XCTAssertTrue(propertiesToggle.waitForExistence(timeout: 10),
                      "Money must expose the collapsible Properties section toggle")
        propertiesToggle.click()

        let propertyCard = scrollToElement("uitest.property.9101",
                                           in: moneyScroll,
                                           within: win)
        XCTAssertTrue(propertyCard.exists,
                      "A property card must be one combined accessibility element")
        for expectedFragment in ["Property", "rented out", "$750,000", "$500,000", "200", "2 days"] {
            XCTAssertTrue(
                propertyCard.label.contains(expectedFragment),
                "Property card label '\(propertyCard.label)' must mention '\(expectedFragment)'"
            )
        }

        // MARK: Status tab — Chain card, Hospital badge, Events row.
        win.buttons["uitest.tab.Status"].click()

        let chainCard = win.descendants(matching: .any)["uitest.chain"]
        XCTAssertTrue(chainCard.waitForExistence(timeout: 10),
                      "The chain card must be one combined accessibility element")
        XCTAssertTrue(chainCard.label.contains("5/10"),
                      "Chain label '\(chainCard.label)' must state current/maximum")
        XCTAssertTrue(
            chainCard.label.lowercased().contains("warning"),
            "Chain label '\(chainCard.label)' must spell out the urgency the colour alone conveys " +
            "(fixture times out in ~150s, the orange/warning bucket)"
        )

        let hospitalBadge = win.descendants(matching: .any)["uitest.status.hospital"]
        XCTAssertTrue(hospitalBadge.waitForExistence(timeout: 10),
                      "The hospital status badge must be one combined accessibility element")
        XCTAssertTrue(
            hospitalBadge.label.localizedCaseInsensitiveContains("hospital"),
            "Hospital badge label '\(hospitalBadge.label)' must say what state the player is in"
        )

        // EventsView sits near the bottom of StatusView, outside the bounded
        // panel viewport, and XCUI cannot see what is not laid out. Scroll to it
        // the same way testAccountModulesFitAndStocksScrollInShortWindow reaches
        // the bottom of Stocks.
        let eventRow = scrollToElement("uitest.event.9002",
                                       in: win.scrollViews["uitest.tabContent.Status"],
                                       within: win)
        XCTAssertTrue(eventRow.exists,
                      "Each event row must be one combined accessibility element")
        XCTAssertTrue(
            eventRow.label.contains("You were mugged by Fixture Mugger for $500."),
            "Event row label '\(eventRow.label)' must carry the (HTML-stripped) event text"
        )

        // MARK: Credits — static rows reachable from Settings > Links & About.
        win.buttons["uitest.openSettings"].click()
        win.buttons["settings.section.quickLinks"].click()
        let settingsScroll = win.scrollViews.firstMatch
        let creditsButton = win.buttons["Credits"]
        if !creditsButton.isHittable, settingsScroll.waitForExistence(timeout: 5) {
            for _ in 0..<12 {
                settingsScroll.swipeUp()
                if creditsButton.exists && creditsButton.isHittable { break }
            }
        }
        XCTAssertTrue(creditsButton.waitForExistence(timeout: 10))
        creditsButton.click()

        // Credits is a long scrolling list in the same bounded surface.
        let creditsScroll = win.scrollViews.firstMatch

        let developerRow = scrollToElement("uitest.credits.developer", in: creditsScroll, within: win)
        XCTAssertTrue(developerRow.exists,
                      "The developer credit must be one combined accessibility element")
        XCTAssertTrue(developerRow.label.contains("bombel"))

        let factionRow = scrollToElement("uitest.credits.faction", in: creditsScroll, within: win)
        XCTAssertTrue(factionRow.exists)
        XCTAssertTrue(factionRow.label.contains("The Masters"))

        let contributorRow = scrollToElement("uitest.credits.contributor.Greeney",
                                             in: creditsScroll, within: win)
        XCTAssertTrue(contributorRow.exists,
                      "Even a contributor with no linked Torn profile needs a stable AX id")
        XCTAssertTrue(contributorRow.label.contains("Greeney"))
    }

    /// Returns the element with `identifier`, scrolling `scrollView` until it is laid
    /// out. XCUI only sees what SwiftUI has actually realised, so anything below the
    /// fold of this deliberately compact panel is invisible until scrolled to.
    private func scrollToElement(_ identifier: String,
                                 in scrollView: XCUIElement,
                                 within window: XCUIElement,
                                 maxSwipes: Int = 12) -> XCUIElement {
        let element = window.descendants(matching: .any)[identifier]
        if element.waitForExistence(timeout: 3) { return element }
        guard scrollView.waitForExistence(timeout: 5) else { return element }
        for _ in 0..<maxSwipes {
            scrollView.swipeUp()
            if element.exists { return element }
        }
        return element
    }

    /// Compact list controls must remain easy to hit, while forum state that used to
    /// live only in icons, colour and tooltips stays available without a mouse.
    func testWatchListsExposeAccessibleControlsAndForumState() throws {
        let app = launch(fixture: "watchAccessibility", apiKey: "sample-watch-a11y-user")
        let win = window(app)

        win.buttons["uitest.tab.Watchlist"].click()

        let priceAlert = win.buttons["Set price alert for Accessibility Item"]
        let removeItem = win.buttons["Remove Accessibility Item from price watch"]
        for control in [priceAlert, removeItem] {
            XCTAssertTrue(control.waitForExistence(timeout: 10))
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.width, 24)
            XCTAssertGreaterThanOrEqual(control.frame.height, 24)
        }

        win.buttons["uitest.tab.Forums"].click()

        let errorText = win.staticTexts["Fixture forum unavailable."]
        XCTAssertTrue(errorText.waitForExistence(timeout: 10),
                      "Forum errors must be visible without hovering a tooltip")
        XCTAssertTrue(
            win.descendants(matching: .any)["Error: Fixture forum unavailable."]
                .waitForExistence(timeout: 10),
            "The warning icon must expose the error to VoiceOver"
        )
        XCTAssertTrue(
            win.descendants(matching: .any)["Last checked successfully"]
                .waitForExistence(timeout: 10),
            "A successful check must not rely on a green icon alone"
        )

        let notificationsOn = win.buttons[
            "Notifications on for Unavailable forum thread. Disable notifications"
        ]
        let notificationsOff = win.buttons[
            "Notifications off for Healthy forum thread. Enable notifications"
        ]
        let removeThread = win.buttons[
            "Remove Unavailable forum thread from watched threads"
        ]
        for control in [notificationsOn, notificationsOff, removeThread] {
            XCTAssertTrue(control.waitForExistence(timeout: 10))
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.width, 24)
            XCTAssertGreaterThanOrEqual(control.frame.height, 24)
        }
    }

    // MARK: - Account isolation (T15 fixture preparation)

    /// A delayed, cancellation-ignoring response for synthetic account A must never
    /// overwrite or briefly reappear after switching to synthetic account B.
    func testAccountSwitchNeverFlashesStaleIdentity() throws {
        let app = launch(
            fixture: "accountSwitch",
            apiKey: "fixture-account-a"
        )
        let win = window(app)

        let accountA = win.staticTexts["Fixture Account A"]
        XCTAssertTrue(accountA.waitForExistence(timeout: 10), "Fixture account A should load")

        // Start the deliberately delayed second A request, then switch while it is in flight.
        win.buttons["Refresh Torn data"].click()
        win.buttons["uitest.openSettings"].click()

        let keyField = win.secureTextFields["uitest.apiKeyField"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 10))
        keyField.click()
        keyField.typeKey("a", modifierFlags: .command)
        keyField.typeText("fixture-account-b")
        win.buttons["uitest.saveKey"].click()

        // During the new account's initial load ContentView disables interaction. Wait
        // for the fixture B response, then return to Status.
        let back = win.buttons["uitest.openSettings"]
        expectation(for: NSPredicate(format: "hittable == true"), evaluatedWith: back)
        waitForExpectations(timeout: 10)
        back.click()

        let accountB = win.staticTexts["Fixture Account B"]
        XCTAssertTrue(accountB.waitForExistence(timeout: 10), "Fixture account B should load")

        // The non-cancellable A response arrives after 3 seconds. Sample beyond that
        // boundary so even a short stale-identity flash fails the test.
        let observationDeadline = Date().addingTimeInterval(4)
        while Date() < observationDeadline {
            XCTAssertFalse(accountA.exists, "Stale fixture account A flashed after switching to B")
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertTrue(accountB.exists, "Fixture account B should remain visible")
    }

    // MARK: - Error surfacing

    /// A permanent key error (Torn code 2) must surface an error in the UI, not silently
    /// leave the user on a blank screen.
    func testInvalidKeySurfacesError() throws {
        let app = launch(fixture: "invalidKey", apiKey: "sample-bad-user")
        let win = window(app)

        let error = win.descendants(matching: .any)["uitest.error"]
        XCTAssertTrue(error.waitForExistence(timeout: 15),
                      "An invalid key should surface a visible error message")

        let recovery = win.descendants(matching: .any)["uitest.moduleState.recovery"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 10),
                      "Module recovery action must remain a separate accessibility element")
        XCTAssertEqual(recovery.label, "Settings")
    }

    func testOfflineModuleExposesRetryAsSeparateAccessibilityElement() throws {
        let app = launch(
            fixture: "empty",
            apiKey: "sample-offline-user",
            online: false
        )
        let win = window(app)

        let recovery = win.descendants(matching: .any)["uitest.moduleState.recovery"]
        XCTAssertTrue(recovery.waitForExistence(timeout: 10),
                      "Retry must not be swallowed by the module status label")
        XCTAssertEqual(recovery.label, "Retry")
    }

    // MARK: - Key validation (Etap C)

    /// "Test Connection" validates the key against /key/info and reports what it unlocks.
    func testTestConnectionReportsAccess() throws {
        let app = launch(
            fixture: "full",
            apiKey: "sample-connection-user"
        )
        let win = window(app)

        // Open Settings from the signed-in footer, then run Test Connection.
        let settings = win.buttons["uitest.openSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10), "Settings button should exist")
        settings.click()

        let testButton = win.buttons["uitest.testConnection"]
        XCTAssertTrue(testButton.waitForExistence(timeout: 10), "Test Connection button should exist")
        testButton.click()

        XCTAssertTrue(win.descendants(matching: .any)["uitest.keyValidationSuccess"].waitForExistence(timeout: 15),
                      "A valid key should report its access level after Test Connection")
    }

    /// During onboarding, a single primary Connect button validates a full-access key inline
    /// and opens the Status dashboard immediately with no separate Test Connection button.
    func testOnboardingConnectValidatesAndOpensDashboard() throws {
        let app = launch(fixture: "full", apiKey: nil)
        let win = window(app)

        let keyField = win.secureTextFields["uitest.apiKeyField"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 10), "Key field should be shown at onboarding")
        XCTAssertEqual(win.buttons["uitest.saveKey"].label, "Connect")
        XCTAssertFalse(win.buttons["uitest.testConnection"].exists,
                       "First-run onboarding should show a single primary Connect button")

        keyField.click()
        keyField.typeText("sample-typed-value")
        win.buttons["uitest.saveKey"].click()

        XCTAssertTrue(win.buttons["uitest.tab.Status"].waitForExistence(timeout: 15),
                      "A valid full-access key should connect and open the Status dashboard")
    }

    /// During onboarding, an invalid key fails inline without saving or leaving Settings.
    func testOnboardingInvalidKeyRejectsWithoutSaving() throws {
        let app = launch(fixture: "invalidKey", apiKey: nil)
        let win = window(app)

        let keyField = win.secureTextFields["uitest.apiKeyField"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 10), "Key field should be shown at onboarding")
        keyField.click()
        keyField.typeText("sample-bad-value")
        win.buttons["uitest.saveKey"].click()

        XCTAssertTrue(win.descendants(matching: .any)["uitest.keyValidationFailure"].waitForExistence(timeout: 15),
                      "Invalid key should show an inline error notice")
        XCTAssertTrue(keyField.exists,
                      "Invalid key must not leave the onboarding screen")
        XCTAssertFalse(win.buttons["uitest.tab.Status"].exists,
                       "Invalid key must not open the signed-in dashboard")
    }

    /// During onboarding, a valid key with missing scopes lists unavailable modules inline
    /// and offers an explicit Connect Anyway confirmation before entering the dashboard.
    func testOnboardingLimitedKeyShowsUnavailableModulesAndConfirms() throws {
        let app = launch(fixture: "limitedKey", apiKey: nil)
        let win = window(app)

        let keyField = win.secureTextFields["uitest.apiKeyField"]
        XCTAssertTrue(keyField.waitForExistence(timeout: 10), "Key field should be shown at onboarding")
        keyField.click()
        keyField.typeText("sample-limited-value")
        win.buttons["uitest.saveKey"].click()

        XCTAssertTrue(win.descendants(matching: .any)["uitest.keyValidationSuccess"].waitForExistence(timeout: 15),
                      "Limited key should display unavailable modules inline")
        let confirmButton = win.buttons["uitest.confirmLimitedKey"]
        XCTAssertTrue(confirmButton.waitForExistence(timeout: 10),
                      "Limited key should present an inline Connect Anyway confirmation")
        XCTAssertFalse(win.buttons["uitest.tab.Status"].exists,
                       "Limited key must wait for explicit confirmation before leaving onboarding")

        confirmButton.click()
        XCTAssertTrue(win.buttons["uitest.tab.Status"].waitForExistence(timeout: 15),
                      "Confirming a limited key should open the Status dashboard")
    }

    // MARK: - Alerts settings

    /// Turning off macOS property rent banners must leave the lead-time segmented picker
    /// and tenant-lease toggle enabled and interactive because both still drive Next Up.
    func testPropertyRentLeadTimeAndTenantControlsStayEnabledWhenBannersOff() throws {
        let app = launch(fixture: "full", apiKey: "sample-property-rent-alerts-user")
        let win = window(app)

        win.buttons["uitest.openSettings"].click()
        let alertsSection = win.buttons["settings.section.notifications"]
        XCTAssertTrue(alertsSection.waitForExistence(timeout: 10))
        alertsSection.click()
        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.settingsContent.notifications"]
                .waitForExistence(timeout: 10)
        )

        let settingsScroll = win.scrollViews.firstMatch
        let rentExpiring = scrollToHittable(
            { self.toggleControl("uitest.alerts.propertyRentExpiring", in: win) },
            in: settingsScroll
        )
        XCTAssertTrue(rentExpiring.exists, "Property rent expiring toggle should exist")
        XCTAssertTrue(rentExpiring.isEnabled, "Property rent expiring toggle should be enabled")
        XCTAssertEqual(toggleBoolValue(rentExpiring), true,
                       "Property rent expiring should start enabled by default")

        rentExpiring.click()
        assertToggleValue(rentExpiring, equals: false)

        let leadDaysPicker = scrollToHittable(
            { win.radioGroups["uitest.alerts.propertyRentLeadDays"] },
            in: settingsScroll
        )
        XCTAssertTrue(leadDaysPicker.exists, "Warn before expiry segmented picker should exist")
        XCTAssertTrue(leadDaysPicker.isEnabled,
                      "Warn before expiry segmented picker must stay enabled when banners are off")
        XCTAssertEqual(leadDaysPicker.radioButtons.count, 3,
                       "Warn before expiry should expose 1d, 3d, and 7d radio segments")

        let oneDaySegment = leadDaysPicker.radioButtons.element(boundBy: 0)
        XCTAssertTrue(oneDaySegment.isEnabled, "1d segment should remain enabled")
        oneDaySegment.click()
        assertSegmentSelected(oneDaySegment)

        let includeTenants = scrollToHittable(
            { self.toggleControl("uitest.alerts.propertyRentIncludeTenants", in: win) },
            in: settingsScroll
        )
        XCTAssertTrue(includeTenants.exists, "Include rented-out properties toggle should exist")
        XCTAssertTrue(includeTenants.isEnabled,
                      "Include rented-out properties must stay enabled when banners are off")
        XCTAssertEqual(toggleBoolValue(includeTenants), false,
                       "Include rented-out properties should start off by default")

        includeTenants.click()
        assertToggleValue(includeTenants, equals: true)
    }

    private func toggleControl(_ identifier: String, in window: XCUIElement) -> XCUIElement {
        let checkBox = window.checkBoxes[identifier]
        if checkBox.exists { return checkBox }
        let toggleSwitch = window.switches[identifier]
        if toggleSwitch.exists { return toggleSwitch }
        return window.descendants(matching: .any)[identifier].firstMatch
    }

    private func scrollToHittable(_ elementProvider: () -> XCUIElement,
                                  in scrollView: XCUIElement,
                                  maxSwipes: Int = 25) -> XCUIElement {
        var element = elementProvider()
        if element.waitForExistence(timeout: 2), element.isHittable { return element }
        guard scrollView.waitForExistence(timeout: 5) else { return element }
        for _ in 0..<maxSwipes {
            scrollView.swipeUp()
            element = elementProvider()
            if element.exists && element.isHittable { return element }
        }
        return elementProvider()
    }

    private func toggleBoolValue(_ element: XCUIElement) -> Bool? {
        (element.value as? NSNumber)?.boolValue
    }

    private func assertToggleValue(_ element: XCUIElement,
                                   equals expected: Bool,
                                   file: StaticString = #filePath,
                                   line: UInt = #line) {
        let matched = XCTNSPredicateExpectation(
            predicate: NSPredicate { evaluated, _ in
                guard let el = evaluated as? XCUIElement else { return false }
                return (el.value as? NSNumber)?.boolValue == expected
            },
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [matched], timeout: 3),
            .completed,
            "\(element.identifier) should have toggle value \(expected)",
            file: file,
            line: line
        )
    }

    private func assertSegmentSelected(_ segment: XCUIElement,
                                       file: StaticString = #filePath,
                                       line: UInt = #line) {
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate { evaluated, _ in
                guard let el = evaluated as? XCUIElement else { return false }
                return el.isSelected || (el.value as? NSNumber)?.boolValue == true
            },
            object: segment
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [selected], timeout: 3),
            .completed,
            "Segmented picker option '\(segment.label)' should become selected",
            file: file,
            line: line
        )
    }

    /// Settings -> Alerts hides disabled-module alerts and extra chrome by default,
    /// exposes preset bar chips, and reveals optional module alerts once enabled
    /// in Settings -> Polling & Modules.
    func testAlertsTabSupportsBarPresetsAndModuleActivation() throws {
        let app = launch(fixture: "full", apiKey: "sample-alerts-inline-user")
        let win = window(app)

        let settings = win.buttons["uitest.openSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.click()

        let alertsTab = win.buttons["settings.section.notifications"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10))
        alertsTab.click()
        assertBecomesSelected(alertsTab)
        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.settingsContent.notifications"]
                .waitForExistence(timeout: 10)
        )

        XCTAssertFalse(
            win.buttons["uitest.alerts.quickMute.thirtyMinutes"].exists,
            "Pause alerts quick-mute chips should not appear in Settings Alerts"
        )
        XCTAssertFalse(
            win.descendants(matching: .any)["uitest.alerts.bannerSnoozeDuration"].exists,
            "Banner snooze duration picker should not appear in Settings Alerts"
        )
        XCTAssertFalse(
            win.buttons["uitest.alerts.enableLiveStocks"].exists,
            "Foreign stock restocks should not show an inline Enable button in Settings Alerts"
        )
        XCTAssertFalse(
            win.descendants(matching: .any)["uitest.alerts.foreignStockRestocks"].exists,
            "Foreign stock restocks row should stay hidden while Live foreign stocks are off"
        )
        XCTAssertFalse(
            win.buttons["uitest.alerts.enableNPCLootTimers"].exists,
            "NPC loot should not show an inline Enable button in Settings Alerts"
        )
        XCTAssertFalse(
            win.descendants(matching: .any)["uitest.alerts.npcLootLevel4"].exists,
            "NPC loot alert switches should stay hidden while NPC loot timers are off"
        )
        XCTAssertFalse(
            win.buttons["uitest.alerts.enableCompanion.trades"].exists,
            "Trade monitor should not show an inline Enable button in Settings Alerts"
        )
        XCTAssertFalse(
            win.descendants(matching: .any)["uitest.alerts.companion.trades"].exists,
            "Trade monitor alert row should stay hidden while Trade monitor is off"
        )

        let settingsScroll = win.scrollViews.firstMatch
        let lifeToggle = scrollToHittable(
            { self.toggleControl("uitest.alerts.bar.life_low.toggle", in: win) },
            in: settingsScroll
        )
        XCTAssertTrue(lifeToggle.exists, "Life low alert toggle should exist")
        let lifePreset40 = win.buttons["uitest.alerts.bar.life_low.preset.40"]
        XCTAssertFalse(lifePreset40.exists,
                       "Life low presets should stay hidden while Life low is off")
        lifeToggle.click()
        assertToggleValue(lifeToggle, equals: true)

        XCTAssertTrue(lifePreset40.waitForExistence(timeout: 10),
                      "Life low should offer a 40% preset chip once enabled")
        lifePreset40.click()
        assertBecomesSelected(lifePreset40)

        let modulesTab = win.buttons["settings.section.modules"]
        XCTAssertTrue(modulesTab.waitForExistence(timeout: 10))
        modulesTab.click()
        assertBecomesSelected(modulesTab)
        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.settingsContent.modules"]
                .waitForExistence(timeout: 10)
        )

        let modulesScroll = win.scrollViews.firstMatch
        for moduleID in [
            "uitest.modules.companion.trades",
            "uitest.modules.liveForeignStocks",
            "uitest.modules.npcLootTimers",
        ] {
            let moduleToggle = scrollToHittable(
                { self.toggleControl(moduleID, in: win) },
                in: modulesScroll
            )
            XCTAssertTrue(moduleToggle.exists, "\(moduleID) should exist in Polling & Modules")
            moduleToggle.click()
            assertToggleValue(moduleToggle, equals: true)
        }

        alertsTab.click()
        assertBecomesSelected(alertsTab)
        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.settingsContent.notifications"]
                .waitForExistence(timeout: 10)
        )

        let alertsScroll = win.scrollViews.firstMatch
        for alertID in [
            "uitest.alerts.foreignStockRestocks",
            "uitest.alerts.npcLootLevel4",
            "uitest.alerts.companion.trades",
        ] {
            let alertToggle = scrollToHittable(
                { self.toggleControl(alertID, in: win) },
                in: alertsScroll
            )
            XCTAssertTrue(alertToggle.exists, "\(alertID) should appear once its module is enabled")
            XCTAssertTrue(alertToggle.isEnabled, "\(alertID) should be interactive once its module is enabled")
        }
    }

    /// Enabling Company & job in Settings -> Polling & Modules reveals the Company
    /// director alert toggles and their accessible threshold steppers in Settings -> Alerts.
    func testCompanyAlertsModuleActivationAndThresholdSteppers() throws {
        let app = launch(fixture: "full", apiKey: "sample-company-alerts-inline-user")
        let win = window(app)

        let settings = win.buttons["uitest.openSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.click()

        let alertsTab = win.buttons["settings.section.notifications"]
        XCTAssertTrue(alertsTab.waitForExistence(timeout: 10))
        alertsTab.click()
        assertBecomesSelected(alertsTab)
        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.settingsContent.notifications"]
                .waitForExistence(timeout: 10)
        )

        XCTAssertFalse(
            win.buttons["uitest.alerts.enableCompany"].exists,
            "Company alerts should not show an inline Enable button when off"
        )
        XCTAssertFalse(
            win.descendants(matching: .any)["uitest.alerts.companyAddiction"].exists,
            "Company alert toggles should stay hidden while Company & job is off"
        )

        let modulesTab = win.buttons["settings.section.modules"]
        XCTAssertTrue(modulesTab.waitForExistence(timeout: 10))
        modulesTab.click()
        assertBecomesSelected(modulesTab)
        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.settingsContent.modules"]
                .waitForExistence(timeout: 10)
        )

        let modulesScroll = win.scrollViews.firstMatch
        let companyModuleToggle = scrollToHittable(
            { self.toggleControl("uitest.modules.companion.company", in: win) },
            in: modulesScroll
        )
        XCTAssertTrue(companyModuleToggle.exists,
                      "Company & job toggle should exist in Polling & Modules")
        companyModuleToggle.click()
        assertToggleValue(companyModuleToggle, equals: true)

        alertsTab.click()
        assertBecomesSelected(alertsTab)
        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.settingsContent.notifications"]
                .waitForExistence(timeout: 10)
        )

        let settingsScroll = win.scrollViews.firstMatch
        let companyControls: [(toggleID: String, stepperID: String)] = [
            ("uitest.alerts.companyAddiction", "uitest.alerts.companyAddiction.stepper"),
            ("uitest.alerts.companyInactive", "uitest.alerts.companyInactive.stepper"),
            ("uitest.alerts.companyLowStock", "uitest.alerts.companyLowStock.stepper"),
        ]

        for control in companyControls {
            let toggle = scrollToHittable(
                { self.toggleControl(control.toggleID, in: win) },
                in: settingsScroll
            )
            XCTAssertTrue(toggle.exists, "\(control.toggleID) should exist")
            XCTAssertTrue(toggle.isEnabled, "\(control.toggleID) should unlock after enabling Company & job")
            toggle.click()
            assertToggleValue(toggle, equals: true)

            let stepper = scrollToHittable(
                { win.descendants(matching: .any)[control.stepperID].firstMatch },
                in: settingsScroll
            )
            XCTAssertTrue(stepper.exists, "\(control.stepperID) should appear when \(control.toggleID) is enabled")
        }
    }

    /// The Company tab offers an inline Enable button when the Company module is off
    /// and dismisses the disabled notice once activated.
    func testCompanyTabInlineActivation() throws {
        let app = launch(fixture: "full", apiKey: "sample-company-tab-inline-user")
        let win = window(app)

        let companyTab = win.buttons["uitest.tab.Company"]
        XCTAssertTrue(companyTab.waitForExistence(timeout: 10), "Company tab should exist on the rail")
        companyTab.click()
        assertBecomesSelected(companyTab)

        XCTAssertTrue(
            win.descendants(matching: .any)["uitest.tabContent.Company"].waitForExistence(timeout: 10),
            "Company tab content should appear"
        )

        let enableModule = win.buttons["uitest.company.enableModule"]
        XCTAssertTrue(enableModule.waitForExistence(timeout: 10),
                      "Company tab should show an inline Enable button when the module is off")
        enableModule.click()
        assertDisappears(enableModule)
    }

    private func assertDisappears(_ element: XCUIElement,
                                  file: StaticString = #filePath,
                                  line: UInt = #line) {
        let gone = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [gone], timeout: 3),
            .completed,
            "\(element.identifier) should disappear once activated inline",
            file: file,
            line: line
        )
    }

    private func assertContained(_ element: XCUIElement,
                                 in window: XCUIElement,
                                 file: StaticString = #filePath,
                                 line: UInt = #line) {
        let tolerance: CGFloat = 1
        XCTAssertGreaterThanOrEqual(element.frame.minX, window.frame.minX - tolerance,
                                    file: file, line: line)
        XCTAssertLessThanOrEqual(element.frame.maxX, window.frame.maxX + tolerance,
                                 file: file, line: line)
    }

    private static let allModules = [
        "Status", "Travel", "Attacks", "Money", "Stocks", "Company", "Faction", "Watchlist", "Forums",
    ]

    /// All module buttons, Command Palette, and Settings are on screen, hittable, inside
    /// the window, and stacked without overlapping, with no rail overflow Commands button.
    private func assertRailFits(in window: XCUIElement,
                                file: StaticString = #filePath,
                                line: UInt = #line) {
        let rail = Self.allModules.map { window.buttons["uitest.tab.\($0)"] }
            + [
                window.buttons["uitest.openCommandPalette"],
                window.buttons["uitest.openSettings"],
            ]
        for button in rail {
            XCTAssertTrue(button.waitForExistence(timeout: 10), file: file, line: line)
            XCTAssertTrue(button.isHittable, "\(button.identifier) must be hittable", file: file, line: line)
            assertContained(button, in: window, file: file, line: line)
        }
        XCTAssertFalse(window.buttons["Commands"].exists,
                       "Rail overflow Commands button should not exist",
                       file: file, line: line)
        XCTAssertFalse(window.menuButtons["Commands"].exists,
                       "Rail overflow Commands menu should not exist",
                       file: file, line: line)
        let ordered = rail.sorted { $0.frame.minY < $1.frame.minY }
        for (upper, lower) in zip(ordered, ordered.dropFirst()) {
            XCTAssertLessThanOrEqual(upper.frame.maxY, lower.frame.minY + 1,
                                     "\(upper.identifier) overlaps \(lower.identifier)",
                                     file: file, line: line)
        }
    }

    private func assertBecomesSelected(_ element: XCUIElement,
                                       file: StaticString = #filePath,
                                       line: UInt = #line) {
        let selected = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "selected == true"),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [selected], timeout: 3),
            .completed,
            "\(element.identifier) should report selected in AX",
            file: file,
            line: line
        )
    }

    private func assertBecomesHittable(_ element: XCUIElement,
                                       file: StaticString = #filePath,
                                       line: UInt = #line) {
        let hittable = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hittable == true"),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [hittable], timeout: 5),
            .completed,
            "\(element.identifier) should scroll into view and become hittable",
            file: file,
            line: line
        )
    }
}
