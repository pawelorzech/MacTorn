import XCTest
@testable import MacTorn

final class CommandPaletteEngineTests: XCTestCase {
    private let engine = CommandPaletteEngine()

    private func sampleInput(
        hasAPIKey: Bool = true,
        boosterTarget: BoosterCooldownTarget = .boosters
    ) -> CommandPaletteInput {
        let now = 1_700_000_000
        return CommandPaletteInput(
            hasAPIKey: hasAPIKey,
            upcomingEvents: [
                NextEvent(category: .energy, title: "Energy full", fireAt: now + 900, eta: 900),
                NextEvent(category: .booster, title: "Booster ready", fireAt: now + 1085, eta: 1085),
                NextEvent(category: .racing, title: "Race finishes", fireAt: now + 90_000, eta: 90_000),
            ],
            readyItems: [
                CommandPaletteReadyItem(id: "drug", title: "Drug", spoken: "Use Drug", url: TornLink.drugItems),
                CommandPaletteReadyItem(id: "refills", title: "Refills", spoken: "Claim refills", url: TornLink.points),
            ],
            quickLinks: [
                KeyboardShortcut(id: "gym", name: "Gym", url: TornLink.gym.absoluteString, keyEquivalent: "g", modifiers: ["command", "shift"]),
                KeyboardShortcut(id: "invalid", name: "Bad Link", url: "javascript:alert(1)", keyEquivalent: "", modifiers: []),
                KeyboardShortcut(id: "tri_hub", name: "TRI Hub", url: QuickLinks.triHubURL.absoluteString, keyEquivalent: "", modifiers: []),
            ],
            boosterTarget: boosterTarget
        )
    }

    // MARK: - Catalog & Empty Query

    func testEmptyQueryIndexesAllModulesSettingsTimersReadyQuickLinksAndCommands() {
        let catalog = engine.items(from: sampleInput())
        let results = engine.search(query: "", in: catalog)

        XCTAssertEqual(results, catalog)

        // All 9 AppTab modules with Cmd+1..Cmd+9 hints plus the Properties entry under Money.
        let moduleItems = results.filter { $0.section == .modules }
        let tabModuleItems = moduleItems.filter { $0.id != "module.properties" }
        XCTAssertEqual(tabModuleItems.count, AppTab.allCases.count)
        XCTAssertEqual(tabModuleItems.map(\.title), AppTab.inNavigationOrder.map(\.rawValue))
        XCTAssertEqual(tabModuleItems.map(\.shortcutHint), (1...9).map { "Cmd+\($0)" })
        XCTAssertEqual(tabModuleItems.map(\.subtitle), AppTab.inNavigationOrder.map(\.group.rawValue))

        let propertiesItem = moduleItems.first { $0.id == "module.properties" }
        XCTAssertEqual(propertiesItem?.title, "Properties")
        XCTAssertEqual(propertiesItem?.subtitle, "Money · Account")
        XCTAssertNil(propertiesItem?.shortcutHint)
        XCTAssertEqual(propertiesItem?.action, .openMoneyProperties)

        let propertiesSearch = engine.search(query: "Properties", in: catalog)
        XCTAssertEqual(propertiesSearch.first?.id, "module.properties")
        XCTAssertEqual(propertiesSearch.first?.action, .openMoneyProperties)

        // All 5 Settings sections.
        let settingsItems = results.filter { $0.section == .settings }
        XCTAssertEqual(settingsItems.count, SettingsSection.allCases.count)
        XCTAssertEqual(settingsItems.map(\.title), SettingsSection.allCases.map(\.title))

        // Active Ready now items.
        let readyItems = results.filter { $0.section == .readyNow }
        XCTAssertEqual(readyItems.map(\.title), ["Drug", "Refills"])

        // Active upcoming Next up timers.
        let nextUpItems = results.filter { $0.section == .nextUp }
        XCTAssertEqual(nextUpItems.map(\.title), ["Energy full", "Booster ready", "Race finishes"])
        XCTAssertEqual(nextUpItems.first?.action, .openURL(TornLink.gym))

        // Only valid web Quick Links are indexed (invalid scheme filtered out).
        let quickLinkItems = results.filter { $0.section == .quickLinks }
        XCTAssertEqual(quickLinkItems.map(\.title), ["Gym", "TRI Hub"])

        // Core commands: Refresh, Settings, Quit.
        let commandItems = results.filter { $0.section == .commands }
        XCTAssertEqual(commandItems.map(\.action), [.refresh, .openSettings(nil), .quit])
    }

    func testAlcoholBoosterPreferenceUpdatesBoosterItemTitleAndURL() {
        let catalog = engine.items(from: sampleInput(boosterTarget: .alcohol))
        let boosterItem = catalog.first { $0.id == "nextUp.booster" }

        XCTAssertEqual(boosterItem?.title, "Alcohol ready")
        XCTAssertEqual(boosterItem?.subtitle, "Open Items")
        XCTAssertEqual(boosterItem?.action, .openURL(TornLink.alcoholItems))
    }

    // MARK: - First-Run Filtering

    func testFirstRunWithoutAPIKeyOnlyShowsAccountSettingsAndQuit() {
        let catalog = engine.items(from: sampleInput(hasAPIKey: false))

        XCTAssertEqual(catalog.count, 2)
        XCTAssertEqual(catalog[0].action, .openSettings(.account))
        XCTAssertEqual(catalog[1].action, .quit)

        // Searching for modules or timers yields no results before setup.
        XCTAssertTrue(engine.search(query: "stocks", in: catalog).isEmpty)
        XCTAssertTrue(engine.search(query: "energy", in: catalog).isEmpty)

        // Searching for Account or Quit works before setup.
        XCTAssertEqual(engine.search(query: "acc", in: catalog).map(\.action), [.openSettings(.account)])
        XCTAssertEqual(engine.search(query: "quit", in: catalog).map(\.action), [.quit])
    }

    // MARK: - Ranking & No-Match Queries

    func testPrefixMatchRanksStrictlyAboveSubstringMatchCaseInsensitively() {
        let catalog = engine.items(from: sampleInput())

        // "ST" matches "Status" and "Stocks" by prefix (tier 1), and "Watchlist" by substring (tier 3).
        let results = engine.search(query: "ST", in: catalog)
        let moduleTitles = results.filter { $0.section == .modules }.map(\.title)

        XCTAssertEqual(moduleTitles, ["Status", "Stocks", "Watchlist"])

        // "al" with alcohol booster target matches "Alerts" and "Alcohol ready" by prefix.
        let alcoholCatalog = engine.items(from: sampleInput(boosterTarget: .alcohol))
        let alResults = engine.search(query: "al", in: alcoholCatalog)
        XCTAssertTrue(alResults.prefix(2).map(\.title).contains("Alcohol ready"))
        XCTAssertTrue(alResults.prefix(2).map(\.title).contains("Alerts"))
    }

    func testNoMatchQueryReturnsEmptyAndCorrectAnnouncement() {
        let catalog = engine.items(from: sampleInput())
        let results = engine.search(query: "zzzz-no-match", in: catalog)

        XCTAssertTrue(results.isEmpty)
        XCTAssertTrue(engine.grouped(results).isEmpty)
        XCTAssertEqual(CommandPaletteEngine.resultCountAnnouncement(for: 0), "No matching commands")
        XCTAssertEqual(CommandPaletteEngine.resultCountAnnouncement(for: 1), "1 matching command")
        XCTAssertEqual(CommandPaletteEngine.resultCountAnnouncement(for: 4), "4 matching commands")
    }

    func testGroupedPreservesFlatSearchOrderContiguously() {
        let catalog = engine.items(from: sampleInput())
        let results = engine.search(query: "re", in: catalog)
        let groups = engine.grouped(results)

        XCTAssertEqual(groups.flatMap(\.items), results)
        XCTAssertEqual(Set(groups.map(\.section)).count, groups.count)
    }

    // MARK: - Command Contract & Navigation State

    func testCommandPaletteCommandUsesCmdK() {
        XCTAssertEqual(MacTornCommand.commandPalette.keyEquivalent, "k")
        XCTAssertEqual(MacTornCommand.commandPalette.id, "commandPalette")
        XCTAssertNil(MacTornCommand.commandPalette.tab)
    }

    func testDismissingCommandPaletteDoesNotDismissSettingsUnderneath() {
        let navigation = AppNavigationState()
        navigation.showSettings(.notifications)
        navigation.showCommandPalette()

        XCTAssertTrue(navigation.isShowingSettings)
        XCTAssertTrue(navigation.isShowingCommandPalette)

        XCTAssertTrue(navigation.dismissCommandPalette())
        XCTAssertFalse(navigation.isShowingCommandPalette)
        XCTAssertTrue(navigation.isShowingSettings, "Dismissing the command palette must keep Settings open underneath")
        XCTAssertEqual(navigation.settingsSection, .notifications)

        // Second dismiss returns false when already closed.
        XCTAssertFalse(navigation.dismissCommandPalette())
    }

    // MARK: - Virus Destination Alignment

    func testVirusTimerUsesComputerDestinationAndSubtitle() {
        let now = 1_700_000_000
        let input = CommandPaletteInput(
            hasAPIKey: true,
            upcomingEvents: [
                NextEvent(category: .virus, title: "Virus ready", fireAt: now + 3_600, eta: 3_600),
            ]
        )
        let catalog = engine.items(from: input)
        let virusItem = catalog.first { $0.id == "nextUp.virus" }

        XCTAssertEqual(virusItem?.title, "Virus ready")
        XCTAssertEqual(virusItem?.subtitle, "Open Computer")
        XCTAssertEqual(virusItem?.action, .openURL(TornLink.computer))
    }

    // MARK: - ID-Based Selection Stability (Deadline & Poll Regressions)

    func testSelectedCommandResolvesByIDWhenEarlierTimerExpiresBeforeReturn() throws {
        let nextActionEngine = NextActionEngine()
        let t0 = 1_700_000_000

        var beforeSnapshot = NextActionSnapshot(now: t0)
        beforeSnapshot.energyFullAt = t0 + 10
        beforeSnapshot.educationEndsAt = t0 + 600
        let beforeResults = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: nextActionEngine.events(from: beforeSnapshot)
            )
        )

        // Highlight "Course complete" (nextUp.education), which sits right after "Energy full".
        var selection = CommandPaletteSelectionState()
        selection.reset(with: beforeResults)
        let educationIndex = try XCTUnwrap(beforeResults.firstIndex { $0.id == "nextUp.education" })
        for _ in 0..<educationIndex {
            selection.moveSelection(by: 1)
        }
        XCTAssertEqual(selection.selectedID, "nextUp.education")

        // Advance time past the energy deadline so NextActionEngine drops energy and shifts rows up.
        var afterSnapshot = beforeSnapshot
        afterSnapshot.now = t0 + 10
        let afterResults = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: nextActionEngine.events(from: afterSnapshot)
            )
        )
        XCTAssertNil(afterResults.first { $0.id == "nextUp.energy" })
        XCTAssertEqual(afterResults.firstIndex { $0.id == "nextUp.education" }, educationIndex - 1)
        // Old positional index now holds a different row (e.g. a Settings section).
        XCTAssertNotEqual(afterResults[educationIndex].id, "nextUp.education")

        // Pressing Return resolves by ID and activates Course complete, not the shifted row.
        let activated = selection.resolveSelectedForActivation(in: afterResults)
        XCTAssertEqual(activated?.id, "nextUp.education")
        XCTAssertEqual(activated?.action, .openURL(TornLink.education))
    }

    func testVanishedSelectedTimerRequiresReselectionAndNeverExecutesShiftedCommand() {
        let nextActionEngine = NextActionEngine()
        let t0 = 1_700_000_000

        // Filter query "u" matches "Energy full" (title substring) and "Quit MacTorn" (title substring)
        // — simulate a tight list where the selected timer sits right above Quit.
        var beforeSnapshot = NextActionSnapshot(now: t0)
        beforeSnapshot.energyFullAt = t0 + 5
        let beforeItems = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: nextActionEngine.events(from: beforeSnapshot)
            )
        )
        let tightBefore = beforeItems.filter { $0.id == "nextUp.energy" || $0.id == "command.quit" }
        XCTAssertEqual(tightBefore.map(\.id), ["nextUp.energy", "command.quit"])

        var selection = CommandPaletteSelectionState()
        selection.reset(with: tightBefore)
        XCTAssertEqual(selection.selectedID, "nextUp.energy")

        // Deadline passes before Return: NextActionEngine drops energy, leaving Quit at index 0.
        var afterSnapshot = beforeSnapshot
        afterSnapshot.now = t0 + 5
        let afterItems = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: nextActionEngine.events(from: afterSnapshot)
            )
        )
        let tightAfter = afterItems.filter { $0.id == "nextUp.energy" || $0.id == "command.quit" }
        XCTAssertEqual(tightAfter.map(\.id), ["command.quit"])

        // Return must NOT activate Quit; selection clears and requires explicit reselection.
        XCTAssertNil(selection.resolveSelectedForActivation(in: tightAfter))
        XCTAssertNil(selection.selectedID)
        XCTAssertEqual(selection.displayedItems, tightAfter)

        // A second Return while unselected still does nothing.
        XCTAssertNil(selection.resolveSelectedForActivation(in: tightAfter))

        // Explicitly pressing Down reselects the remaining command, after which Return works.
        selection.moveSelection(by: 1)
        XCTAssertEqual(selection.selectedID, "command.quit")
        XCTAssertEqual(selection.resolveSelectedForActivation(in: tightAfter)?.action, .quit)
    }

    func testBackgroundPollInsertingEarlierRowsPreservesSelectedCommandID() throws {
        let now = 1_700_000_000
        let beforeResults = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: [
                    NextEvent(category: .energy, title: "Energy full", fireAt: now + 900, eta: 900),
                ]
            )
        )

        var selection = CommandPaletteSelectionState()
        selection.reset(with: beforeResults)
        let accountIndex = try XCTUnwrap(beforeResults.firstIndex { $0.id == "settings.account" })
        for _ in 0..<accountIndex {
            selection.moveSelection(by: 1)
        }
        XCTAssertEqual(selection.selectedID, "settings.account")

        // Background poll adds new Ready Now and Next Up rows earlier in the list.
        let afterPollResults = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: [
                    NextEvent(category: .drug, title: "Drug ready", fireAt: now + 120, eta: 120),
                    NextEvent(category: .energy, title: "Energy full", fireAt: now + 900, eta: 900),
                ],
                readyItems: [
                    CommandPaletteReadyItem(id: "refills", title: "Refills", spoken: "Claim refills", url: TornLink.points),
                ]
            )
        )
        XCTAssertGreaterThan(
            try XCTUnwrap(afterPollResults.firstIndex { $0.id == "settings.account" }),
            accountIndex
        )

        selection.reconcile(with: afterPollResults)
        XCTAssertEqual(selection.selectedID, "settings.account")
        XCTAssertEqual(selection.selectedItem?.action, .openSettings(.account))
        XCTAssertEqual(
            selection.resolveSelectedForActivation(in: afterPollResults)?.action,
            .openSettings(.account)
        )
    }

    // MARK: - Unified Module-Backed Timer Routing

    func testModuleBackedNextUpTimersRouteToInAppTabsMatchingNextUpDestination() throws {
        let now = 1_700_000_000
        let expectedTabs: [(NextActionCategory, AppTab)] = [
            (.travel, .travel),
            (.organizedCrime, .faction),
            (.cityBank, .money),
            (.stockBonus, .stocks),
            (.chain, .faction),
        ]

        let allCategories = expectedTabs.map(\.0) + [.propertyRent]
        let events = allCategories.enumerated().map { idx, category in
            NextEvent(
                category: category,
                title: category.label,
                fireAt: now + 600 + (idx * 60),
                eta: 600 + (idx * 60)
            )
        }
        let catalog = engine.items(from: CommandPaletteInput(hasAPIKey: true, upcomingEvents: events))

        for (category, expectedTab) in expectedTabs {
            let item = try XCTUnwrap(
                catalog.first { $0.id == "nextUp.\(category.rawValue)" },
                "Missing Next up item for \(category)"
            )
            XCTAssertEqual(item.action, .selectTab(expectedTab), "Unexpected action for \(category)")
            XCTAssertFalse(item.isExternalLink, "Module-backed timer \(category) must not be an external link")
            XCTAssertEqual(item.subtitle, "Open \(expectedTab.rawValue) tab")
            XCTAssertEqual(
                CommandPaletteEngine.accessibilityHint(for: item),
                "Opens \(expectedTab.rawValue) tab in MacTorn"
            )

            // Confirm parity with shared NextUpDestination resolver.
            let destination = try XCTUnwrap(NextUpDestination.resolve(for: category))
            XCTAssertEqual(destination.action(hasNavigation: true), .selectTab(expectedTab))
        }

        let propertyRentItem = try XCTUnwrap(catalog.first { $0.id == "nextUp.propertyRent" })
        XCTAssertEqual(propertyRentItem.action, .openMoneyProperties)
        XCTAssertFalse(propertyRentItem.isExternalLink)
        XCTAssertEqual(propertyRentItem.subtitle, "Open Properties in Money")
        XCTAssertEqual(
            CommandPaletteEngine.accessibilityHint(for: propertyRentItem),
            "Opens Properties in Money tab in MacTorn"
        )
        let propertyDestination = try XCTUnwrap(NextUpDestination.resolve(for: .propertyRent))
        XCTAssertEqual(propertyDestination.action(hasNavigation: true), .selectMoneyProperties)

        // Searching "bank" and "travel" surfaces the corresponding in-app Next up timers.
        let bankResults = engine.search(query: "bank", in: catalog)
        XCTAssertTrue(bankResults.contains { $0.id == "nextUp.cityBank" && $0.action == .selectTab(.money) })

        let travelResults = engine.search(query: "travel", in: catalog)
        XCTAssertTrue(travelResults.contains { $0.id == "nextUp.travel" && $0.action == .selectTab(.travel) })
    }

    func testWebOnlyNextUpTimersRemainExternalBrowserLinks() throws {
        let now = 1_700_000_000
        let events = [
            NextEvent(category: .energy, title: "Energy full", fireAt: now + 300, eta: 300),
            NextEvent(category: .virus, title: "Virus ready", fireAt: now + 600, eta: 600),
            NextEvent(category: .npcLoot, title: "Duke loot", fireAt: now + 900, eta: 900, targetNPCID: 4),
        ]
        let catalog = engine.items(from: CommandPaletteInput(hasAPIKey: true, upcomingEvents: events))

        let energy = try XCTUnwrap(catalog.first { $0.id == "nextUp.energy" })
        XCTAssertTrue(energy.isExternalLink)
        XCTAssertEqual(energy.action, .openURL(TornLink.gym))
        XCTAssertEqual(CommandPaletteEngine.accessibilityHint(for: energy), "Opens in your browser")

        let virus = try XCTUnwrap(catalog.first { $0.id == "nextUp.virus" })
        XCTAssertTrue(virus.isExternalLink)
        XCTAssertEqual(virus.action, .openURL(TornLink.computer))

        let npc = try XCTUnwrap(catalog.first { $0.id == "nextUp.npcLoot" })
        XCTAssertTrue(npc.isExternalLink)
        XCTAssertEqual(npc.action, .openURL(TornLink.attack(4)))
    }

    // MARK: - VoiceOver Announcements & Expired Selection Feedback

    func testSelectionAnnouncementIncludesTitleDetailDestinationHintAndPosition() throws {
        let now = 1_700_000_000
        let catalog = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: [
                    NextEvent(category: .travel, title: "Landing", fireAt: now + 300, eta: 300),
                    NextEvent(category: .energy, title: "Energy full", fireAt: now + 900, eta: 900),
                ]
            )
        )

        let travelItem = try XCTUnwrap(catalog.first { $0.id == "nextUp.travel" })
        let travelAnnouncement = CommandPaletteEngine.selectionAnnouncement(for: travelItem, index: 0, total: 2)
        XCTAssertTrue(travelAnnouncement.contains("Landing"))
        XCTAssertTrue(travelAnnouncement.contains("Open Travel tab"))
        XCTAssertTrue(travelAnnouncement.contains("Opens Travel tab in MacTorn"))
        XCTAssertTrue(travelAnnouncement.contains("1 of 2"))

        let energyItem = try XCTUnwrap(catalog.first { $0.id == "nextUp.energy" })
        let energyAnnouncement = CommandPaletteEngine.selectionAnnouncement(for: energyItem, index: 1, total: 2)
        XCTAssertTrue(energyAnnouncement.contains("Energy full"))
        XCTAssertTrue(energyAnnouncement.contains("Open Gym"))
        XCTAssertTrue(energyAnnouncement.contains("Opens in your browser"))
        XCTAssertTrue(energyAnnouncement.contains("2 of 2"))
    }

    func testExpiredSelectionAnnouncementAndStateTracking() {
        let now = 1_700_000_000
        let before = engine.items(
            from: CommandPaletteInput(
                hasAPIKey: true,
                upcomingEvents: [
                    NextEvent(category: .energy, title: "Energy full", fireAt: now + 5, eta: 5),
                ]
            )
        ).filter { $0.id == "nextUp.energy" || $0.id == "command.quit" }
        let after = before.filter { $0.id == "command.quit" }

        // Path 1: reconcile(with:) detects expired timer and records its title.
        var selection = CommandPaletteSelectionState()
        selection.reset(with: before)
        XCTAssertFalse(selection.reconcile(with: before))
        XCTAssertNil(selection.expiredItemTitle)

        XCTAssertTrue(selection.reconcile(with: after))
        XCTAssertNil(selection.selectedID)
        XCTAssertEqual(selection.expiredItemTitle, "Energy full")

        let noticeWithRemaining = CommandPaletteEngine.expiredSelectionAnnouncement(
            expiredTitle: selection.expiredItemTitle,
            remainingCount: after.count
        )
        XCTAssertEqual(noticeWithRemaining, "Energy full expired. Press Down to select another command.")

        let noticeEmpty = CommandPaletteEngine.expiredSelectionAnnouncement(
            expiredTitle: nil,
            remainingCount: 0
        )
        XCTAssertEqual(noticeEmpty, "Selected timer expired. No matching commands remain.")

        // Pressing Down clears expiredItemTitle and selects the remaining item.
        selection.moveSelection(by: 1)
        XCTAssertNil(selection.expiredItemTitle)
        XCTAssertEqual(selection.selectedID, "command.quit")

        // Path 2: resolveSelectedForActivation(in:) records expiredItemTitle when timer vanishes right before Return.
        selection.reset(with: before)
        XCTAssertNil(selection.resolveSelectedForActivation(in: after))
        XCTAssertNil(selection.selectedID)
        XCTAssertEqual(selection.expiredItemTitle, "Energy full")
    }

    func testPointerActivationValidatesByIDAgainstFreshResults() throws {
        // Initial snapshot: alerts enabled and temporarily muted, so Resume alerts + Quick Mute are present.
        let mutedCatalog = engine.items(
            from: CommandPaletteInput(hasAPIKey: true, alertsEnabled: true, isAlertsTemporarilyMuted: true)
        )
        var selection = CommandPaletteSelectionState()
        selection.reset(with: mutedCatalog)
        XCTAssertEqual(selection.selectedID, mutedCatalog.first?.id)

        // 1. Clicking a non-highlighted row that is still valid resolves the fresh item by ID.
        let mute30ID = "command.alerts.mute.\(QuickMutePreset.thirtyMinutes.id)"
        let resolvedMute = selection.resolveForActivation(id: mute30ID, in: mutedCatalog)
        XCTAssertEqual(resolvedMute?.id, mute30ID)
        XCTAssertEqual(resolvedMute?.action, .muteAlerts(.thirtyMinutes))
        XCTAssertEqual(selection.selectedID, mute30ID)
        XCTAssertNil(selection.expiredItemTitle)

        // 2. Another window unmutes alerts: clicking stale "Resume alerts" must NOT execute.
        selection.reset(with: mutedCatalog)
        let unmutedCatalog = engine.items(
            from: CommandPaletteInput(hasAPIKey: true, alertsEnabled: true, isAlertsTemporarilyMuted: false)
        )
        XCTAssertNil(selection.resolveForActivation(id: "command.alerts.resume", in: unmutedCatalog))
        XCTAssertNil(selection.selectedID)
        XCTAssertEqual(selection.displayedItems, unmutedCatalog)
        XCTAssertEqual(selection.expiredItemTitle, "Resume alerts")

        // 3. Another window disables master alerts: clicking stale Quick Mute must NOT execute.
        selection.reset(with: unmutedCatalog)
        let disabledCatalog = engine.items(
            from: CommandPaletteInput(hasAPIKey: true, alertsEnabled: false, isAlertsTemporarilyMuted: false)
        )
        XCTAssertNil(selection.resolveForActivation(id: mute30ID, in: disabledCatalog))
        XCTAssertNil(selection.selectedID)
        XCTAssertEqual(selection.displayedItems, disabledCatalog)
        XCTAssertEqual(selection.expiredItemTitle, QuickMutePreset.thirtyMinutes.menuTitle)

        // 4. Before initial sync (hasSynced == false), pointer activation validates against liveResults.
        var unsynced = CommandPaletteSelectionState()
        let unsyncedMatch = try XCTUnwrap(unsynced.resolveForActivation(id: "command.refresh", in: disabledCatalog))
        XCTAssertEqual(unsyncedMatch.action, .refresh)
        XCTAssertTrue(unsynced.hasSynced)
        XCTAssertEqual(unsynced.selectedID, "command.refresh")

        var unsyncedStale = CommandPaletteSelectionState()
        XCTAssertNil(unsyncedStale.resolveForActivation(id: "command.alerts.resume", in: disabledCatalog))
        XCTAssertTrue(unsyncedStale.hasSynced)
        XCTAssertNil(unsyncedStale.selectedID)
    }

    // MARK: - Quick Mute, Resume Alerts & Settings Keywords

    func testQuickMuteAndResumeAlertsCommandsRespectSetupAndMasterToggle() {
        // Alerts enabled, not currently muted: Quick Mute presets indexed, Resume alerts omitted.
        let enabledCatalog = engine.items(
            from: CommandPaletteInput(hasAPIKey: true, alertsEnabled: true, isAlertsTemporarilyMuted: false)
        )
        let mute30 = engine.search(query: "mute 30", in: enabledCatalog)
        XCTAssertEqual(mute30.first?.action, .muteAlerts(.thirtyMinutes))
        XCTAssertEqual(mute30.first?.title, QuickMutePreset.thirtyMinutes.menuTitle)
        XCTAssertFalse(enabledCatalog.contains { $0.action == .resumeAlerts })
        for preset in QuickMutePreset.allCases {
            XCTAssertTrue(enabledCatalog.contains { $0.action == .muteAlerts(preset) })
        }

        // Alerts enabled and temporarily muted: Resume alerts indexed and searchable.
        let mutedCatalog = engine.items(
            from: CommandPaletteInput(hasAPIKey: true, alertsEnabled: true, isAlertsTemporarilyMuted: true)
        )
        let resumeResults = engine.search(query: "resume", in: mutedCatalog)
        XCTAssertEqual(resumeResults.first?.action, .resumeAlerts)
        XCTAssertEqual(resumeResults.first?.title, "Resume alerts")

        // Alerts master toggle disabled: hide Quick Mute and Resume alerts.
        let disabledCatalog = engine.items(
            from: CommandPaletteInput(hasAPIKey: true, alertsEnabled: false, isAlertsTemporarilyMuted: true)
        )
        XCTAssertFalse(disabledCatalog.contains {
            if case .muteAlerts = $0.action { return true }
            return $0.action == .resumeAlerts
        })

        // Before API key setup: hide Quick Mute and Resume alerts even if alertsEnabled is true.
        let firstRunCatalog = engine.items(
            from: CommandPaletteInput(hasAPIKey: false, alertsEnabled: true, isAlertsTemporarilyMuted: true)
        )
        XCTAssertEqual(firstRunCatalog.map(\.action), [.openSettings(.account), .quit])
    }

    func testSettingsKeywordsMatchBackupRestoreQuietHoursAndCompany() {
        let catalog = engine.items(from: CommandPaletteInput(hasAPIKey: true, alertsEnabled: true))

        for query in ["backup", "restore", "export", "import", "json", "privacy"] {
            let results = engine.search(query: query, in: catalog)
            XCTAssertEqual(
                results.first?.action,
                .openSettings(.account),
                "Expected Account settings at top for query '\(query)'"
            )
        }

        for query in ["quiet", "quiet hours", "pause", "snooze"] {
            let results = engine.search(query: query, in: catalog)
            XCTAssertTrue(
                results.contains { $0.action == .openSettings(.notifications) },
                "Expected Alerts settings for query '\(query)'"
            )
        }

        let quietHoursResults = engine.search(query: "quiet hours", in: catalog)
        XCTAssertEqual(quietHoursResults.first?.action, .openSettings(.notifications))

        let companyResults = engine.search(query: "company", in: catalog)
        XCTAssertTrue(companyResults.contains { $0.action == .selectTab(.company) })
        XCTAssertTrue(companyResults.contains { $0.action == .openSettings(.notifications) })
    }

    // MARK: - Indexed Search Tokens & Six-Tier Ranking Parity

    func testPrecomputedSearchTokensMatchAllSixRankingTiersAndTieBreaking() {
        let items: [CommandPaletteItem] = [
            // Tier 5: secondary substring match ("alpha" inside subtitle/keyword)
            CommandPaletteItem(
                id: "tier5",
                section: .quickLinks,
                title: "Zeta",
                subtitle: "Contains prealpha value",
                keywords: ["myalpha"],
                systemImage: "link",
                action: .refresh
            ),
            // Tier 4: secondary prefix match ("alpha" prefix in keyword)
            CommandPaletteItem(
                id: "tier4",
                section: .quickLinks,
                title: "Epsilon",
                subtitle: "Other",
                keywords: ["AlphaKey"],
                systemImage: "link",
                action: .refresh
            ),
            // Tier 3: title substring match ("alpha" inside title)
            CommandPaletteItem(
                id: "tier3",
                section: .quickLinks,
                title: "Prealpha Item",
                subtitle: nil,
                keywords: [],
                systemImage: "link",
                action: .refresh
            ),
            // Tier 2: word-boundary prefix match within title ("alpha" starts second word)
            CommandPaletteItem(
                id: "tier2",
                section: .quickLinks,
                title: "Open Alpha-Beta",
                subtitle: nil,
                keywords: [],
                systemImage: "link",
                action: .refresh
            ),
            // Tier 1: title prefix match ("alpha" starts title)
            CommandPaletteItem(
                id: "tier1b",
                section: .quickLinks,
                title: "Alphabet",
                subtitle: nil,
                keywords: [],
                systemImage: "link",
                action: .refresh
            ),
            // Tier 1 tie: deterministic catalog order preserved after tier1b
            CommandPaletteItem(
                id: "tier1a",
                section: .quickLinks,
                title: "Alpha Tools",
                subtitle: nil,
                keywords: [],
                systemImage: "link",
                action: .refresh
            ),
            // Tier 0: exact case-insensitive title match
            CommandPaletteItem(
                id: "tier0",
                section: .quickLinks,
                title: "AlPhA",
                subtitle: nil,
                keywords: [],
                systemImage: "link",
                action: .refresh
            ),
            // Non-matching item
            CommandPaletteItem(
                id: "nomatch",
                section: .quickLinks,
                title: "Omega",
                subtitle: "Unrelated",
                keywords: ["beta"],
                systemImage: "link",
                action: .refresh
            ),
        ]

        let results = engine.search(query: "  ALPHA ", in: items)
        XCTAssertEqual(
            results.map(\.id),
            ["tier0", "tier1b", "tier1a", "tier2", "tier3", "tier4", "tier5"]
        )

        // Verify precomputed tokens are populated once on construction.
        let tier2Item = items.first { $0.id == "tier2" }
        XCTAssertEqual(tier2Item?.lowercasedTitle, "open alpha-beta")
        XCTAssertEqual(tier2Item?.lowercasedTitleWords, ["open", "alpha", "beta"])

        let tier4Item = items.first { $0.id == "tier4" }
        XCTAssertEqual(tier4Item?.lowercasedSecondaryTokens, ["other", "alphakey"])
    }

    func testSectionOrderingTracksMinimumScoreAndBreaksTiesByDefaultOrder() {
        let items: [CommandPaletteItem] = [
            // Modules (defaultOrder 0): tier 3 substring match
            CommandPaletteItem(
                id: "mod.sub",
                section: .modules,
                title: "MyVault",
                systemImage: "house",
                action: .selectTab(.money)
            ),
            // Commands (defaultOrder 5): tier 0 exact match -> must rank first
            CommandPaletteItem(
                id: "cmd.exact",
                section: .commands,
                title: "Vault",
                systemImage: "power",
                action: .refresh
            ),
            // Settings (defaultOrder 3): tier 1 prefix match -> second
            CommandPaletteItem(
                id: "set.prefix",
                section: .settings,
                title: "Vaulting",
                systemImage: "gear",
                action: .openSettings(.account)
            ),
            // Quick Links (defaultOrder 4): tier 1 prefix match -> third (after Settings by defaultOrder)
            CommandPaletteItem(
                id: "ql.prefix",
                section: .quickLinks,
                title: "Vaulted",
                systemImage: "link",
                action: .openURL(TornLink.gym)
            ),
        ]

        let results = engine.search(query: "vault", in: items)
        XCTAssertEqual(
            results.map(\.id),
            ["cmd.exact", "set.prefix", "ql.prefix", "mod.sub"]
        )
    }

    // MARK: - Linear Section Grouping

    func testGroupedScalesLinearlyAndPreservesOrderOnLargeCatalogs() {
        func makeLargeItems(count: Int) -> [CommandPaletteItem] {
            let sections: [CommandPaletteSection] = [.modules, .readyNow, .nextUp, .settings, .quickLinks, .commands]
            let perSection = max(1, count / sections.count)
            var result: [CommandPaletteItem] = []
            result.reserveCapacity(count)
            for idx in 0..<count {
                let section = sections[min(idx / perSection, sections.count - 1)]
                result.append(
                    CommandPaletteItem(
                        id: "item.\(idx)",
                        section: section,
                        title: "Command \(idx)",
                        subtitle: section.rawValue,
                        keywords: ["kw\(idx)"],
                        systemImage: "link",
                        action: .refresh
                    )
                )
            }
            return result
        }

        let smallItems = makeLargeItems(count: 200)
        let smallGroups = engine.grouped(smallItems)
        XCTAssertEqual(smallGroups.flatMap(\.items), smallItems)
        XCTAssertEqual(smallGroups.count, CommandPaletteSection.allCases.count)

        let largeItems = makeLargeItems(count: 2_000)
        let largeStart = ContinuousClock.now
        let largeGroups = engine.grouped(largeItems)
        let largeElapsed = largeStart.duration(to: .now)

        XCTAssertEqual(largeGroups.flatMap(\.items), largeItems)
        XCTAssertEqual(largeGroups.count, CommandPaletteSection.allCases.count)
        // Linear O(n) grouping of 2,000 items should complete in well under 0.5 seconds even on loaded CI runners.
        XCTAssertLessThan(largeElapsed, .milliseconds(500))
    }

    // MARK: - CommandPaletteViewModel Caching & Reconciliation

    @MainActor
    func testViewModelCachingSkipsRebuildsOnSelectionChangesAndUnchangedInputs() throws {
        let input = sampleInput()
        let viewModel = CommandPaletteViewModel(engine: engine)

        // Appear builds catalog once, searches once, groups once.
        viewModel.syncOnAppear(input: input)
        XCTAssertEqual(viewModel.catalogBuildCount, 1)
        XCTAssertEqual(viewModel.searchCount, 1)
        XCTAssertEqual(viewModel.groupCount, 1)
        XCTAssertEqual(viewModel.displayedResults, viewModel.cachedCatalog)
        XCTAssertEqual(viewModel.activeID, viewModel.displayedResults.first?.id)

        // Repeated arrow-key navigation performs zero catalog rebuilds, searches, or groupings.
        let downPayload = try XCTUnwrap(viewModel.moveSelection(by: 1))
        XCTAssertEqual(downPayload.index, 1)
        XCTAssertEqual(downPayload.total, viewModel.displayedResults.count)
        XCTAssertEqual(viewModel.activeID, viewModel.displayedResults[1].id)

        let upPayload = try XCTUnwrap(viewModel.moveSelection(by: -1))
        XCTAssertEqual(upPayload.index, 0)
        XCTAssertEqual(viewModel.activeID, viewModel.displayedResults[0].id)

        XCTAssertEqual(viewModel.catalogBuildCount, 1)
        XCTAssertEqual(viewModel.searchCount, 1)
        XCTAssertEqual(viewModel.groupCount, 1)

        // Identical live input update performs zero work.
        XCTAssertNil(viewModel.updateInput(input))
        XCTAssertEqual(viewModel.catalogBuildCount, 1)
        XCTAssertEqual(viewModel.searchCount, 1)
        XCTAssertEqual(viewModel.groupCount, 1)

        // Typing a query runs exactly one search and one grouping with zero catalog rebuilds.
        let matchCount = try XCTUnwrap(viewModel.updateQuery("st"))
        XCTAssertGreaterThan(matchCount, 0)
        XCTAssertEqual(viewModel.catalogBuildCount, 1)
        XCTAssertEqual(viewModel.searchCount, 2)
        XCTAssertEqual(viewModel.groupCount, 2)
        XCTAssertEqual(viewModel.groupedResults.flatMap(\.items), viewModel.displayedResults)

        // Setting the same query again performs zero work.
        XCTAssertNil(viewModel.updateQuery("st"))
        XCTAssertEqual(viewModel.searchCount, 2)
        XCTAssertEqual(viewModel.groupCount, 2)

        // Clearing search runs one search and one grouping with zero catalog rebuilds.
        let clearedCount = try XCTUnwrap(viewModel.clearSearch())
        XCTAssertEqual(clearedCount, viewModel.cachedCatalog.count)
        XCTAssertEqual(viewModel.catalogBuildCount, 1)
        XCTAssertEqual(viewModel.searchCount, 3)
        XCTAssertEqual(viewModel.groupCount, 3)
    }

    @MainActor
    func testViewModelLiveInputUpdateReconcilesExpiredTimerAndValidatesActivation() throws {
        let now = 1_700_000_000
        let withEnergy = CommandPaletteInput(
            hasAPIKey: true,
            upcomingEvents: [
                NextEvent(category: .energy, title: "Energy full", fireAt: now + 5, eta: 5),
                NextEvent(category: .booster, title: "Booster ready", fireAt: now + 600, eta: 600),
            ]
        )
        let withoutEnergy = CommandPaletteInput(
            hasAPIKey: true,
            upcomingEvents: [
                NextEvent(category: .booster, title: "Booster ready", fireAt: now + 600, eta: 600),
            ]
        )

        let viewModel = CommandPaletteViewModel(engine: engine)
        viewModel.syncOnAppear(input: withEnergy)
        viewModel.updateQuery("energy")
        XCTAssertEqual(viewModel.activeID, "nextUp.energy")

        // Timer expires via live input update -> rebuilds once, clears selection, returns expired feedback.
        let feedback = try XCTUnwrap(viewModel.updateInput(withoutEnergy))
        XCTAssertEqual(feedback.expiredTitle, "Energy full")
        XCTAssertEqual(feedback.remainingCount, 0)
        XCTAssertNil(viewModel.activeID)
        XCTAssertTrue(viewModel.groupedResults.isEmpty)
        XCTAssertEqual(viewModel.catalogBuildCount, 2)

        // Reset to withEnergy, select energy, and verify synchronous activation check rejects stale item
        // when freshInput drops the timer right before Return.
        viewModel.syncOnAppear(input: withEnergy)
        XCTAssertEqual(viewModel.activeID, "nextUp.energy")
        let activation = viewModel.resolveForActivation(targetID: nil, freshInput: withoutEnergy)
        XCTAssertEqual(
            activation,
            .expired(CommandPaletteViewModel.ExpiredSelectionFeedback(expiredTitle: "Energy full", remainingCount: 0))
        )
        XCTAssertNil(viewModel.activeID)
        XCTAssertTrue(viewModel.groupedResults.isEmpty)
    }

    // MARK: - 200-Item Catalog Benchmark

    func testCatalogBuildSearchAndGroupingBenchmark200Items() {
        let now = 1_700_000_000
        // 10 modules + 5 settings + 3 base commands + 2 ready + 3 timers + 177 quick links = 200 items.
        let quickLinks: [KeyboardShortcut] = (0..<177).map { idx in
            KeyboardShortcut(
                id: "ql_\(idx)",
                name: "Quick Action \(idx)",
                url: "https://www.torn.com/item.php?id=\(idx)",
                keyEquivalent: "",
                modifiers: []
            )
        }
        let input = CommandPaletteInput(
            hasAPIKey: true,
            upcomingEvents: [
                NextEvent(category: .energy, title: "Energy full", fireAt: now + 900, eta: 900),
                NextEvent(category: .booster, title: "Booster ready", fireAt: now + 1085, eta: 1085),
                NextEvent(category: .racing, title: "Race finishes", fireAt: now + 90_000, eta: 90_000),
            ],
            readyItems: [
                CommandPaletteReadyItem(id: "drug", title: "Drug", spoken: "Use Drug", url: TornLink.drugItems),
                CommandPaletteReadyItem(id: "refills", title: "Refills", spoken: "Claim refills", url: TornLink.points),
            ],
            quickLinks: quickLinks,
            boosterTarget: .boosters
        )

        let catalog = engine.items(from: input)
        XCTAssertEqual(catalog.count, 200)

        measure {
            let built = engine.items(from: input)
            for query in ["st", "action", "12", "energy", "torn"] {
                let results = engine.search(query: query, in: built)
                let groups = engine.grouped(results)
                XCTAssertEqual(groups.flatMap(\.items).count, results.count)
            }
        }
    }
}
