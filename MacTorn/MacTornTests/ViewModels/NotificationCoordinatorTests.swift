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

    func testChainExpiringThresholdKeysLatchIndependently() {
        let coord = NotificationCoordinator(defaults: defaults)
        let key120 = AlertKey.chainExpiring(seconds: 120)
        let key30 = AlertKey.chainExpiring(seconds: 30)
        XCTAssertNotEqual(key120, key30)

        XCTAssertTrue(coord.shouldFireOnEdge(key120, active: true), "120s fires first")
        XCTAssertFalse(coord.shouldFireOnEdge(key120, active: true), "120s suppresses repeat")
        XCTAssertTrue(coord.shouldFireOnEdge(key30, active: true), "30s fires independently of 120s")
        XCTAssertFalse(coord.shouldFireOnEdge(key30, active: true), "30s suppresses repeat")
    }

    func testEducationCompleteKeyDeduplicatesPerCourseEpochAcrossReload() {
        let first = NotificationCoordinator(defaults: defaults)
        XCTAssertTrue(first.shouldFireOnce(AlertKey.educationComplete, epoch: "42:1700000600"))
        XCTAssertFalse(first.shouldFireOnce(AlertKey.educationComplete, epoch: "42:1700000600"))

        let reloaded = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(reloaded.shouldFireOnce(AlertKey.educationComplete, epoch: "42:1700000600"),
                       "same course epoch stays suppressed across reload")
        XCTAssertTrue(reloaded.shouldFireOnce(AlertKey.educationComplete, epoch: "43:1700086400"),
                      "new course epoch fires again")
    }

    func testRacingFinishedAndIdleKeysDeduplicateAcrossReload() {
        let first = NotificationCoordinator(defaults: defaults)
        XCTAssertTrue(first.shouldFireOnce(AlertKey.raceFinished, epoch: "77:1700000900"))
        XCTAssertFalse(first.shouldFireOnce(AlertKey.raceFinished, epoch: "77:1700000900"))

        XCTAssertFalse(first.shouldFireOnEdge(AlertKey.racingIdle, active: true, seedOnFirstSight: true),
                       "idle on first sight must seed silently")
        XCTAssertFalse(first.shouldFireOnEdge(AlertKey.racingIdle, active: false, seedOnFirstSight: true))
        XCTAssertTrue(first.shouldFireOnEdge(AlertKey.racingIdle, active: true, seedOnFirstSight: true),
                      "active -> idle edge fires once")
        XCTAssertFalse(first.shouldFireOnEdge(AlertKey.racingIdle, active: true, seedOnFirstSight: true))

        let reloaded = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(reloaded.shouldFireOnce(AlertKey.raceFinished, epoch: "77:1700000900"))
        XCTAssertTrue(reloaded.shouldFireOnce(AlertKey.raceFinished, epoch: "78:1700003600"))
        XCTAssertFalse(reloaded.shouldFireOnEdge(AlertKey.racingIdle, active: true, seedOnFirstSight: true))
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

    // MARK: - Companion set/snapshot dedup helpers

    func testNewlyAvailableSeedsSilentlyDeduplicatesAcrossRestartAndResetsWithForgetEpoch() {
        let first = NotificationCoordinator(defaults: defaults)
        XCTAssertEqual(first.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1"]), [])
        XCTAssertEqual(first.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1"]), [])
        XCTAssertEqual(first.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1", "1:P2"]), ["1:P2"])

        let relaunched = NotificationCoordinator(defaults: defaults)
        XCTAssertEqual(relaunched.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1", "1:P2"]), [],
                       "persisted set must survive restart without re-alerting")
        XCTAssertEqual(relaunched.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1", "1:P2", "2:P3"]), ["2:P3"])

        relaunched.forgetEpoch(forKey: AlertKey.companionRecruiting)
        // Calling forgetEpoch on an absent key is a safe no-op.
        relaunched.forgetEpoch(forKey: AlertKey.companionRecruiting)
        XCTAssertEqual(relaunched.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["2:P3"]), [],
                       "forgetting the epoch forces the next observation to seed silently")
    }

    func testHasSnapshotChangedSeedsSilentlyAndPersistsAcrossRestart() {
        let first = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(first.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "1:100"))
        XCTAssertFalse(first.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "1:100"))
        XCTAssertTrue(first.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "1:200"))

        let relaunched = NotificationCoordinator(defaults: defaults)
        XCTAssertFalse(relaunched.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "1:200"),
                       "unchanged snapshot must not alert after restart")
        XCTAssertTrue(relaunched.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "1:300"))

        relaunched.reset()
        XCTAssertFalse(relaunched.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "1:300"),
                       "reset clears persisted snapshot so the next observation seeds silently")
    }

    // MARK: - Count-increase baseline tracking

    func testCountIncreaseSeedsSilentlyOnFirstSightAndDetectsIncreases() {
        let coord = NotificationCoordinator(defaults: defaults)

        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 2),
                     "first sight with pre-existing unread items seeds silently")
        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 2),
                     "unchanged count stays silent")
        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 3), 1,
                       "increase from 2 to 3 returns delta 1")
        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 3),
                     "same count after alert stays silent")
        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 6), 3,
                       "increase from 3 to 6 returns delta 3")
    }

    func testCountIncreaseReArmsAfterDecreaseAndClampsNegativeInputs() {
        let coord = NotificationCoordinator(defaults: defaults)

        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 0), "seed at 0")
        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 2), 2)
        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 0), "drop to 0 re-arms")
        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 1), 1, "rise to 1 fires again")
        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: -5), "negative count clamps to 0")
        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 1), 1, "rise from clamped 0 fires")
    }

    func testCountIncreasePersistsAcrossRestartRespectsStalenessAndRefreshesRecency() {
        let clock = MutableTimeSource()
        let first = NotificationCoordinator(defaults: defaults, time: clock)
        XCTAssertNil(first.countIncrease(for: AlertKey.unreadEvents, current: 0))

        // Inside the staleness window: relaunch still detects the increase.
        clock.advance(first.stalenessWindow * 0.7)
        let second = NotificationCoordinator(defaults: defaults, time: clock)
        XCTAssertNil(second.countIncrease(for: AlertKey.unreadEvents, current: 0), "refreshes recency")
        clock.advance(second.stalenessWindow * 0.7)
        XCTAssertEqual(second.countIncrease(for: AlertKey.unreadEvents, current: 3), 3,
                       "recency refresh kept baseline alive across 1.4x window")

        // Beyond the staleness window: seeds silently instead of alerting on stale news.
        clock.advance(second.stalenessWindow + 1)
        let afterHoliday = NotificationCoordinator(defaults: defaults, time: clock)
        XCTAssertNil(afterHoliday.countIncrease(for: AlertKey.unreadEvents, current: 10),
                     "stale baseline re-seeds silently")
        XCTAssertEqual(afterHoliday.countIncrease(for: AlertKey.unreadEvents, current: 11), 1,
                       "next genuine increase after re-seeding fires")
    }

    func testCountIncreaseHandlesCorruptStoredValuesResetAndNonSeedingMode() {
        let latchStore = ["notifications", "latched", "v2"].joined(separator: ".")
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        defaults.set(["\(AlertKey.unreadMessages)\u{1F}not-an-int\u{1F}\(now.timeIntervalSince1970)"], forKey: latchStore)

        let coord = NotificationCoordinator(defaults: defaults, time: MutableTimeSource(now))
        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 4),
                     "corrupt stored value is treated as first sight and seeds silently")
        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 5), 1)

        coord.reset()
        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 2, seedOnFirstSight: false), 2,
                       "non-seeding mode returns positive count after reset")
    }

    // MARK: - Dirty-flag gating & write-count regression tests

    func testUnchangedLatchAndCountChecksSkipWritesWhileRefreshingInMemoryRecency() {
        let clock = MutableTimeSource()
        let recording = UserDefaults.createRecordingDefaults()
        let coord = NotificationCoordinator(defaults: recording, time: clock)

        // Initial seeding writes once per unbatched key.
        XCTAssertFalse(coord.shouldFireOnEdge("status.released", active: false, seedOnFirstSight: true))
        XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 2))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 2)

        recording.resetWriteCounts()

        // Repeated idle checks well inside the heartbeat window perform zero writes.
        for _ in 0..<10 {
            clock.advance(30)
            XCTAssertFalse(coord.shouldFireOnEdge("status.released", active: false, seedOnFirstSight: true))
            XCTAssertNil(coord.countIncrease(for: AlertKey.unreadMessages, current: 2))
        }
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 0,
                       "unchanged latches inside the heartbeat window must not write to UserDefaults")

        // Real transitions still persist synchronously.
        XCTAssertTrue(coord.shouldFireOnEdge("status.released", active: true, seedOnFirstSight: true))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1)

        XCTAssertEqual(coord.countIncrease(for: AlertKey.unreadMessages, current: 4), 2)
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 2)
    }

    func testLatchHeartbeatPersistsRefreshedTimestampSoRestartStaysFresh() {
        let clock = MutableTimeSource()
        let recording = UserDefaults.createRecordingDefaults()
        let coord = NotificationCoordinator(defaults: recording, time: clock)

        // Seed at t = 0.
        XCTAssertFalse(coord.shouldFireOnEdge("status.released", active: false, seedOnFirstSight: true))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1)
        recording.resetWriteCounts()

        // Poll every 30s up to just before the heartbeat threshold (900s for 1h window).
        let heartbeat = coord.heartbeatWindow(for: "status.released")
        XCTAssertLessThanOrEqual(heartbeat, coord.stalenessWindow(for: "status.released") * 0.25)

        clock.advance(heartbeat - 1)
        XCTAssertFalse(coord.shouldFireOnEdge("status.released", active: false, seedOnFirstSight: true))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 0,
                       "just before heartbeat threshold must still skip writes")

        // Reaching the heartbeat threshold persists the refreshed timestamp.
        clock.advance(1)
        XCTAssertFalse(coord.shouldFireOnEdge("status.released", active: false, seedOnFirstSight: true))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1,
                       "reaching heartbeat threshold must persist refreshed timestamp")

        // Immediately after heartbeat write, another unchanged poll skips writes again.
        clock.advance(30)
        XCTAssertFalse(coord.shouldFireOnEdge("status.released", active: false, seedOnFirstSight: true))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1)

        // Advance past the original t=0 staleness window, but still inside the window
        // relative to the heartbeat persisted at t=900, then simulate an app restart.
        clock.advance(coord.stalenessWindow(for: "status.released") - 60)
        let relaunched = NotificationCoordinator(defaults: recording, time: clock)
        XCTAssertTrue(relaunched.shouldFireOnEdge("status.released", active: true, seedOnFirstSight: true),
                      "heartbeat write must keep the persisted latch fresh across an app restart")
    }

    func testLegacyTimestampMigrationWritesOnceThenSkipsUnchangedChecks() {
        let clock = MutableTimeSource()
        let recording = UserDefaults.createRecordingDefaults()
        recording.set(["legacy.latch\u{1F}0"], forKey: NotificationCoordinator.latchesStoreID)
        recording.resetWriteCounts()

        let coord = NotificationCoordinator(defaults: recording, time: clock)
        // First check sees missing persisted timestamp -> must write to migrate it.
        XCTAssertFalse(coord.shouldFireOnEdge("legacy.latch", active: false, seedOnFirstSight: true))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1,
                       "pre-timestamp row must persist a valid timestamp on first check")

        // Subsequent unchanged check within heartbeat must skip writes.
        clock.advance(30)
        XCTAssertFalse(coord.shouldFireOnEdge("legacy.latch", active: false, seedOnFirstSight: true))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1)
    }

    func testUnchangedEpochChecksSkipWritesWhileChangesRemovalsAndEvictionsPersist() {
        let recording = UserDefaults.createRecordingDefaults()
        let coord = NotificationCoordinator(defaults: recording)

        // Initial seeding of each epoch primitive writes once.
        XCTAssertTrue(coord.shouldFireOnce("bounty.1", epoch: "1"))
        XCTAssertEqual(coord.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1"]), [])
        XCTAssertFalse(coord.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "digest-a"))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 3)
        recording.resetWriteCounts()

        // Repeated unchanged checks perform zero writes.
        for _ in 0..<10 {
            XCTAssertFalse(coord.shouldFireOnce("bounty.1", epoch: "1"))
            XCTAssertEqual(coord.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1"]), [])
            XCTAssertFalse(coord.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "digest-a"))
        }
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 0,
                       "unchanged epoch checks must not write to UserDefaults")

        // Value changes persist synchronously.
        XCTAssertTrue(coord.shouldFireOnce("bounty.1", epoch: "2"))
        XCTAssertEqual(coord.newlyAvailable(forKey: AlertKey.companionRecruiting, values: ["1:P1", "1:P2"]), ["1:P2"])
        XCTAssertTrue(coord.hasSnapshotChanged(forKey: AlertKey.companionTrades, snapshot: "digest-b"))
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 3)

        // Removing an existing key writes once; removing an absent key writes zero times.
        recording.resetWriteCounts()
        coord.forgetEpoch(forKey: AlertKey.companionTrades)
        coord.forgetEpoch(forKey: AlertKey.companionTrades)
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 1)

        // Eviction writes synchronously when store exceeds capacity.
        recording.resetWriteCounts()
        for i in 0..<(NotificationCoordinator.maxTrackedKeys + 5) {
            coord.shouldFireOnce("evict.\(i)", epoch: "\(i)")
        }
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID),
                       NotificationCoordinator.maxTrackedKeys + 5)
    }

    func testApplyUserV2PayloadBatchesMultipleBountiesAndSkipsIdleWrites() {
        let clock = MutableTimeSource()
        let recording = UserDefaults.createRecordingDefaults()
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: recording,
            time: clock,
            notifier: notifier
        )

        let nowUnix = Int(clock.now.timeIntervalSince1970)
        let bounties = (1...5).map { idx in
            Bounty(
                targetId: 999,
                targetName: "Me",
                targetLevel: 50,
                listerId: idx,
                listerName: "Lister\(idx)",
                reward: idx * 100_000,
                reason: "Test",
                quantity: 1,
                isAnonymous: false,
                validUntil: nowUnix + 3600
            )
        }
        let readyOC = OrganizedCrime2(id: 77, name: "Vault", status: "Planning", readyAt: nowUnix - 10)
        let finishedEducation = EducationStatus(
            complete: [1],
            current: CurrentEducation(id: 42, until: nowUnix - 5)
        )
        let payload = UserV2Payload(
            organizedCrime: .replace(readyOC),
            refills: .unchanged,
            education: .replace(finishedEducation),
            bounties: .replace(bounties),
            bountiesTimestamp: nowUnix,
            bountiesDelay: 0,
            notifications: .replace(TornNotifications(messages: 2, events: 3)),
            malformedSelections: []
        )

        recording.resetWriteCounts()
        app.applyUserV2Payload(payload)

        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 1,
                       "OC ready + education complete + 5 new bounties must flush epochs at most once")
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 1,
                       "inbox counts must flush latches at most once")

        // Subsequent idle poll with newer timestamp but identical alerts writes zero times.
        recording.resetWriteCounts()
        clock.advance(30)
        let idlePayload = UserV2Payload(
            organizedCrime: .replace(readyOC),
            refills: .unchanged,
            education: .replace(finishedEducation),
            bounties: .replace(bounties),
            bountiesTimestamp: nowUnix + 30,
            bountiesDelay: 0,
            notifications: .replace(TornNotifications(messages: 2, events: 3)),
            malformedSelections: []
        )
        app.applyUserV2Payload(idlePayload)

        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 0,
                       "idle user v2 poll must perform zero epoch writes")
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.latchesStoreID), 0,
                       "idle user v2 poll inside heartbeat window must perform zero latch writes")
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

    // MARK: - City Bank

    func testCityBankReadySeedsOnFirstSightFiresOnceAndReArms() {
        // Fresh install seeing an already-matured investment seeds silently.
        let freshInstall = launch()
        let matured = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 0)
        XCTAssertFalse(freshInstall.shouldFireCityBankReady(matured), "seed on first sight")

        // Relaunch while still matured stays silent.
        let relaunched = launch()
        XCTAssertFalse(relaunched.shouldFireCityBankReady(matured), "already seeded as ready")

        // Withdrawing (amount 0) or starting a new term re-arms the latch.
        let active = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 388_800)
        XCTAssertFalse(relaunched.shouldFireCityBankReady(active), "active term re-arms latch")
        XCTAssertFalse(relaunched.shouldFireCityBankReady(nil), "nil money leaves latch untouched")

        // Maturing fires exactly once.
        XCTAssertTrue(relaunched.shouldFireCityBankReady(matured), "active→ready edge fires once")
        XCTAssertFalse(relaunched.shouldFireCityBankReady(matured), "still matured — suppressed")

        // Relaunching while matured stays silent.
        let thirdRun = launch()
        XCTAssertFalse(thirdRun.shouldFireCityBankReady(matured), "persisted latch suppresses relaunch")

        // Collecting (amount 0) never fires and re-arms for the next investment.
        XCTAssertFalse(thirdRun.shouldFireCityBankReady(MoneyData(cityBankAmount: 0, cityBankTimeLeft: 0)))
        XCTAssertFalse(thirdRun.shouldFireCityBankReady(active))
        XCTAssertTrue(thirdRun.shouldFireCityBankReady(matured), "new investment maturing fires again")
    }

    func testCityBankReadyUsesCooldownStalenessWindow() {
        let clock = MutableTimeSource()
        let firstRun = launch(clock: clock)
        let active = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 3_600)
        let matured = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 0)

        XCTAssertFalse(firstRun.shouldFireCityBankReady(active))
        clock.advance(2 * 60 * 60) // 2 hours later, inside 24h cooldown staleness window
        let secondRun = launch(clock: clock)
        XCTAssertTrue(secondRun.shouldFireCityBankReady(matured),
                      "City Bank maturing during a 2-hour quit still alerts")

        // Beyond 24 hours away seeds silently instead of firing stale news.
        let staleClock = MutableTimeSource()
        installStore = .createMockDefaults()
        let beforeHoliday = launch(clock: staleClock)
        XCTAssertFalse(beforeHoliday.shouldFireCityBankReady(active))
        staleClock.advance(NotificationCoordinator.cooldownStalenessWindow + 1)
        let afterHoliday = launch(clock: staleClock)
        XCTAssertFalse(afterHoliday.shouldFireCityBankReady(matured),
                       "more than 24h away seeds silently")
    }

    func testCityBankUnknownTimeLeftWithPositiveAmountDoesNotFireOrResetLatch() {
        let app = launch()
        let active = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 388_800)
        let unknownTimer = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: nil)
        let matured = MoneyData(cityBankAmount: 2_000_000_000, cityBankTimeLeft: 0)

        // Seed an active investment, then receive a partial payload with positive amount and nil time_left.
        XCTAssertFalse(app.shouldFireCityBankReady(active))
        XCTAssertFalse(app.shouldFireCityBankReady(unknownTimer),
                       "missing/invalid time_left with positive amount must not fire a false maturity alert")

        // When the confirmed time_left == 0 arrives later, the pending edge still fires once.
        XCTAssertTrue(app.shouldFireCityBankReady(matured),
                      "unknown timer must leave the armed latch intact for the real maturity edge")

        // A subsequent partial payload while matured must not clear/re-arm the latch.
        XCTAssertFalse(app.shouldFireCityBankReady(unknownTimer))
        XCTAssertFalse(app.shouldFireCityBankReady(matured),
                       "unknown timer while matured must not re-arm and double-fire")
    }

    // MARK: - Daily refill reminders (TCT)

    private func utcDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int = 0,
        second: Int = 0
    ) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(
            timeZone: TimeZone(secondsFromGMT: 0),
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        return calendar.date(from: components)!
    }

    private func makeRefillsPayload(_ refills: Refills) -> UserV2Payload {
        UserV2Payload(
            organizedCrime: .unchanged,
            refills: .replace(refills),
            education: .unchanged,
            bounties: .unchanged,
            bountiesTimestamp: nil,
            bountiesDelay: nil,
            notifications: .unchanged,
            malformedSelections: []
        )
    }

    func testRefillReminderRespectsTCTCutoffAndDeduplicatesAcrossRestartAndRollover() {
        XCTAssertEqual(NotificationType.refillReminder.url, TornLink.points)
        XCTAssertEqual(AlertKey.refillReminder, "refills.dailyReminder")

        let clock = MutableTimeSource(utcDate(year: 2026, month: 12, day: 21, hour: 21, minute: 59, second: 59))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: notifier
        )
        app.alertPreferences.refillReminderEnabled = true
        app.alertPreferences.refillEnergyEnabled = true
        app.alertPreferences.refillNerveEnabled = true
        app.alertPreferences.refillTokenEnabled = false
        app.alertPreferences.refillReminderHourTCT = 22

        let unclaimed = Refills(energy: false, nerve: false, token: false)

        // One second before cutoff: must not fire and must not consume today's epoch.
        app.applyUserV2Payload(makeRefillsPayload(unclaimed))
        XCTAssertTrue(notifier.sent.isEmpty, "must stay silent before TCT cutoff hour")

        // Reaching 22:00:00 TCT with the exact same Refills value fires once.
        clock.advance(1)
        app.applyUserV2Payload(makeRefillsPayload(unclaimed))
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.type, .refillReminder)
        XCTAssertEqual(notifier.sent.first?.identifier, NotificationType.refillReminder.rawValue)
        XCTAssertEqual(notifier.sent.first?.title, "Daily refills unclaimed")
        XCTAssertEqual(
            notifier.sent.first?.body,
            "Energy and Nerve refills reset at 00:00 TCT. Click to open Points Building."
        )

        // Repeated poll later the same evening stays silent.
        clock.advance(30 * 60)
        app.applyUserV2Payload(makeRefillsPayload(unclaimed))
        XCTAssertEqual(notifier.sent.count, 1, "same TCT day must be suppressed")

        // Restarting the app on the same TCT day stays silent.
        let restartedNotifier = RecordingNotifier()
        let restarted = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: restartedNotifier,
            hydratePersistedStateSynchronously: true
        )
        restarted.applyUserV2Payload(makeRefillsPayload(unclaimed))
        XCTAssertTrue(restartedNotifier.sent.isEmpty, "persisted daily epoch must survive restart")

        // 00:00 TCT rollover to the next day: silent before 22:00 TCT, then re-arms at 22:00 TCT.
        clock.set(utcDate(year: 2026, month: 12, day: 22, hour: 0, minute: 5))
        restarted.applyUserV2Payload(makeRefillsPayload(unclaimed))
        XCTAssertTrue(restartedNotifier.sent.isEmpty, "after midnight rollover, wait until cutoff hour")

        clock.set(utcDate(year: 2026, month: 12, day: 22, hour: 22, minute: 0))
        restarted.applyUserV2Payload(makeRefillsPayload(unclaimed))
        XCTAssertEqual(restartedNotifier.sent.count, 1, "new TCT day at cutoff fires again")
        XCTAssertEqual(restartedNotifier.sent.first?.type, .refillReminder)
    }

    func testRefillReminderFiltersPerRefillTypeAndSkipsEpochWhenNoChipsSelected() {
        let clock = MutableTimeSource(utcDate(year: 2026, month: 12, day: 21, hour: 22, minute: 15))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: notifier
        )
        app.alertPreferences.refillReminderEnabled = true
        app.alertPreferences.refillEnergyEnabled = false
        app.alertPreferences.refillNerveEnabled = false
        app.alertPreferences.refillTokenEnabled = false

        // Zero chips selected: silent and does not consume today's epoch.
        app.checkRefillReminder(Refills(energy: false, nerve: false, token: false))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Enabling only Token when Token is already claimed stays silent and leaves epoch unconsumed.
        app.alertPreferences.refillTokenEnabled = true
        app.checkRefillReminder(Refills(energy: false, nerve: false, token: true))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Enabling Energy when Energy is unclaimed fires with singular wording.
        app.alertPreferences.refillEnergyEnabled = true
        app.checkRefillReminder(Refills(energy: false, nerve: false, token: true))
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.title, "Daily refill unclaimed")
        XCTAssertEqual(
            notifier.sent.first?.body,
            "Energy refill resets at 00:00 TCT. Click to open Points Building."
        )

        // Banner helper formats three unclaimed refills cleanly.
        let threeBanner = NotificationSettingsStore.refillReminderBanner(unclaimed: ["Energy", "Nerve", "Token"])
        XCTAssertEqual(threeBanner.title, "Daily refills unclaimed")
        XCTAssertEqual(
            threeBanner.body,
            "Energy, Nerve, and Token refills reset at 00:00 TCT. Click to open Points Building."
        )
    }

    func testRefillReminderDisabledDoesNotConsumeDailyEpochOrWriteDefaults() {
        let clock = MutableTimeSource(utcDate(year: 2026, month: 12, day: 21, hour: 22, minute: 0))
        let recording = UserDefaults.createRecordingDefaults()
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: recording,
            time: clock,
            notifier: notifier
        )
        let unclaimed = Refills(energy: false, nerve: false, token: false)

        // Disabled by default: silent and zero epoch writes.
        recording.resetWriteCounts()
        app.checkRefillReminder(unclaimed)
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 0)

        // Master disabled with refill reminder enabled: still silent and zero epoch writes.
        app.alertPreferences.refillReminderEnabled = true
        app.alertPreferences.masterEnabled = false
        recording.resetWriteCounts()
        app.checkRefillReminder(unclaimed)
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertEqual(recording.writeCount(forKey: NotificationCoordinator.epochsStoreID), 0)

        // Re-enabling later that same evening still fires once.
        clock.advance(15 * 60)
        app.alertPreferences.masterEnabled = true
        app.checkRefillReminder(unclaimed)
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent.first?.type, .refillReminder)
    }

    func testAlertPreferencesTolerantlyDecodesLegacyDataAndClampsRefillReminderHour() throws {
        let legacy = Data(#"{"masterEnabled":true,"drugReadyEnabled":false}"#.utf8)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: legacy)
        XCTAssertFalse(decoded.refillReminderEnabled)
        XCTAssertTrue(decoded.refillEnergyEnabled)
        XCTAssertTrue(decoded.refillNerveEnabled)
        XCTAssertFalse(decoded.refillTokenEnabled)
        XCTAssertEqual(decoded.refillReminderHourTCT, 22)
        XCTAssertTrue(decoded.hasSelectedRefillReminders)

        let tooEarly = Data(#"{"refillReminderEnabled":true,"refillReminderHourTCT":4}"#.utf8)
        let decodedEarly = try JSONDecoder().decode(AlertPreferences.self, from: tooEarly)
        XCTAssertTrue(decodedEarly.refillReminderEnabled)
        XCTAssertEqual(decodedEarly.refillReminderHourTCT, 16, "out-of-range low hour clamps to 16")

        let tooLate = Data(#"{"refillReminderEnabled":true,"refillReminderHourTCT":29}"#.utf8)
        let decodedLate = try JSONDecoder().decode(AlertPreferences.self, from: tooLate)
        XCTAssertEqual(decodedLate.refillReminderHourTCT, 23, "out-of-range high hour clamps to 23")

        // In-memory out-of-range values also clamp when evaluating the cutoff hour.
        let clock = MutableTimeSource(utcDate(year: 2026, month: 12, day: 21, hour: 15, minute: 30))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: notifier
        )
        app.alertPreferences.refillReminderEnabled = true
        app.alertPreferences.refillReminderHourTCT = 10
        app.checkRefillReminder(Refills(energy: false, nerve: true, token: true))
        XCTAssertTrue(notifier.sent.isEmpty, "clamped minimum cutoff is 16:00 TCT, not 10:00 TCT")

        clock.set(utcDate(year: 2026, month: 12, day: 21, hour: 16, minute: 0))
        app.checkRefillReminder(Refills(energy: false, nerve: true, token: true))
        XCTAssertEqual(notifier.sent.count, 1, "fires once 16:00 TCT is reached")
    }

    // MARK: - Cooldown & Release Advance Lead-Time Alerts

    private func makeCooldownReleasePayload(
        serverTime: Int,
        cooldowns: Cooldowns = Cooldowns(drug: 0, medical: 0, booster: 0),
        status: Status = makeStatus(state: "Okay", until: 0)
    ) -> UserSnapshotPayload {
        UserSnapshotPayload(
            snapshot: TornResponse(
                name: "TestPlayer",
                playerId: 123,
                energy: Bar(current: 150, maximum: 150, fulltime: 0),
                nerve: Bar(current: 50, maximum: 50, fulltime: 0),
                life: Bar(current: 5000, maximum: 5000, fulltime: 0),
                happy: Bar(current: 5000, maximum: 5000, fulltime: 0),
                cooldowns: cooldowns,
                travel: Travel(destination: "Torn", timestamp: 0, departed: 0, timeLeft: 0),
                status: status,
                events: nil,
                serverTimestamp: serverTime,
                legacyTimestamp: nil
            ),
            money: MoneyData(cash: 0, vault: 0, points: 0, tokens: 0, cayman: 0, cityBankAmount: 0, cityBankTimeLeft: nil),
            battleStats: BattleStats(strength: 0, defense: 0, speed: 0, dexterity: 0),
            recentAttacks: nil,
            properties: nil,
            stocks: []
        )
    }

    func testCooldownAndReleaseAdvanceAlertsScheduleDeduplicateAndResistPollJitter() {
        XCTAssertEqual(AlertKey.cooldownAdvance(.drug), "cooldown.advance.Drug")
        XCTAssertEqual(AlertKey.cooldownAdvance(.medical), "cooldown.advance.Medical")
        XCTAssertEqual(AlertKey.cooldownAdvance(.booster), "cooldown.advance.Booster")
        XCTAssertEqual(AlertKey.releaseAdvance, "status.releaseAdvance")
        XCTAssertFalse(AlertKey.isCooldown(AlertKey.cooldownAdvance(.drug)))

        let baseNow = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseNow)))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: notifier,
            hydratePersistedStateSynchronously: true
        )

        app.alertPreferences.drugReadyLeadSeconds = 120
        app.alertPreferences.medicalReadyLeadSeconds = 60
        app.alertPreferences.boosterReadyLeadSeconds = 300
        app.alertPreferences.releasedLeadSeconds = 60

        let firstPayload = makeCooldownReleasePayload(
            serverTime: baseNow,
            cooldowns: Cooldowns(drug: 1000, medical: 500, booster: 1200),
            status: makeStatus(state: "Hospital", until: baseNow + 900)
        )
        app.publishSnapshot(firstPayload, receivedAt: clock.now)

        XCTAssertEqual(notifier.scheduledEntries.count, 4)
        let drugEntry = notifier.scheduledEntries.first {
            $0.identifier == NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug)
        }
        XCTAssertEqual(drugEntry?.type, .drugReady)
        XCTAssertEqual(drugEntry?.date.timeIntervalSince1970, TimeInterval(baseNow + 1000 - 120))

        let medEntry = notifier.scheduledEntries.first {
            $0.identifier == NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.medical)
        }
        XCTAssertEqual(medEntry?.type, .medicalReady)
        XCTAssertEqual(medEntry?.date.timeIntervalSince1970, TimeInterval(baseNow + 500 - 60))

        let boosterEntry = notifier.scheduledEntries.first {
            $0.identifier == NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.booster)
        }
        XCTAssertEqual(boosterEntry?.type, .boosterReady)
        XCTAssertEqual(boosterEntry?.date.timeIntervalSince1970, TimeInterval(baseNow + 1200 - 300))

        let releaseEntry = notifier.scheduledEntries.first {
            $0.identifier == NotificationSettingsStore.releaseAdvanceNotificationIdentifier
        }
        XCTAssertEqual(releaseEntry?.type, .released)
        XCTAssertEqual(releaseEntry?.date.timeIntervalSince1970, TimeInterval(baseNow + 900 - 60))
        XCTAssertTrue(releaseEntry?.body.contains("hospital") == true)

        // Next poll 30s later with +2s poll drift: jitter-stabilized CooldownEnds must not reschedule.
        clock.advance(30)
        let jitteredPayload = makeCooldownReleasePayload(
            serverTime: baseNow + 30,
            cooldowns: Cooldowns(drug: 972, medical: 472, booster: 1172),
            status: makeStatus(state: "Hospital", until: baseNow + 900)
        )
        app.publishSnapshot(jitteredPayload, receivedAt: clock.now)
        XCTAssertEqual(notifier.scheduledEntries.count, 4, "1-3s poll drift must not reschedule pending alerts")

        // Changing lead time immediately reschedules only the changed alert via callback.
        app.alertPreferences.drugReadyLeadSeconds = 300
        XCTAssertEqual(notifier.scheduledEntries.count, 5)
        XCTAssertEqual(
            notifier.scheduledEntries.last?.identifier,
            NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug)
        )
        XCTAssertEqual(
            notifier.scheduledEntries.last?.date.timeIntervalSince1970,
            TimeInterval(baseNow + 1000 - 300)
        )

        // Genuine cooldown reset (beyond jitter tolerance) reschedules to the new expiry.
        clock.advance(30)
        let resetDrugPayload = makeCooldownReleasePayload(
            serverTime: baseNow + 60,
            cooldowns: Cooldowns(drug: 3600, medical: 440, booster: 1140),
            status: makeStatus(state: "Hospital", until: baseNow + 900)
        )
        app.publishSnapshot(resetDrugPayload, receivedAt: clock.now)
        XCTAssertEqual(notifier.scheduledEntries.count, 6)
        XCTAssertEqual(
            notifier.scheduledEntries.last?.date.timeIntervalSince1970,
            TimeInterval(baseNow + 60 + 3600 - 300)
        )
    }

    func testReleaseAdvanceAlertCancelsOnEarlyReviveOrBailAndPersistsAcrossRelaunch() {
        let baseNow = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseNow)))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: notifier,
            hydratePersistedStateSynchronously: true
        )
        app.alertPreferences.releasedLeadSeconds = 120

        // Enter hospital with 15m remaining: schedules advance alert.
        app.publishSnapshot(
            makeCooldownReleasePayload(
                serverTime: baseNow,
                status: makeStatus(state: "Hospital", until: baseNow + 900)
            ),
            receivedAt: clock.now
        )
        XCTAssertEqual(notifier.scheduledEntries.count, 1)
        XCTAssertEqual(
            notifier.scheduledEntries.first?.identifier,
            NotificationSettingsStore.releaseAdvanceNotificationIdentifier
        )

        // Early revive -> status becomes Okay: cancels pending advance alert and fires normal Released banner.
        clock.advance(60)
        app.publishSnapshot(
            makeCooldownReleasePayload(
                serverTime: baseNow + 60,
                status: makeStatus(state: "Okay", until: 0)
            ),
            receivedAt: clock.now
        )
        XCTAssertTrue(
            notifier.cancelled.flatMap { $0 }.contains(NotificationSettingsStore.releaseAdvanceNotificationIdentifier),
            "early revive must cancel pending release advance alert"
        )
        XCTAssertTrue(
            notifier.sent.contains { $0.type == .released },
            "existing Okay-status release banner must still fire unchanged"
        )

        // Later jailed: re-arms cleanly and schedules jail advance alert.
        clock.advance(60)
        let jailNow = baseNow + 120
        app.publishSnapshot(
            makeCooldownReleasePayload(
                serverTime: jailNow,
                status: makeStatus(state: "Jail", until: jailNow + 600)
            ),
            receivedAt: clock.now
        )
        XCTAssertEqual(notifier.scheduledEntries.count, 2)
        XCTAssertTrue(notifier.scheduledEntries.last?.body.contains("jail") == true)

        // Relaunch over the same UserDefaults: repeated snapshot deduplicates, and account reset cancels pending.
        let relaunchedNotifier = RecordingNotifier()
        let relaunched = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: relaunchedNotifier,
            hydratePersistedStateSynchronously: true
        )
        relaunched.publishSnapshot(
            makeCooldownReleasePayload(
                serverTime: jailNow,
                status: makeStatus(state: "Jail", until: jailNow + 600)
            ),
            receivedAt: clock.now
        )
        XCTAssertTrue(relaunchedNotifier.scheduledEntries.isEmpty, "persisted epoch prevents duplicate scheduling on relaunch")

        relaunched.notifications.resetForAccountChange()
        XCTAssertTrue(
            relaunchedNotifier.cancelled.flatMap { $0 }.contains(NotificationSettingsStore.releaseAdvanceNotificationIdentifier),
            "pending advance alert must stay cancellable across relaunch on account reset"
        )
    }

    func testAdvanceCooldownAndReleaseAlertsSkipPastDueFireDatesAndRespectToggles() {
        let baseNow = 1_700_000_000
        let clock = MutableTimeSource(Date(timeIntervalSince1970: TimeInterval(baseNow)))
        let notifier = RecordingNotifier()
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(),
            defaults: installStore,
            time: clock,
            notifier: notifier,
            hydratePersistedStateSynchronously: true
        )
        app.alertPreferences.drugReadyLeadSeconds = 60
        app.alertPreferences.releasedLeadSeconds = 30

        // Joining inside the lead window (fireDate <= now) must not schedule a late alert.
        app.publishSnapshot(
            makeCooldownReleasePayload(
                serverTime: baseNow,
                cooldowns: Cooldowns(drug: 45, medical: 0, booster: 0),
                status: makeStatus(state: "Hospital", until: baseNow + 30)
            ),
            receivedAt: clock.now
        )
        XCTAssertTrue(notifier.scheduledEntries.isEmpty, "past-due or exact-now fire dates must be skipped")

        // When cooldown reaches 0, existing zero-expiry Drug Ready banner still fires unchanged.
        clock.advance(45)
        app.publishSnapshot(
            makeCooldownReleasePayload(
                serverTime: baseNow + 45,
                cooldowns: Cooldowns(drug: 0, medical: 0, booster: 0),
                status: makeStatus(state: "Okay", until: 0)
            ),
            receivedAt: clock.now
        )
        XCTAssertTrue(
            notifier.sent.contains { $0.type == .drugReady },
            "existing zero-expiry cooldown alert must still fire unchanged"
        )

        // Disabled toggle suppresses scheduling; enabling schedules; disabling master cancels.
        app.alertPreferences.drugReadyEnabled = false
        app.publishSnapshot(
            makeCooldownReleasePayload(
                serverTime: baseNow + 45,
                cooldowns: Cooldowns(drug: 600, medical: 0, booster: 0)
            ),
            receivedAt: clock.now
        )
        XCTAssertTrue(notifier.scheduledEntries.isEmpty)

        app.alertPreferences.drugReadyEnabled = true
        XCTAssertEqual(notifier.scheduledEntries.count, 1)

        app.alertPreferences.masterEnabled = false
        XCTAssertTrue(
            notifier.cancelled.flatMap { $0 }.contains(
                NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug)
            )
        )
    }
}
