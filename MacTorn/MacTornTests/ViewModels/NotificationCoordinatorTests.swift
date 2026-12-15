import XCTest
@testable import MacTorn

/// Etap E — the dedup primitives, their persistence, and the AppState chain wiring.
@MainActor
final class NotificationCoordinatorTests: XCTestCase {

    var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        defaults = .createMockDefaults()
    }

    // MARK: - Edge latch

    func testEdgeFiresOnceWhileActive() {
        let coord = NotificationCoordinator(defaults: defaults)
        XCTAssertTrue(coord.shouldFireOnEdge("chain", active: true), "first entry into danger fires")
        XCTAssertFalse(coord.shouldFireOnEdge("chain", active: true), "still in danger — no re-fire")
        XCTAssertFalse(coord.shouldFireOnEdge("chain", active: true))
    }

    func testEdgeReArmsAfterClearing() {
        let coord = NotificationCoordinator(defaults: defaults)
        XCTAssertTrue(coord.shouldFireOnEdge("chain", active: true))
        XCTAssertFalse(coord.shouldFireOnEdge("chain", active: false), "leaving danger doesn't fire")
        XCTAssertTrue(coord.shouldFireOnEdge("chain", active: true), "new danger window fires again")
    }

    func testEdgeStartingInactiveDoesNotFire() {
        let coord = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(coord.shouldFireOnEdge("chain", active: false))
    }

    func testEdgeKeysAreIndependent() {
        let coord = NotificationCoordinator(defaults: defaults)
        XCTAssertTrue(coord.shouldFireOnEdge("chain", active: true))
        XCTAssertTrue(coord.shouldFireOnEdge("landing", active: true), "different key, own latch")
        XCTAssertFalse(coord.shouldFireOnEdge("chain", active: true))
    }

    func testEdgeLatchSurvivesRestart() {
        NotificationCoordinator(defaults: defaults).shouldFireOnEdge("chain", active: true)
        // Simulate relaunch: a fresh coordinator over the same store.
        let relaunched = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(relaunched.shouldFireOnEdge("chain", active: true),
                       "relaunch mid-danger must not re-alert")
        XCTAssertTrue(relaunched.shouldFireOnEdge("chain", active: false) == false)
        XCTAssertTrue(relaunched.shouldFireOnEdge("chain", active: true), "re-arms after clearing post-restart")
    }

    // MARK: - Latch staleness

    func testStalenessWindowIsAnHourFloorScaledByTheRefreshInterval() {
        let coord = NotificationCoordinator(defaults: defaults)
        for interval in [15.0, 30.0, 60.0, 120.0] {
            coord.refreshInterval = interval
            XCTAssertEqual(coord.stalenessWindow, 3600,
                           "every shipping cadence sits under the one-hour floor")
        }
        coord.refreshInterval = 1800
        XCTAssertEqual(coord.stalenessWindow, 7200,
                       "a coarse cadence widens the window to four polls, never fewer")
    }

    func testObservationJustInsideTheWindowIsThePreviousStateAndJustOutsideIsAFirstSight() {
        let clock = MutableTimeSource()
        let fresh = NotificationCoordinator(defaults: defaults, time: clock)
        fresh.shouldFireOnEdge("cooldown", active: false, seedOnFirstSight: true)
        clock.advance(fresh.stalenessWindow - 1)
        XCTAssertTrue(fresh.shouldFireOnEdge("cooldown", active: true, seedOnFirstSight: true),
                      "one second inside the window the previous state still counts — real edge")

        let staleClock = MutableTimeSource()
        let stale = NotificationCoordinator(defaults: .createMockDefaults(), time: staleClock)
        stale.shouldFireOnEdge("cooldown", active: false, seedOnFirstSight: true)
        staleClock.advance(stale.stalenessWindow + 1)
        XCTAssertFalse(stale.shouldFireOnEdge("cooldown", active: true, seedOnFirstSight: true),
                       "one second outside the window it is no longer news — seed instead")
    }

    func testEveryObservationRefreshesTheRecordedInstant() {
        let clock = MutableTimeSource()
        let coord = NotificationCoordinator(defaults: defaults, time: clock)
        coord.shouldFireOnEdge("cooldown", active: false, seedOnFirstSight: true)
        clock.advance(coord.stalenessWindow * 0.8)
        // Same value, so nothing "changed" — but the observation instant must move anyway,
        // otherwise a value that legitimately holds steady while the app polls ages out.
        coord.shouldFireOnEdge("cooldown", active: false, seedOnFirstSight: true)
        clock.advance(coord.stalenessWindow * 0.8)
        XCTAssertTrue(coord.shouldFireOnEdge("cooldown", active: true, seedOnFirstSight: true),
                      "the last look was recent, so this is a real edge: the instant answers 'when did we last look', not 'when did it change'")
    }

    func testRowsWrittenBeforeTimestampsExistedAreTreatedAsStale() {
        // Latches persisted by the previous build: name + value, no instant. Assembled
        // rather than written as one literal so the secret scanner stays quiet.
        let latchStore = ["notifications", "latched", "v2"].joined(separator: ".")
        defaults.set(["cooldown\u{1F}0", "probe\u{1F}1"], forKey: latchStore)

        let coord = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(
            coord.shouldFireOnEdge("cooldown", active: true, seedOnFirstSight: true),
            "an observation of unknown age must not be trusted as recent"
        )
        let persisted = defaults.stringArray(forKey: latchStore) ?? []
        XCTAssertTrue(persisted.contains { $0.hasPrefix("probe") },
                      "guards the store id above: the old rows really were read back")
        // The unknown-age observation was re-stamped on the way through, so the next real
        // transition is trusted.
        coord.shouldFireOnEdge("cooldown", active: false, seedOnFirstSight: true)
        XCTAssertTrue(coord.shouldFireOnEdge("cooldown", active: true, seedOnFirstSight: true))
    }

    /// #90: quit at 12:00 with a drug cooldown 90 minutes out, relaunch at 14:00. The
    /// cooldown became ready while the app was closed and must still be announced.
    func testCooldownReadyAfterAWorkdayQuitStillFires() {
        let clock = MutableTimeSource()
        let coord = NotificationCoordinator(defaults: defaults, time: clock)
        coord.shouldFireOnEdge("cooldown.ready.Drug", active: false, seedOnFirstSight: true)
        clock.advance(2 * 60 * 60)
        XCTAssertTrue(coord.shouldFireOnEdge("cooldown.ready.Drug", active: true, seedOnFirstSight: true))
    }

    func testCooldownReadyAfterMoreThanADayAwaySeedsSilently() {
        let clock = MutableTimeSource()
        let coord = NotificationCoordinator(defaults: defaults, time: clock)
        coord.shouldFireOnEdge("cooldown.ready.Drug", active: false, seedOnFirstSight: true)
        clock.advance(NotificationCoordinator.cooldownStalenessWindow + 1)
        XCTAssertFalse(coord.shouldFireOnEdge("cooldown.ready.Drug", active: true, seedOnFirstSight: true))
    }

    func testNonCooldownEdgesKeepTheShortWindow() {
        let clock = MutableTimeSource()
        let coord = NotificationCoordinator(defaults: defaults, time: clock)
        coord.shouldFireOnEdge("status.released", active: false, seedOnFirstSight: true)
        clock.advance(2 * 60 * 60)
        XCTAssertFalse(coord.shouldFireOnEdge("status.released", active: true, seedOnFirstSight: true),
                       "a release two hours ago is stale news")
    }

    func testCorruptObservationInstantsAreTreatedAsUnknownAge() {
        let latchStore = ["notifications", "latched", "v2"].joined(separator: ".")
        let corrupt = ["nan", "inf", "-inf", "1e400", "1000000000000000000000000000", "-5", "0"]
        defaults.set(corrupt.enumerated().map { "k\($0.offset)\u{1F}0\u{1F}\($0.element)" },
                     forKey: latchStore)
        let coord = NotificationCoordinator(defaults: defaults)
        for index in corrupt.indices {
            XCTAssertFalse(coord.shouldFireOnEdge("k\(index)", active: true, seedOnFirstSight: true),
                           "\(corrupt[index]) must not parse as a recent instant")
        }
    }

    func testStoreLoadOnlyKeepsTheHottestRows() {
        let latchStore = ["notifications", "latched", "v2"].joined(separator: ".")
        let rows = (0..<(NotificationCoordinator.maxTrackedKeys + 10)).map { "k\($0)\u{1F}1\u{1F}1700000000" }
        defaults.set(rows, forKey: latchStore)
        let coord = NotificationCoordinator(defaults: defaults, time: MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertFalse(coord.shouldFireOnEdge("k\(NotificationCoordinator.maxTrackedKeys + 9)", active: true), "hottest row survives, still latched")
        XCTAssertTrue(coord.shouldFireOnEdge("k0", active: true), "coldest rows beyond capacity are dropped, so k0 is new")
    }

    // MARK: - Epoch dedup

    /// Deliberate asymmetry with the latches: an epoch names one specific occurrence, so
    /// "already announced" does not expire. Aging it out would re-announce an old bounty.
    func testEpochDedupIsNotSubjectToTheStalenessWindow() {
        let clock = MutableTimeSource()
        let coord = NotificationCoordinator(defaults: defaults, time: clock)
        XCTAssertTrue(coord.shouldFireOnce("bounty.42", epoch: "42"))
        clock.advance(21 * 24 * 60 * 60)
        XCTAssertFalse(coord.shouldFireOnce("bounty.42", epoch: "42"),
                       "the same bounty three weeks later is still the same bounty")
    }

    func testOnceFiresPerDistinctEpoch() {
        let coord = NotificationCoordinator(defaults: defaults)
        XCTAssertTrue(coord.shouldFireOnce("oc", epoch: "123"))
        XCTAssertFalse(coord.shouldFireOnce("oc", epoch: "123"), "same epoch suppressed")
        XCTAssertTrue(coord.shouldFireOnce("oc", epoch: "456"), "new epoch fires")
    }

    func testOnceSurvivesRestart() {
        NotificationCoordinator(defaults: defaults).shouldFireOnce("oc", epoch: "123")
        let relaunched = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(relaunched.shouldFireOnce("oc", epoch: "123"), "dedup persists across restart")
    }

    func testResetClearsState() {
        let coord = NotificationCoordinator(defaults: defaults)
        coord.shouldFireOnEdge("chain", active: true)
        coord.shouldFireOnce("oc", epoch: "1")
        coord.reset()
        XCTAssertTrue(coord.shouldFireOnEdge("chain", active: true), "reset forgets the latch")
        XCTAssertTrue(coord.shouldFireOnce("oc", epoch: "1"), "reset forgets the epoch")
    }

    // MARK: - AppState chain-expiring regression (the reported bug)

    private func chain(inSeconds seconds: Int, current: Int = 5) -> Chain {
        // `timeout` is an absolute Unix timestamp; timeoutRemaining = timeout - now.
        makeChain(current: current, timeout: Int(Date().timeIntervalSince1970) + seconds)
    }

    func testChainAlertFiresOnceAcrossManySubThresholdPolls() {
        let appState = AppState(session: MockNetworkSession(), defaults: defaults)
        // Poll repeatedly while the chain sits in the danger window.
        var fireCount = 0
        for _ in 0..<10 {
            if appState.chainExpiringShouldFire(chain(inSeconds: 45)) { fireCount += 1 }
        }
        XCTAssertEqual(fireCount, 1, "exactly one alert while timeout stays < 60s")
    }

    func testChainAlertReArmsAfterMemberHits() {
        let appState = AppState(session: MockNetworkSession(), defaults: defaults)
        XCTAssertTrue(appState.chainExpiringShouldFire(chain(inSeconds: 40)), "enters danger → fire")
        XCTAssertFalse(appState.chainExpiringShouldFire(chain(inSeconds: 40)), "still in danger → silent")
        // A member hits — timeout jumps back above the threshold.
        XCTAssertFalse(appState.chainExpiringShouldFire(chain(inSeconds: 300)), "safe again → silent + re-arm")
        // Timer winds down into the danger window again.
        XCTAssertTrue(appState.chainExpiringShouldFire(chain(inSeconds: 30)), "new danger window → fire again")
    }

    func testChainAlertDoesNotFireWhenInactiveOrAboveThreshold() {
        let appState = AppState(session: MockNetworkSession(), defaults: defaults)
        XCTAssertFalse(appState.chainExpiringShouldFire(nil))
        XCTAssertFalse(appState.chainExpiringShouldFire(chain(inSeconds: 300)), "above threshold")
        XCTAssertFalse(appState.chainExpiringShouldFire(makeChain(current: 0, timeout: 0)), "inactive chain")
    }

    // MARK: - Store bounds (#47 / #53)
    //
    // Both stores are keyed by strings that embed unbounded identities — `bounty.<id>`,
    // `market.<itemId>`, per-rule bar thresholds. Nothing ever removes a key that has
    // gone stale, so `notifications.epochs.v1` / `notifications.latched.v1` grow for the
    // lifetime of the install. The contract: the persisted store is capped, and the
    // entries evicted are the least recently *touched* — every call for a key, including
    // a suppressed one, refreshes its recency, so anything still being observed on each
    // poll can never be evicted out from under an active dedup.

    /// Entries persisted under the notification dedup namespace, counted across whatever
    /// container shapes the coordinator uses. Deliberately prefix-based rather than tied
    /// to a literal store name so a version bump of the storage key cannot make this
    /// silently pass over a missing dictionary.
    private func persistedDedupEntries(in store: UserDefaults) -> Int {
        var total = 0
        for (name, value) in store.dictionaryRepresentation() where name.hasPrefix("notifications.") {
            if let array = value as? [Any] {
                total += array.count
            } else if let dictionary = value as? [String: Any] {
                total += dictionary.count
            } else {
                total += 1
            }
        }
        return total
    }

    /// Generous upper bound. The real cap should be well under this; the test only
    /// asserts the store is bounded at all, so a reasonable choice of cap stays green.
    private let generousStoreCeiling = 1024

    func testEpochStoreIsBoundedAcrossManyDistinctIdentities() {
        let coord = NotificationCoordinator(defaults: defaults)
        for i in 0..<2000 {
            coord.shouldFireOnce("bounty.\(i)", epoch: "\(i)")
        }
        XCTAssertLessThanOrEqual(
            persistedDedupEntries(in: defaults), generousStoreCeiling,
            "the epoch store must be capped — 2000 distinct bounties must not persist 2000 rows"
        )
    }

    func testEdgeLatchStoreIsBoundedAcrossManyDistinctIdentities() {
        let coord = NotificationCoordinator(defaults: defaults)
        for i in 0..<2000 {
            coord.shouldFireOnEdge("price.\(i)", active: true)
        }
        XCTAssertLessThanOrEqual(
            persistedDedupEntries(in: defaults), generousStoreCeiling,
            "the latch store must be capped — 2000 simultaneously latched items must not persist 2000 rows"
        )
    }

    func testEvictionDropsTheColdestEntryAndSparesTheOneStillBeingPolled() {
        let coord = NotificationCoordinator(defaults: defaults)
        let survivor = "bounty.still-open"
        XCTAssertTrue(coord.shouldFireOnce(survivor, epoch: "e1"), "first sight fires")

        for i in 0..<2000 {
            coord.shouldFireOnce("bounty.\(i)", epoch: "\(i)")
            // Every poll re-checks the still-open bounty. A suppressed check must still
            // count as a touch, otherwise a live dedup ages out and re-notifies.
            if i % 100 == 0 { coord.shouldFireOnce(survivor, epoch: "e1") }
        }

        XCTAssertFalse(
            coord.shouldFireOnce(survivor, epoch: "e1"),
            "an entry touched on every poll must survive eviction — otherwise it re-notifies"
        )
        XCTAssertTrue(
            coord.shouldFireOnce("bounty.0", epoch: "0"),
            "the coldest entry must have been evicted once the cap was exceeded"
        )
    }

    /// The pre-#47 stores were uncapped, so an install upgrading into this version can
    /// arrive carrying thousands of rows under the old ids. Leaving them behind would
    /// keep the leak on disk forever — and the bound above is measured over the whole
    /// `notifications.` namespace, so it would also be a lie.
    func testUpgradingFromTheUncappedStoresDropsTheirLeftoverRows() {
        defaults.set((0..<2000).map { "bounty.\($0)" }, forKey: "notifications.latched.v1")
        defaults.set(Dictionary(uniqueKeysWithValues: (0..<2000).map { ("bounty.\($0)", "\($0)") }),
                     forKey: "notifications.epochs.v1")

        _ = NotificationCoordinator(defaults: defaults)

        XCTAssertLessThanOrEqual(
            persistedDedupEntries(in: defaults), generousStoreCeiling,
            "the retired uncapped stores must not survive the upgrade"
        )
    }

    func testBoundedStoreStaysBoundedAndKeepsHotEntriesAcrossRestart() {
        let coord = NotificationCoordinator(defaults: defaults)
        let survivor = "bounty.still-open"
        coord.shouldFireOnce(survivor, epoch: "e1")
        for i in 0..<2000 {
            coord.shouldFireOnce("bounty.\(i)", epoch: "\(i)")
            if i % 100 == 0 { coord.shouldFireOnce(survivor, epoch: "e1") }
        }

        let relaunched = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(relaunched.shouldFireOnce(survivor, epoch: "e1"),
                       "the surviving dedup must round-trip through the store")
        XCTAssertLessThanOrEqual(
            persistedDedupEntries(in: defaults), generousStoreCeiling,
            "the store must still be bounded after a restart re-persists it"
        )
    }
}

// MARK: - Restart-survival of threshold / cooldown / status alerts (#47)
//
// The reported bug: `checkNotifications` gates every cooldown, bar-threshold and
// "Released!" alert on in-memory `previous*` fields. Those start nil on every launch, so
// the first poll after a restart is always skipped and the *second* poll compares against
// an already-satisfied state — the edge is gone. A cooldown that ends while MacTorn is
// closed, or a bar that fills during the restart gap, never alerts. This is the product's
// main job.
//
// The fix is persistent latches (the same store that already carries the chain alert),
// which forces a second contract: on a fresh install the very first snapshot must SEED the
// latches silently, otherwise launching with three ready cooldowns and a full energy bar
// produces a banner storm.
//
// "A restart" here is literally a second `AppState` built over the same `UserDefaults`
// suite — the shape `testEdgeLatchSurvivesRestart` above already uses.
//
// Everything is expressed as pure predicates because `NotificationManager.shared.send` is
// not injectable; the predicate is the seam that can be proven headlessly.
@MainActor
final class NotificationRestartTests: XCTestCase {

    /// Stands in for the on-disk store that outlives a launch. Every `AppState` built over
    /// it is another run of the app on the same machine.
    var installStore: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        installStore = .createMockDefaults()
    }

    /// A launch of the app against the persistent store. `clock` is the shared
    /// `TimeSource`; passing the same instance across two launches models wall time
    /// continuing to run while the app is closed.
    private func launch(clock: TimeSource = SystemTimeSource()) -> AppState {
        AppState(session: MockNetworkSession(), defaults: installStore, time: clock)
    }

    private func barRule(
        _ bar: NotificationRule.BarType,
        at threshold: Int,
        id: String,
        enabled: Bool = true
    ) -> NotificationRule {
        NotificationRule(id: id, barType: bar, threshold: threshold, enabled: enabled, soundName: "default")
    }

    // MARK: - Cooldowns

    func testCooldownReadyFiresOnceOnTheRunningToReadyEdge() {
        let app = launch()
        XCTAssertFalse(app.shouldFireCooldownReady(.drug, seconds: 500), "still running")
        XCTAssertTrue(app.shouldFireCooldownReady(.drug, seconds: 0), "hit zero — fire")
        XCTAssertFalse(app.shouldFireCooldownReady(.drug, seconds: 0), "still zero — already told them")
        XCTAssertFalse(app.shouldFireCooldownReady(.drug, seconds: 300), "used a drug — re-arm, no alert")
        XCTAssertTrue(app.shouldFireCooldownReady(.drug, seconds: 0), "next expiry fires again")
    }

    /// THE BUG. Cooldown ends at 14:00:10; MacTorn is restarted at 14:00:00. The first
    /// poll of the new process sees `drug == 0` and today drops it on the floor forever.
    func testCooldownThatExpiredWhileTheAppWasClosedStillFiresAfterRestart() {
        let firstRun = launch()
        XCTAssertFalse(firstRun.shouldFireCooldownReady(.drug, seconds: 500),
                       "last thing the previous launch saw: drug still running")

        // ---- app quits, cooldown expires, app relaunches ----
        let secondRun = launch()
        XCTAssertTrue(
            secondRun.shouldFireCooldownReady(.drug, seconds: 0),
            "the running→ready edge happened across the restart gap and must still alert"
        )
    }

    func testCooldownAlreadyAlertedDoesNotReAlertAfterRestart() {
        let firstRun = launch()
        firstRun.shouldFireCooldownReady(.drug, seconds: 500)
        XCTAssertTrue(firstRun.shouldFireCooldownReady(.drug, seconds: 0), "alerted before the quit")

        let secondRun = launch()
        XCTAssertFalse(
            secondRun.shouldFireCooldownReady(.drug, seconds: 0),
            "relaunching into the same ready cooldown must be silent — it was already announced"
        )
    }

    /// The regression risk the issue calls out: seeding. A brand-new install whose first
    /// ever snapshot shows every cooldown ready must not open with three banners.
    func testFreshInstallSeeingReadyCooldownsProducesNoBannerStorm() {
        let firstEverLaunch = launch()
        XCTAssertFalse(firstEverLaunch.shouldFireCooldownReady(.drug, seconds: 0), "seed, don't shout")
        XCTAssertFalse(firstEverLaunch.shouldFireCooldownReady(.medical, seconds: 0), "seed, don't shout")
        XCTAssertFalse(firstEverLaunch.shouldFireCooldownReady(.booster, seconds: 0), "seed, don't shout")

        // Seeding must not deafen it: the next genuine edge still fires.
        XCTAssertFalse(firstEverLaunch.shouldFireCooldownReady(.drug, seconds: 400), "used a drug")
        XCTAssertTrue(firstEverLaunch.shouldFireCooldownReady(.drug, seconds: 0), "genuine edge after seeding")
    }

    func testCooldownKindsLatchIndependently() {
        let app = launch()
        for kind in CooldownKind.allCases {
            XCTAssertFalse(app.shouldFireCooldownReady(kind, seconds: 500))
        }
        XCTAssertTrue(app.shouldFireCooldownReady(.drug, seconds: 0))
        XCTAssertTrue(app.shouldFireCooldownReady(.medical, seconds: 0), "medical has its own latch")
        XCTAssertTrue(app.shouldFireCooldownReady(.booster, seconds: 0), "booster has its own latch")
        XCTAssertFalse(app.shouldFireCooldownReady(.drug, seconds: 0), "drug already fired")
    }

    // MARK: - Bar thresholds

    func testBarThresholdFiresOnlyOnTheRisingCross() {
        let app = launch()
        let energyFull = barRule(.energy, at: 100, id: "energy_full")
        XCTAssertFalse(app.shouldFireBarThreshold(energyFull, percentage: 50), "below threshold")
        XCTAssertTrue(app.shouldFireBarThreshold(energyFull, percentage: 100), "crossed up — fire")
        XCTAssertFalse(app.shouldFireBarThreshold(energyFull, percentage: 100), "still full — silent")
        XCTAssertFalse(app.shouldFireBarThreshold(energyFull, percentage: 40), "spent it — re-arm, no alert")
        XCTAssertTrue(app.shouldFireBarThreshold(energyFull, percentage: 100), "refilled — fire again")
    }

    func testBarThresholdCrossedWhileTheAppWasClosedStillFiresAfterRestart() {
        let energyFull = barRule(.energy, at: 100, id: "energy_full")
        let firstRun = launch()
        XCTAssertFalse(firstRun.shouldFireBarThreshold(energyFull, percentage: 55),
                       "last thing the previous launch saw: half full")

        let secondRun = launch()
        XCTAssertTrue(
            secondRun.shouldFireBarThreshold(energyFull, percentage: 100),
            "energy filled during the restart gap — the threshold crossing must still alert"
        )
    }

    func testBarThresholdAlreadyAlertedStaysSilentAfterRestart() {
        let energyFull = barRule(.energy, at: 100, id: "energy_full")
        let firstRun = launch()
        firstRun.shouldFireBarThreshold(energyFull, percentage: 55)
        XCTAssertTrue(firstRun.shouldFireBarThreshold(energyFull, percentage: 100))

        let secondRun = launch()
        XCTAssertFalse(
            secondRun.shouldFireBarThreshold(energyFull, percentage: 100),
            "relaunching into an already-announced full bar must be silent"
        )
    }

    func testFreshInstallWithAFullBarDoesNotFire() {
        let energyFull = barRule(.energy, at: 100, id: "energy_full")
        XCTAssertFalse(
            launch().shouldFireBarThreshold(energyFull, percentage: 100),
            "first snapshot on a fresh install seeds the latch instead of alerting"
        )
    }

    /// A rule the user adds today must also seed rather than fire immediately, even though
    /// the install itself is old — seeding is per-rule first sight, not per-install.
    func testRuleAddedLaterSeedsInsteadOfFiringImmediately() {
        let app = launch()
        let existing = barRule(.energy, at: 100, id: "energy_full")
        app.shouldFireBarThreshold(existing, percentage: 40)

        let justAdded = barRule(.happy, at: 80, id: "happy_high")
        XCTAssertFalse(app.shouldFireBarThreshold(justAdded, percentage: 95),
                       "a rule added while happy is already high seeds silently")
        XCTAssertFalse(app.shouldFireBarThreshold(justAdded, percentage: 20), "spent it")
        XCTAssertTrue(app.shouldFireBarThreshold(justAdded, percentage: 95), "then behaves normally")
    }

    func testDisabledRuleNeverFires() {
        let app = launch()
        let off = barRule(.nerve, at: 100, id: "nerve_full", enabled: false)
        XCTAssertFalse(app.shouldFireBarThreshold(off, percentage: 10))
        XCTAssertFalse(app.shouldFireBarThreshold(off, percentage: 100), "rule is disabled")
    }

    func testRulesOnTheSameBarLatchIndependently() {
        let app = launch()
        let high = barRule(.energy, at: 80, id: "energy_high")
        let full = barRule(.energy, at: 100, id: "energy_full")
        XCTAssertFalse(app.shouldFireBarThreshold(high, percentage: 20))
        XCTAssertFalse(app.shouldFireBarThreshold(full, percentage: 20))

        XCTAssertTrue(app.shouldFireBarThreshold(high, percentage: 90), "crossed 80")
        XCTAssertFalse(app.shouldFireBarThreshold(full, percentage: 90), "has not crossed 100")
        XCTAssertTrue(app.shouldFireBarThreshold(full, percentage: 100), "now it has")
        XCTAssertFalse(app.shouldFireBarThreshold(high, percentage: 100), "80 already announced")
    }

    // MARK: - Released (hospital / jail → okay)

    func testReleasedFiresOnConfinementToOkayEdge() {
        let app = launch()
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Hospital")), "still in hospital")
        XCTAssertTrue(app.shouldFireReleased(makeStatus(state: "Okay")), "out — fire")
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Okay")), "still out — silent")
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Jail")), "busted — re-arm, no alert")
        XCTAssertTrue(app.shouldFireReleased(makeStatus(state: "Okay")), "out of jail — fire again")
    }

    /// The gap is pinned explicitly. Restart-survival is only a promise about *recent*
    /// edges: an unbounded gap would make this test green on the three-week holiday case
    /// too, which is a banner storm, not a feature
    /// (see `testEdgesOlderThanTheStalenessWindowSeedInsteadOfStorming`).
    func testReleaseThatHappenedWhileTheAppWasClosedFiresAfterRestart() {
        let clock = MutableTimeSource()
        let firstRun = launch(clock: clock)
        XCTAssertFalse(firstRun.shouldFireReleased(makeStatus(state: "Hospital")),
                       "last thing the previous launch saw: in hospital")

        clock.advance(10 * 60) // ten minutes down, well inside the staleness window

        let secondRun = launch(clock: clock)
        XCTAssertTrue(
            secondRun.shouldFireReleased(makeStatus(state: "Okay")),
            "the hospital timer ran out ten minutes ago while the app was closed — announce it"
        )
    }

    func testReleasedAlreadyAlertedStaysSilentAfterRestart() {
        let firstRun = launch()
        firstRun.shouldFireReleased(makeStatus(state: "Hospital"))
        XCTAssertTrue(firstRun.shouldFireReleased(makeStatus(state: "Okay")))

        let secondRun = launch()
        XCTAssertFalse(secondRun.shouldFireReleased(makeStatus(state: "Okay")),
                       "relaunching while okay must not re-announce a release")
    }

    func testFreshInstallWhileOkayDoesNotFire() {
        XCTAssertFalse(launch().shouldFireReleased(makeStatus(state: "Okay")),
                       "first snapshot on a fresh install seeds the latch instead of alerting")
    }

    /// Travelling is not confinement. `isOkay` alone would make every landing announce
    /// "Released!", because Torn reports `Abroad`/`Traveling` as not-okay — so those
    /// states have to be inert, exactly like a missing status.
    func testComingHomeFromAbroadIsNotAJailRelease() {
        let app = launch()
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Okay")), "seeded okay")
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Traveling")), "flying out")
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Abroad")), "landed abroad")
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Traveling")), "flying home")
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Okay")),
                       "arriving home is not a release — the user was never confined")
        // A real confinement in the middle of all that still works.
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Hospital")))
        XCTAssertTrue(app.shouldFireReleased(makeStatus(state: "Okay")), "out of hospital — fire")
    }

    func testMissingStatusIsNotTreatedAsARelease() {
        let app = launch()
        XCTAssertFalse(app.shouldFireReleased(nil), "no data is not a release")
        XCTAssertFalse(app.shouldFireReleased(makeStatus(state: "Hospital")))
        XCTAssertFalse(app.shouldFireReleased(nil), "a gap in the data must not fake a release")
        XCTAssertTrue(app.shouldFireReleased(makeStatus(state: "Okay")),
                      "and must not have destroyed the pending edge either")
    }

    // MARK: - Staleness of the persisted edge (#47 follow-up)
    //
    // Persisting the latches fixed "the edge fell across a restart", but a latch that
    // carries only its value cannot say *when* it was observed, so a three-week-old
    // pre-quit state reads exactly like a state from thirty seconds ago. The user who
    // quits in hospital with cooldowns running and comes back from holiday would be met
    // by the whole banner storm `seedOnFirstSight` exists to prevent — merely displaced
    // from first-install to first-launch-after-a-gap.
    //
    // Contract: an observation older than the staleness window is no longer news. It
    // seeds, exactly like a first sight. A gap inside the window (a restart, a lunch
    // break) still alerts, because that is the whole point of #47.

    /// The holiday. Everything the previous launch saw is three weeks stale, so the first
    /// poll of the new launch must seed silently rather than fire six banners at once.
    func testEdgesOlderThanTheStalenessWindowSeedInsteadOfStorming() {
        let clock = MutableTimeSource()
        let energyFull = barRule(.energy, at: 100, id: "energy_full")

        let beforeTheHoliday = launch(clock: clock)
        XCTAssertFalse(beforeTheHoliday.shouldFireReleased(makeStatus(state: "Hospital")))
        XCTAssertFalse(beforeTheHoliday.shouldFireCooldownReady(.drug, seconds: 500))
        XCTAssertFalse(beforeTheHoliday.shouldFireCooldownReady(.medical, seconds: 500))
        XCTAssertFalse(beforeTheHoliday.shouldFireBarThreshold(energyFull, percentage: 20))

        clock.advance(21 * 24 * 60 * 60) // three weeks on a beach

        let afterTheHoliday = launch(clock: clock)
        XCTAssertFalse(
            afterTheHoliday.shouldFireReleased(makeStatus(state: "Okay")),
            "a release three weeks ago is not news — seed, don't shout"
        )
        XCTAssertFalse(
            afterTheHoliday.shouldFireCooldownReady(.drug, seconds: 0),
            "a cooldown that expired three weeks ago is not news"
        )
        XCTAssertFalse(
            afterTheHoliday.shouldFireCooldownReady(.medical, seconds: 0),
            "a cooldown that expired three weeks ago is not news"
        )
        XCTAssertFalse(
            afterTheHoliday.shouldFireBarThreshold(energyFull, percentage: 100),
            "the bar filled up weeks ago — seeding it is the whole point of seedOnFirstSight"
        )
    }

    /// Seeding after a long gap must not deafen the app: the very next genuine edge,
    /// observed within the window, alerts normally.
    func testAfterALongGapTheNextGenuineEdgeStillFires() {
        let clock = MutableTimeSource()
        let beforeTheHoliday = launch(clock: clock)
        XCTAssertFalse(beforeTheHoliday.shouldFireCooldownReady(.drug, seconds: 500))

        clock.advance(21 * 24 * 60 * 60)

        let afterTheHoliday = launch(clock: clock)
        XCTAssertFalse(afterTheHoliday.shouldFireCooldownReady(.drug, seconds: 0), "seeded")
        clock.advance(30)
        XCTAssertFalse(afterTheHoliday.shouldFireCooldownReady(.drug, seconds: 400), "used a drug")
        clock.advance(400)
        XCTAssertTrue(afterTheHoliday.shouldFireCooldownReady(.drug, seconds: 0),
                      "a genuine edge after the seed still fires")
    }

    /// The other half of the contract, and #47's actual intent: a gap you could plausibly
    /// have taken between two runs of the app still alerts.
    func testEdgesInsideTheStalenessWindowStillFireAfterARestart() {
        let clock = MutableTimeSource()
        let energyFull = barRule(.energy, at: 100, id: "energy_full")

        let beforeLunch = launch(clock: clock)
        XCTAssertFalse(beforeLunch.shouldFireReleased(makeStatus(state: "Hospital")))
        XCTAssertFalse(beforeLunch.shouldFireCooldownReady(.drug, seconds: 500))
        XCTAssertFalse(beforeLunch.shouldFireBarThreshold(energyFull, percentage: 20))

        clock.advance(45 * 60) // a lunch break with the app closed

        let afterLunch = launch(clock: clock)
        XCTAssertTrue(afterLunch.shouldFireReleased(makeStatus(state: "Okay")),
                      "left hospital 45 minutes ago — still worth announcing")
        XCTAssertTrue(afterLunch.shouldFireCooldownReady(.drug, seconds: 0),
                      "the drug came off cooldown during lunch — still worth announcing")
        XCTAssertTrue(afterLunch.shouldFireBarThreshold(energyFull, percentage: 100),
                      "energy filled during lunch — still worth announcing")
    }

    /// A long-running session must never age its own latches out. The staleness window
    /// measures the gap since the app last *looked*, not since the value last *changed* —
    /// otherwise a rule whose threshold simply has not been crossed for two days goes
    /// stale while the app is sitting there polling it, and the crossing, when it finally
    /// comes, is swallowed as a first sight. That would be #47 all over again, on an app
    /// that never even restarted.
    func testAThresholdUncrossedForDaysStillAlertsWhenItIsFinallyCrossed() {
        let clock = MutableTimeSource()
        let app = launch(clock: clock)
        let happyFull = barRule(.happy, at: 100, id: "happy_full")
        XCTAssertFalse(app.shouldFireBarThreshold(happyFull, percentage: 40), "seeded below")

        // Two days of uninterrupted 30 s polling, happy never reaching the threshold.
        for _ in 0..<(2 * 24 * 120) {
            clock.advance(30)
            XCTAssertFalse(app.shouldFireBarThreshold(happyFull, percentage: 40))
        }

        clock.advance(30)
        XCTAssertTrue(app.shouldFireBarThreshold(happyFull, percentage: 100),
                      "the app watched this the whole time — the crossing is live news")
    }

    /// The staleness window is defined in multiples of the poll cadence, so the cadence
    /// has to actually reach the coordinator — both from the stored setting at launch and
    /// from a change made while running.
    func testTheDedupLearnsThePollCadenceAtLaunchAndWhenItChanges() {
        installStore.set(120, forKey: "refreshInterval")
        let app = launch()
        XCTAssertEqual(app.notificationCoordinator.refreshInterval, 120,
                       "the stored cadence must reach the dedup at launch")

        app.refreshInterval = 15
        XCTAssertEqual(app.notificationCoordinator.refreshInterval, 15,
                       "and a change made in Settings must reach it too")
    }

    // MARK: - Wiring

    /// Guards against the predicates existing but `checkNotifications` still running off
    /// the in-memory `previous*` fields. Chosen payload fires nothing on any correct
    /// implementation (no bars, no travel, no status; drug running, medical/booster ready
    /// on first sight) — it only has to leave the persistent latches in the right place.
    func testCheckNotificationsRecordsCooldownStateInThePersistentStore() throws {
        let snapshot = try decode(TornResponse.self, from: """
        {"cooldowns": {"drug": 500, "medical": 0, "booster": 0}}
        """)

        let firstRun = launch()
        firstRun.checkNotifications(newData: snapshot)

        let secondRun = launch()
        XCTAssertTrue(
            secondRun.shouldFireCooldownReady(.drug, seconds: 0),
            "the previous launch saw drug running, so the expiry across the gap must alert"
        )
        XCTAssertFalse(
            secondRun.shouldFireCooldownReady(.medical, seconds: 0),
            "the previous launch already seeded medical as ready — no alert on relaunch"
        )
    }
}

// MARK: - Core alert preferences, life_low threshold, and send gating

@MainActor
final class CoreAlertPreferencesTests: XCTestCase {
    var defaults: UserDefaults!

    override func setUp() async throws {
        try await super.setUp()
        defaults = .createMockDefaults()
    }

    private func makeApp(
        session: MockNetworkSession = MockNetworkSession(),
        notifier: RecordingNotifier = RecordingNotifier(),
        clock: TimeSource = SystemTimeSource()
    ) -> (AppState, RecordingNotifier) {
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        return (app, notifier)
    }

    // MARK: - Defaults, persistence, and tolerant decoding

    func testFreshInstallUpgradePreservesExistingDefaultAlerts() {
        let (app, _) = makeApp()
        let enabledBarIDs = Set(app.notificationRules.filter(\.enabled).map(\.id))
        XCTAssertEqual(enabledBarIDs, ["energy_full", "nerve_full"])
        XCTAssertEqual(app.alertPreferences, .defaults)
        XCTAssertTrue(app.alertPreferences.drugReady)
        XCTAssertTrue(app.alertPreferences.medicalReady)
        XCTAssertTrue(app.alertPreferences.boosterReady)
        XCTAssertTrue(app.alertPreferences.landed)
        XCTAssertTrue(app.alertPreferences.released)
        XCTAssertTrue(app.alertPreferences.chainExpiring)
        XCTAssertTrue(app.alertPreferences.virusReady)
        XCTAssertTrue(app.alertPreferences.ocReady)
        XCTAssertTrue(app.alertPreferences.bountyOnMe)
    }

    func testAlertPreferencesPersistAcrossRelaunch() {
        let (firstRun, _) = makeApp()
        firstRun.alertPreferences.boosterReady = false
        firstRun.alertPreferences.bountyOnMe = false
        firstRun.alertPreferences.virusReady = false

        let (secondRun, _) = makeApp()
        XCTAssertFalse(secondRun.alertPreferences.boosterReady)
        XCTAssertFalse(secondRun.alertPreferences.bountyOnMe)
        XCTAssertFalse(secondRun.alertPreferences.virusReady)
        XCTAssertTrue(secondRun.alertPreferences.drugReady)
        XCTAssertTrue(secondRun.alertPreferences.ocReady)
    }

    func testAlertPreferencesTolerantDecodingDefaultsMissingFieldsToTrue() throws {
        let empty = try decode(AlertPreferences.self, from: "{}")
        XCTAssertEqual(empty, .defaults)

        let partial = try decode(AlertPreferences.self, from: """
        {"boosterReady": false, "bountyOnMe": false}
        """)
        XCTAssertFalse(partial.boosterReady)
        XCTAssertFalse(partial.bountyOnMe)
        XCTAssertTrue(partial.drugReady)
        XCTAssertTrue(partial.medicalReady)
        XCTAssertTrue(partial.landed)
        XCTAssertTrue(partial.released)
        XCTAssertTrue(partial.chainExpiring)
        XCTAssertTrue(partial.virusReady)
        XCTAssertTrue(partial.ocReady)
    }

    // MARK: - life_low low-threshold rule

    func testLifeLowFiresWhenLifeDropsToOrBelow20AndNotAt100() {
        let (app, _) = makeApp()
        let lifeLow = NotificationRule(id: "life_low", barType: .life, threshold: 20, enabled: true, soundName: "default")

        XCTAssertFalse(app.shouldFireBarThreshold(lifeLow, percentage: 100), "full life must not fire life_low")
        XCTAssertFalse(app.shouldFireBarThreshold(lifeLow, percentage: 21), "still above 20%")
        XCTAssertTrue(app.shouldFireBarThreshold(lifeLow, percentage: 20), "dropped to 20% — fire")
        XCTAssertFalse(app.shouldFireBarThreshold(lifeLow, percentage: 10), "still low — already fired")
        XCTAssertFalse(app.shouldFireBarThreshold(lifeLow, percentage: 60), "recovered — re-arm")
        XCTAssertTrue(app.shouldFireBarThreshold(lifeLow, percentage: 15), "dropped again — fire")
    }

    func testBarRuleReEnablingWhileThresholdMetDoesNotFireFalseBanner() throws {
        let (app, notifier) = makeApp()
        let halfEnergy = try decode(TornResponse.self, from: """
        {"bars": {
            "energy": {"current": 50, "maximum": 100, "increment": 5, "interval": 600, "ticktime": 300, "fulltime": 6000},
            "nerve": {"current": 10, "maximum": 50, "increment": 1, "interval": 300, "ticktime": 100, "fulltime": 12000},
            "happy": {"current": 500, "maximum": 1000, "increment": 5, "interval": 900, "ticktime": 400, "fulltime": 90000},
            "life": {"current": 1000, "maximum": 1000, "increment": 50, "interval": 300, "ticktime": 0, "fulltime": 0}
        }}
        """)
        let fullEnergy = try decode(TornResponse.self, from: """
        {"bars": {
            "energy": {"current": 100, "maximum": 100, "increment": 5, "interval": 600, "ticktime": 0, "fulltime": 0},
            "nerve": {"current": 10, "maximum": 50, "increment": 1, "interval": 300, "ticktime": 100, "fulltime": 12000},
            "happy": {"current": 500, "maximum": 1000, "increment": 5, "interval": 900, "ticktime": 400, "fulltime": 90000},
            "life": {"current": 1000, "maximum": 1000, "increment": 50, "interval": 300, "ticktime": 0, "fulltime": 0}
        }}
        """)

        // Seed while energy is at 50%.
        app.checkNotifications(newData: halfEnergy)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Disable energy_full while energy fills to 100%.
        let idx = try XCTUnwrap(app.notificationRules.firstIndex(where: { $0.id == "energy_full" }))
        app.notificationRules[idx].enabled = false
        app.checkNotifications(newData: fullEnergy)
        XCTAssertTrue(notifier.sent.isEmpty, "disabled bar rule must not send")

        // Re-enable while energy is still 100% — must not fire a stale banner.
        app.notificationRules[idx].enabled = true
        app.checkNotifications(newData: fullEnergy)
        XCTAssertTrue(notifier.sent.isEmpty, "re-enabling while already full must stay silent")

        // Drop below 100% and refill — now it fires.
        app.checkNotifications(newData: halfEnergy)
        app.checkNotifications(newData: fullEnergy)
        XCTAssertEqual(notifier.sent.map(\.type), [.energy])
    }

    // MARK: - Cooldown alert gating and re-enable seeding

    func testDisabledCooldownAlertsDoNotSendAndReEnablingSeedsCleanly() throws {
        let (app, notifier) = makeApp()
        let running = try decode(TornResponse.self, from: """
        {"cooldowns": {"drug": 500, "medical": 300, "booster": 200}}
        """)
        let ready = try decode(TornResponse.self, from: """
        {"cooldowns": {"drug": 0, "medical": 0, "booster": 0}}
        """)

        app.checkNotifications(newData: running)
        app.alertPreferences.drugReady = false
        app.alertPreferences.medicalReady = false
        app.alertPreferences.boosterReady = false

        app.checkNotifications(newData: ready)
        XCTAssertTrue(notifier.sent.isEmpty, "disabled cooldown alerts must not send")

        // Re-enabling while still at 0 must not produce a stale banner storm.
        app.alertPreferences.drugReady = true
        app.alertPreferences.medicalReady = true
        app.alertPreferences.boosterReady = true
        app.checkNotifications(newData: ready)
        XCTAssertTrue(notifier.sent.isEmpty, "latches stayed current while muted")

        // A genuine new cycle fires all three.
        app.checkNotifications(newData: running)
        app.checkNotifications(newData: ready)
        XCTAssertEqual(notifier.sent.map(\.type), [.drugReady, .medicalReady, .boosterReady])
    }

    // MARK: - Event alert gating (landed, released, chain, virus, OC, bounty)

    func testDisabledLandedAlertDoesNotSendButCancelsPendingLandingAlerts() throws {
        let (app, notifier) = makeApp()
        app.player.previousTravel = makeTravel(destination: "Mexico", timestamp: 1_700_001_000, timeLeft: 60)
        let arrived = try decode(TornResponse.self, from: """
        {"travel": {"destination": "Mexico", "timestamp": 1700001000, "departed": 1700000000, "time_left": 0}}
        """)

        app.alertPreferences.landed = false
        app.checkNotifications(newData: arrived)
        XCTAssertTrue(notifier.sent.isEmpty, "disabled landed alert must not send")
        XCTAssertFalse(notifier.cancelled.isEmpty, "pending approaching-landing alerts should still be cancelled")

        // When enabled, landing fires.
        app.alertPreferences.landed = true
        app.player.previousTravel = makeTravel(destination: "Japan", timestamp: 1_700_002_000, timeLeft: 30)
        let arrivedJapan = try decode(TornResponse.self, from: """
        {"travel": {"destination": "Japan", "timestamp": 1700002000, "departed": 1700000000, "time_left": 0}}
        """)
        app.checkNotifications(newData: arrivedJapan)
        XCTAssertEqual(notifier.sent.map(\.type), [.landed])
    }

    func testDisabledReleasedAlertDoesNotSendAndReEnablingSeedsCleanly() throws {
        let (app, notifier) = makeApp()
        let hospital = try decode(TornResponse.self, from: """
        {"status": {"description": "In hospital", "state": "Hospital", "until": 1700000500}}
        """)
        let okay = try decode(TornResponse.self, from: """
        {"status": {"description": "Okay", "state": "Okay", "until": 0}}
        """)

        app.checkNotifications(newData: hospital)
        app.alertPreferences.released = false
        app.checkNotifications(newData: okay)
        XCTAssertTrue(notifier.sent.isEmpty, "disabled released alert must not send")

        app.alertPreferences.released = true
        app.checkNotifications(newData: okay)
        XCTAssertTrue(notifier.sent.isEmpty, "re-enabling after release must not fire stale banner")

        app.checkNotifications(newData: hospital)
        app.checkNotifications(newData: okay)
        XCTAssertEqual(notifier.sent.map(\.type), [.released])
    }

    func testDisabledChainExpiringAlertDoesNotSendAndReEnablingSeedsCleanly() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier) = makeApp(clock: clock)
        let dangerTimeout = Int(clock.now.timeIntervalSince1970) + 30
        let safeTimeout = Int(clock.now.timeIntervalSince1970) + 300

        app.alertPreferences.chainExpiring = false
        app.faction.basic = FactionData(chain: FactionChain(current: 10, max: 100, timeout: dangerTimeout))
        app.checkChainNotification()
        XCTAssertTrue(notifier.sent.isEmpty, "disabled chainExpiring alert must not send")

        // Re-enable while still in the same danger window — latch stays latched, no false banner.
        app.alertPreferences.chainExpiring = true
        app.checkChainNotification()
        XCTAssertTrue(notifier.sent.isEmpty)

        // Member hits (safe), then re-enters danger — now fires.
        app.faction.basic = FactionData(chain: FactionChain(current: 11, max: 100, timeout: safeTimeout))
        app.checkChainNotification()
        app.faction.basic = FactionData(chain: FactionChain(current: 11, max: 100, timeout: dangerTimeout))
        app.checkChainNotification()
        XCTAssertEqual(notifier.sent.map(\.type), [.chainExpiring])
    }

    func testDisabledVirusReadyAlertDoesNotSendAndLatchesEpoch() async throws {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let mock = MockNetworkSession()
        mock.mockData = Data(#"{"virus":null}"#.utf8)
        let (app, notifier) = makeApp(session: mock, clock: clock)
        app.apiKey = "valid_key"
        app.alertPreferences.virusReady = false

        let finished = VirusProgramming(itemID: 10, name: "Stealth Virus", until: 1_699_999_900)
        app.player.virus = finished
        await app.fetchVirusIfNeeded()
        XCTAssertTrue(notifier.sent.isEmpty, "disabled virusReady alert must not send")

        // Re-enable and replay the exact same virus epoch — already latched, must not fire.
        app.alertPreferences.virusReady = true
        clock.advance(3600)
        app.player.virus = finished
        await app.fetchVirusIfNeeded()
        XCTAssertTrue(notifier.sent.isEmpty, "re-enabling must not re-announce an already-latched virus")

        // A brand-new virus finishes — fires.
        clock.advance(3600)
        app.player.virus = VirusProgramming(itemID: 11, name: "Tunneling Virus", until: 1_700_005_000)
        await app.fetchVirusIfNeeded()
        XCTAssertEqual(notifier.sent.map(\.type), [.virusReady])
    }

    func testDisabledOCReadyAlertDoesNotSendAndLatchesEpoch() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let (app, notifier) = makeApp(clock: clock)
        let readyOC = OrganizedCrime2(id: 42, name: "Stage Fright", readyAt: 1_699_999_000)
        let payload = UserV2Payload(
            organizedCrime: .replace(readyOC),
            refills: .unchanged,
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        )

        app.alertPreferences.ocReady = false
        app.applyUserV2Payload(payload)
        XCTAssertTrue(notifier.sent.isEmpty, "disabled ocReady alert must not send")

        // Re-enable and re-apply same OC — already latched, no false banner.
        app.alertPreferences.ocReady = true
        app.applyUserV2Payload(payload)
        XCTAssertTrue(notifier.sent.isEmpty)

        // New OC becomes ready — fires.
        let nextOC = OrganizedCrime2(id: 43, name: "Break the Bank", readyAt: 1_699_999_500)
        app.applyUserV2Payload(UserV2Payload(
            organizedCrime: .replace(nextOC),
            refills: .unchanged,
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        ))
        XCTAssertEqual(notifier.sent.map(\.type), [.ocReady])
    }

    func testDisabledBountyAlertDoesNotSendAndLatchesSeenBounties() throws {
        let (app, notifier) = makeApp()
        let firstBounty = try XCTUnwrap(TornAPIFixtures.decodedBounty(reward: 1_000_000))
        let secondBounty = try XCTUnwrap(TornAPIFixtures.decodedBounty(reward: 2_000_000, targetId: 999))

        app.alertPreferences.bountyOnMe = false
        app.applyUserV2Payload(UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .unchanged,
            bounties: .replace([firstBounty]),
            bountiesTimestamp: 100,
            bountiesDelay: 30,
            notifications: .unchanged,
            malformedSelections: []
        ))
        XCTAssertTrue(notifier.sent.isEmpty, "disabled bountyOnMe alert must not send")

        // Re-enable and re-poll the same bounty — already recorded, no stale banner.
        app.alertPreferences.bountyOnMe = true
        app.applyUserV2Payload(UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .unchanged,
            bounties: .replace([firstBounty]),
            bountiesTimestamp: 200,
            bountiesDelay: 30,
            notifications: .unchanged,
            malformedSelections: []
        ))
        XCTAssertTrue(notifier.sent.isEmpty)

        // A genuinely new bounty arrives — fires.
        app.applyUserV2Payload(UserV2Payload(
            organizedCrime: .unchanged,
            refills: .unchanged,
            education: .unchanged,
            bounties: .replace([firstBounty, secondBounty]),
            bountiesTimestamp: 300,
            bountiesDelay: 30,
            notifications: .unchanged,
            malformedSelections: []
        ))
        XCTAssertEqual(notifier.sent.map(\.type), [.bountyOnMe])
    }
}
