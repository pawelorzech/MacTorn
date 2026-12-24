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

        // All 10 AppTab modules with Cmd+1..Cmd+9 and Cmd+0 hints and AppGroup subtitles.
        let moduleItems = results.filter { $0.section == .modules }
        XCTAssertEqual(moduleItems.count, AppTab.allCases.count)
        XCTAssertEqual(moduleItems.map(\.title), AppTab.inNavigationOrder.map(\.rawValue))
        XCTAssertEqual(moduleItems.map(\.shortcutHint), (1...9).map { "Cmd+\($0)" } + ["Cmd+0"])
        XCTAssertEqual(moduleItems.map(\.subtitle), AppTab.inNavigationOrder.map(\.group.rawValue))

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
}
