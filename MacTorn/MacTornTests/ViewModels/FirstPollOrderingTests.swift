import XCTest
@testable import MacTorn

/// The first poll of a session must not go out before MacTorn knows what the key can read.
///
/// This has been got wrong twice, in opposite directions, which is why it has its own
/// suite. First the capabilities load ran *alongside* the first fetch, so narrowing never
/// applied to the one request it exists for. Then the fix withheld the polling timer until
/// that fetch finished, which stopped a slow `/key/info` from leaking an un-narrowed
/// request but left `refreshNow` free to install a second timer during the wait — and left
/// a cancelled first fetch with no timer at all.
///
/// The invariant is therefore stated three ways below: the timer exists immediately, no
/// poll goes out while the wait is on, and the wait always ends.
@MainActor
final class FirstPollOrderingTests: XCTestCase {

    private func makeApp(_ session: NetworkSession = MockNetworkSession()) -> AppState {
        AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: MutableTimeSource()
        )
    }

    // MARK: - The timer must exist straight away

    /// `refreshNow` installs a timer whenever it finds none, so a window where
    /// `startPolling` has returned without one is a window where a manual refresh creates
    /// a duplicate and orphans whatever arrives later.
    func testStartPollingInstallsTheTimerSynchronously() {
        let app = makeApp()
        app.apiKey = "ordering-\(UUID().uuidString)"
        app.startPolling()

        XCTAssertTrue(app.pollTimer.isRunning,
                      "a caller that returns without a timer lets refreshNow create a second one")
        app.stopPolling()
    }

    // MARK: - Nothing polls while the wait is on

    func testNothingPollsWhileKeyInfoIsPendingAndManualRefreshesAreTurnedAway() async {
        let session = FirstPollRoutingSession(holdKeyInfo: true)
        let app = makeApp(session)
        defer { session.releaseKeyInfo(); app.stopPolling() }
        app.apiKey = "ordering-\(UUID().uuidString)"

        app.startPolling()
        let asked = await eventually { session.requestedPaths() == ["/v2/key/info"] }
        XCTAssertTrue(asked, "the capabilities load goes out first")

        app.refreshNow()
        app.refreshNow()
        await settle()
        XCTAssertEqual(session.requestedPaths(), ["/v2/key/info"],
                       "no poll and no second handshake may jump the capabilities load")

        session.releaseKeyInfo()
        let polled = await eventually { session.requestedPaths().contains("/user") }
        XCTAssertTrue(polled, "the first poll follows once the key is understood")
        XCTAssertEqual(session.requestedPaths().first, "/v2/key/info")
        XCTAssertEqual(session.requestedPaths().filter { $0 == "/v2/key/info" }.count, 1)
    }

    func testAManualRefreshIsAcceptedOnceTheWaitIsOver() async {
        let session = FirstPollRoutingSession(holdKeyInfo: false)
        let app = makeApp(session)
        defer { app.stopPolling() }
        app.apiKey = "ordering-\(UUID().uuidString)"
        app.startPolling()
        let firstPoll = await eventually { app.player.data != nil }
        XCTAssertTrue(firstPoll)
        XCTAssertEqual(session.userPolls(), 1)

        app.refreshNow()

        let refreshed = await eventually { session.userPolls() == 2 }
        XCTAssertTrue(refreshed, "the guard must lift, not latch")
    }

    func testSaveAndConnectRefreshRequestsKeyInfoBeforeUserData() async {
        let session = FirstPollRoutingSession(holdKeyInfo: false)
        let app = makeApp(session)
        defer { app.stopPolling() }
        app.apiKey = "save-connect-\(UUID().uuidString)"

        app.refreshNow()

        let sent = await eventually { session.requestedPaths().contains("/user") }
        XCTAssertTrue(sent)
        let paths = session.requestedPaths()
        XCTAssertEqual(paths.first, "/v2/key/info")
        XCTAssertEqual(paths.first(where: { $0 != "/v2/key/info" }), "/user")
        if let keyInfoIndex = paths.firstIndex(of: "/v2/key/info"),
           let userIndex = paths.firstIndex(of: "/user") {
            XCTAssertLessThan(keyInfoIndex, userIndex)
        } else {
            XCTFail("expected both /v2/key/info and /user in \(paths)")
        }
    }

    // MARK: - Account changes

    /// An account change must tear down the previous account's timer, or `startPolling`'s
    /// early-return guard reads the old account's state and skips establishing the
    /// ordering for the new key entirely.
    func testAnAccountChangeTearsDownThePreviousTimer() {
        let app = makeApp()
        app.apiKey = "first-\(UUID().uuidString)"
        app.startPolling()
        XCTAssertTrue(app.pollTimer.isRunning)

        app.apiKey = "second-\(UUID().uuidString)"

        XCTAssertFalse(app.pollTimer.isRunning,
                       "the old account's timer must not poll under the new account's key")
    }

    // MARK: - The wait always ends

    /// A first fetch cancelled by an account change must still unblock polling for the new
    /// key, or polling stops for the whole session; and the old key must never poll.
    func testAnAccountChangeDuringTheWaitStillLetsTheNewKeyPoll() async throws {
        let session = FirstPollRoutingSession(holdKeyInfo: true)
        let app = makeApp(session)
        defer { session.releaseKeyInfo(); app.stopPolling() }
        let oldKey = "old-\(UUID().uuidString)"
        let newKey = "new-\(UUID().uuidString)"
        app.apiKey = oldKey
        app.startPolling()
        let waiting = await eventually { session.requestedPaths() == ["/v2/key/info"] }
        XCTAssertTrue(waiting)

        app.apiKey = newKey
        app.startPolling()
        session.releaseKeyInfo()

        let polled = await eventually { session.userPolls() >= 1 }
        XCTAssertTrue(polled, "the new key must be polled even though the old wait was cancelled")
        await settle()
        for url in session.requestedURLs() where url.path == "/user" {
            XCTAssertTrue(url.query?.contains("key=\(newKey)") == true, "the old key must not poll: \(url)")
        }
    }

    func testAKeyAlreadyKnownThisSessionDoesNotWait() async {
        let session = FirstPollRoutingSession(holdKeyInfo: false)
        let app = makeApp(session)
        defer { app.stopPolling() }
        app.apiKey = "ordering-\(UUID().uuidString)"
        app.requester.adopt(TornKeyInfo.testFixture(), at: app.time.now)

        app.startPolling()

        let polled = await eventually { session.userPolls() >= 1 }
        XCTAssertTrue(polled)
        XCTAssertEqual(session.requestedPaths().filter { $0 == "/v2/key/info" }.count, 0,
                       "a validated key costs no round-trip on a later startPolling")
    }

    // MARK: - Persisted key capabilities

    func testKeyInfoCacheKeyUsesNonReversibleFingerprintWithoutRawKeyOrPlayerID() {
        let rawKey = "fingerprint-test-key-alpha"
        let key = TornRequester.keyInfoCacheKey(for: "  \(rawKey)\n ")
        XCTAssertNotNil(key)
        XCTAssertFalse(key?.contains(rawKey) ?? true, "cache key must never contain raw API key")
        XCTAssertEqual(key, TornRequester.keyInfoCacheKey(for: rawKey), "trimmed keys must map to the same fingerprint")
        XCTAssertNotEqual(key, TornRequester.keyInfoCacheKey(for: "fingerprint-test-key-beta"))
        XCTAssertNil(TornRequester.keyInfoCacheKey(for: "   "))
    }

    func testPersistedKeyInfoRestoresOnCredentialHydrationSkipsBlockingAndRefreshesInBackground() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "persisted-\(UUID().uuidString)"

        // First launch: learn and persist key capabilities (player not yet in a faction).
        let warmApp = AppState(
            session: FirstPollRoutingSession(holdKeyInfo: false),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        warmApp.apiKey = apiKey
        warmApp.requester.adopt(TornKeyInfo.testFixture(factionID: nil), at: clock.now)

        let cacheKey = try XCTUnwrap(TornRequester.keyInfoCacheKey(for: apiKey))
        XCTAssertNotNil(defaults.data(forKey: cacheKey), "adopt must persist keyInfo")
        XCTAssertFalse(cacheKey.contains(apiKey), "cache key must not embed raw API key")

        // Second launch shortly after (age < 1 hour): player has since joined faction 555.
        // Restored cache must allow user.fast immediately without blocking AND trigger a
        // non-blocking background /v2/key/info refresh on launch.
        clock.advance(10)
        let session = FirstPollRoutingSession(holdKeyInfo: true, keyInfoFactionID: 555)
        let accountSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: false
        )
        let coldApp = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: accountSession
        )
        defer { session.releaseKeyInfo(); coldApp.stopPolling() }

        XCTAssertNil(coldApp.requester.keyInfo, "before hydration, keyInfo is not yet restored")
        await coldApp.hydrateCredentialsIfNeeded()

        XCTAssertEqual(coldApp.requester.keyInfo, TornKeyInfo.testFixture(factionID: nil))
        XCTAssertTrue(coldApp.requester.isKeyInfoFromCache, "restored capabilities must be marked from cache")

        let proceededAndRefreshed = await eventually {
            session.userPolls() >= 1 && session.requestedPaths().contains("/v2/key/info")
        }
        XCTAssertTrue(
            proceededAndRefreshed,
            "returning launch must proceed immediately with user.fast while refreshing /v2/key/info in the background even when cache is fresh"
        )

        session.releaseKeyInfo()
        let pickedUpFaction = await eventually {
            coldApp.requester.keyInfo?.user.factionId == 555 && !coldApp.requester.isKeyInfoFromCache
        }
        XCTAssertTrue(pickedUpFaction, "background refresh must adopt updated faction membership")

        // Once refreshed this session, subsequent polls within 1 hour do not re-fetch /v2/key/info.
        clock.advance(60)
        coldApp.refreshNow()
        let secondPoll = await eventually { session.userPolls() >= 2 }
        XCTAssertTrue(secondPoll)
        XCTAssertEqual(
            session.requestedPaths().filter { $0 == "/v2/key/info" }.count,
            1,
            "once refreshed during the session, /v2/key/info stays fresh for 1 hour"
        )
    }

    func testKeySwitchAndSignOutRemoveOldPersistedKeyInfoAndRefreshInBackground() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let keyA = "switch-a-\(UUID().uuidString)"
        let keyB = "switch-b-\(UUID().uuidString)"

        // Seed persisted capabilities for both keyA and keyB.
        let seedA = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        seedA.apiKey = keyA
        seedA.requester.adopt(TornKeyInfo.testFixture(factionID: 100), at: clock.now)

        let seedB = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        seedB.apiKey = keyB
        seedB.requester.adopt(TornKeyInfo.testFixture(factionID: nil), at: clock.now)
        // Re-seed keyA so both entries exist before switching from keyA -> keyB.
        seedA.requester.adopt(TornKeyInfo.testFixture(factionID: 100), at: clock.now)

        let cacheKeyA = try XCTUnwrap(TornRequester.keyInfoCacheKey(for: keyA))
        let cacheKeyB = try XCTUnwrap(TornRequester.keyInfoCacheKey(for: keyB))
        XCTAssertNotNil(defaults.data(forKey: cacheKeyA))
        XCTAssertNotNil(defaults.data(forKey: cacheKeyB))

        let session = FirstPollRoutingSession(holdKeyInfo: true, keyInfoFactionID: 777)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: AccountSessionStore(
                defaults: defaults,
                credentialStore: InMemoryAPIKeyStore(keyA),
                hydrateSynchronously: true
            )
        )
        defer { session.releaseKeyInfo(); app.stopPolling() }

        // Switching from keyA to keyB must remove keyA's persisted entry and restore keyB as cached.
        let switched = await app.updateAPIKey(keyB)
        XCTAssertTrue(switched)
        XCTAssertNil(defaults.data(forKey: cacheKeyA), "old key entry must be removed from UserDefaults on key change")
        XCTAssertEqual(app.requester.keyInfo, TornKeyInfo.testFixture(factionID: nil))
        XCTAssertTrue(app.requester.isKeyInfoFromCache)

        app.startPolling()
        let switchedPollAndRefresh = await eventually {
            session.userPolls() >= 1 && session.requestedPaths().contains("/v2/key/info")
        }
        XCTAssertTrue(
            switchedPollAndRefresh,
            "key switch with restored cache must proceed with user.fast while refreshing /v2/key/info in the background"
        )

        session.releaseKeyInfo()
        let updated = await eventually {
            app.requester.keyInfo?.user.factionId == 777 && !app.requester.isKeyInfoFromCache
        }
        XCTAssertTrue(updated)

        // Signing out must remove all persisted tornKeyInfoCache.* entries from UserDefaults.
        let signedOut = await app.updateAPIKey("")
        XCTAssertTrue(signedOut)
        XCTAssertNil(defaults.data(forKey: cacheKeyB), "sign-out must remove persisted keyInfo entry")
        let remainingCacheKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("tornKeyInfoCache.") }
        XCTAssertTrue(remainingCacheKeys.isEmpty, "no tornKeyInfoCache.* entries may remain after sign-out: \(remainingCacheKeys)")
    }

    func testStalePersistedKeyInfoSkipsBlockingWaitAndRefreshesInBackground() async {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "stale-\(UUID().uuidString)"

        // Seed capabilities older than PollingSessionCoordinator.keyInfoMaxAge (3,600s).
        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        seedApp.apiKey = apiKey
        seedApp.requester.adopt(TornKeyInfo.testFixture(), at: clock.now)

        clock.advance(PollingSessionCoordinator.keyInfoMaxAge + 60)

        let session = FirstPollRoutingSession(holdKeyInfo: true)
        let accountSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: false
        )
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: accountSession
        )
        defer { session.releaseKeyInfo(); app.stopPolling() }

        await app.hydrateCredentialsIfNeeded()

        // Even while /v2/key/info is held, user.fast must proceed immediately using cached capabilities.
        let proceededWhileKeyInfoHeld = await eventually {
            session.userPolls() >= 1 && session.requestedPaths().contains("/v2/key/info")
        }
        XCTAssertTrue(
            proceededWhileKeyInfoHeld,
            "stale cached capabilities must allow user.fast immediately while refreshing key.info in the background"
        )
        session.releaseKeyInfo()
        let refreshedTimestamp = await eventually { app.requester.keyInfoLoadedAt == clock.now }
        XCTAssertTrue(refreshedTimestamp, "background refresh must update keyInfoLoadedAt")
    }

    func testCode16InvalidatesPersistedCacheAndTriggersOneCapabilityRefresh() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "code16-\(UUID().uuidString)"
        let session = FirstPollRoutingSession(holdKeyInfo: false)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        defer { app.stopPolling() }
        app.apiKey = apiKey
        app.requester.adopt(TornKeyInfo.testFixture(), at: clock.now)

        let cacheKey = try XCTUnwrap(TornRequester.keyInfoCacheKey(for: apiKey))
        XCTAssertNotNil(defaults.data(forKey: cacheKey))

        app.handleAccountError(.insufficientPermissions(code: 16, message: "Access level of this key is not high enough"), for: "faction.basic")

        XCTAssertNil(app.requester.keyInfo, "code 16 must clear in-memory keyInfo")
        XCTAssertNil(defaults.data(forKey: cacheKey), "code 16 must delete persisted keyInfo cache")

        let refreshed = await eventually {
            session.requestedPaths().filter { $0 == "/v2/key/info" }.count == 1
                && app.requester.keyInfo != nil
        }
        XCTAssertTrue(refreshed, "code 16 must trigger one capability refresh")
    }

    func testPermanentKeyErrorAndForgetKeyInfoDeletePersistedCacheAndCorruptCacheIsRemoved() throws {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "perm-\(UUID().uuidString)"
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        app.apiKey = apiKey
        app.requester.adopt(TornKeyInfo.testFixture(), at: clock.now)
        let cacheKey = try XCTUnwrap(TornRequester.keyInfoCacheKey(for: apiKey))
        XCTAssertNotNil(defaults.data(forKey: cacheKey))

        app.handlePermanentKeyError(.permanentKey(code: 2, message: "Incorrect key"))
        XCTAssertNil(app.requester.keyInfo)
        XCTAssertNil(defaults.data(forKey: cacheKey), "permanent key error must delete persisted capability cache")

        // Corrupt cache payload is ignored and removed on restore.
        defaults.set(Data("not-valid-json".utf8), forKey: cacheKey)
        app.requester.restoreCachedKeyInfo()
        XCTAssertNil(app.requester.keyInfo)
        XCTAssertNil(defaults.data(forKey: cacheKey), "corrupt cache entry must be removed")
    }

    // MARK: - Capability expansion & permission pause reconciliation

    func testSecondCode16PauseClearsAfterKeyUpgradeAdoptionWhileNonPermissionPausesSurvive() {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let app = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: clock
        )
        app.apiKey = "upgrade-\(UUID().uuidString)"

        let limited = TornKeyInfo(
            access: .init(level: 2, type: "Minimal Access", faction: false, company: false),
            user: .init(id: 42, factionId: nil, companyId: nil),
            selections: .init(
                user: ["basic", "bars"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertFalse(app.requester.adopt(limited, at: clock.now),
                       "initial adoption from nil has no prior capabilities to expand")

        // Consume the first permission retry latch and hit a second code 16 -> 3,600s pause.
        XCTAssertTrue(app.requester.gate.beginPermissionRetry(for: "faction.news"))
        app.handleAccountError(
            .insufficientPermissions(code: 16, message: "Access level of this key is not high enough"),
            for: "faction.news"
        )
        if case .paused(_, let reason) = app.requester.denial("faction.news") {
            XCTAssertEqual(reason, .insufficientPermissions)
        } else {
            XCTFail("second code 16 must pause faction.news with .insufficientPermissions")
        }

        // Non-permission pauses on other endpoints must survive capability expansion.
        app.requester.gate.pause("user.activity", for: 60, reason: .rateLimit)
        app.requester.gate.pause("user.virus", for: 3_600, reason: .ipBlocked)

        let upgraded = TornKeyInfo.testFixture(factionID: 555)
        XCTAssertTrue(app.requester.adopt(upgraded, at: clock.now),
                      "upgrading access level, faction access, and faction membership must report expansion")

        XCTAssertNil(app.requester.denial("faction.news"),
                     "permission pause must clear immediately after upgraded key adoption")
        XCTAssertTrue(app.requester.isDue("faction.news"),
                      "newly unlocked endpoint must be due immediately")
        XCTAssertTrue(app.requester.gate.beginPermissionRetry(for: "faction.news"),
                      "permission retry latch must reset after expanded capability adoption")

        if case .paused(_, let reason) = app.requester.denial("user.activity") {
            XCTAssertEqual(reason, .rateLimit)
        } else {
            XCTFail(".rateLimit pause must survive capability adoption")
        }
        if case .paused(_, let reason) = app.requester.denial("user.virus") {
            XCTAssertEqual(reason, .ipBlocked)
        } else {
            XCTFail(".ipBlocked pause must survive capability adoption")
        }
    }

    func testCode16AutomaticRefreshAfterGrantClearsPermissionPauseAndMakesEndpointDue() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = FirstPollRoutingSession(holdKeyInfo: false, keyInfoFactionID: 555)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: clock
        )
        defer { app.stopPolling() }
        app.apiKey = "code16-grant-\(UUID().uuidString)"

        // Record a recent attempt so faction.news is not due before the capability grant.
        XCTAssertNotNil(app.requester.prepare("faction.news"))
        XCTAssertFalse(app.requester.isDue("faction.news"))

        let limited = TornKeyInfo(
            access: .init(level: 2, type: "Minimal Access", faction: false, company: false),
            user: .init(id: 42, factionId: nil, companyId: nil),
            selections: .init(
                user: ["basic", "bars"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertFalse(app.requester.adopt(limited, at: clock.now))

        // Pause faction.news via a second code 16, and add a non-permission pause that must survive.
        XCTAssertTrue(app.requester.gate.beginPermissionRetry(for: "faction.news"))
        app.handleAccountError(
            .insufficientPermissions(code: 16, message: "Access level of this key is not high enough"),
            for: "faction.news"
        )
        XCTAssertTrue(app.requester.isPaused("faction.news"))
        XCTAssertFalse(app.requester.isDue("faction.news"))
        app.requester.gate.pause("user.activity", for: 60, reason: .rateLimit)

        // Trigger the automatic code-16 capability refresh path (forgetKeyInfo -> startFirstFetch -> adopt).
        app.handleAccountError(
            .insufficientPermissions(code: 16, message: "Access level of this key is not high enough"),
            for: "faction.basic"
        )
        XCTAssertNil(app.requester.keyInfo, "code 16 must invalidate active keyInfo before refreshing")

        let reconciled = await eventually {
            app.requester.keyInfo?.user.factionId == 555
                && !app.requester.isPaused("faction.news")
                && session.requestedPaths().contains("/v2/faction/news")
        }
        XCTAssertTrue(
            reconciled,
            "automatic code-16 refresh after grant must adopt expanded capabilities, clear permission pauses, make faction.news due, and fetch /v2/faction/news"
        )
        XCTAssertNil(app.requester.denial("faction.news"),
                     "paused endpoint whose capability was newly granted must no longer be denied")
        XCTAssertTrue(app.requester.gate.beginPermissionRetry(for: "faction.news"),
                      "permission retry latch must reset after automatic refresh detects capability expansion")
        if case .paused(_, let reason) = app.requester.denial("user.activity") {
            XCTAssertEqual(reason, .rateLimit)
        } else {
            XCTFail(".rateLimit pause must survive automatic code-16 capability refresh")
        }

        await settle()
        XCTAssertEqual(session.requestedPaths().filter { $0 == "/v2/key/info" }.count, 1)
        XCTAssertEqual(session.userPolls(), 1,
                       "automatic code-16 refresh must not trigger a duplicate user poll alongside startFirstFetch")
    }

    func testCode16AutomaticRefreshWithoutGrantPreservesPermissionRetryLatch() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = FirstPollRoutingSession(holdKeyInfo: false, keyInfoFactionID: nil)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: clock
        )
        defer { app.stopPolling() }
        app.apiKey = "code16-unchanged-\(UUID().uuidString)"

        let unchanged = TornKeyInfo(
            access: .init(level: 4, type: "Full Access", faction: false, company: false),
            user: .init(id: 42, factionId: nil, companyId: nil),
            selections: .init(
                user: ["basic", "bars", "cooldowns", "travel", "profile",
                       "money", "battlestats", "properties", "stocks", "icons",
                       "organizedcrime", "refills", "education", "bounties",
                       "notifications", "events", "attacks"],
                faction: [],
                market: ["itemmarket"],
                property: [],
                torn: ["stocks", "items"],
                racing: [],
                forum: [],
                key: ["info"],
                company: []
            )
        )
        app.requester.adopt(unchanged, at: clock.now)

        app.handleAccountError(
            .insufficientPermissions(code: 16, message: "Access level of this key is not high enough"),
            for: "faction.basic"
        )
        let refreshed = await eventually {
            session.requestedPaths().filter { $0 == "/v2/key/info" }.count == 1
                && app.requester.keyInfo != nil
        }
        XCTAssertTrue(refreshed)

        // A second code 16 after an unchanged refresh must pause instead of retrying again.
        app.handleAccountError(
            .insufficientPermissions(code: 16, message: "Access level of this key is not high enough"),
            for: "faction.basic"
        )
        if case .paused(_, let reason) = app.requester.denial("faction.basic") {
            XCTAssertEqual(reason, .insufficientPermissions)
        } else {
            XCTFail("unchanged code-16 refresh must preserve permissionRetryAttempted so a second code 16 pauses")
        }
    }

    func testValidateKeyClearsPermissionPauseAndTriggersFollowUpFetch() async {
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let session = FirstPollRoutingSession(holdKeyInfo: false, keyInfoFactionID: 555)
        let app = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: .createMockDefaults(),
            time: clock
        )
        defer { app.stopPolling() }
        app.apiKey = "validate-upgrade-\(UUID().uuidString)"

        let limited = TornKeyInfo(
            access: .init(level: 2, type: "Minimal Access", faction: false, company: false),
            user: .init(id: 42, factionId: nil, companyId: nil),
            selections: .init(
                user: ["basic", "bars"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        app.requester.adopt(limited, at: clock.now)
        XCTAssertTrue(app.requester.gate.beginPermissionRetry(for: "faction.basic"))
        app.handleAccountError(
            .insufficientPermissions(code: 16, message: "Access level of this key is not high enough"),
            for: "faction.basic"
        )
        XCTAssertTrue(app.requester.isPaused("faction.basic"))

        await app.validateKey()

        XCTAssertEqual(app.requester.keyInfo?.user.factionId, 555)
        XCTAssertFalse(app.requester.isPaused("faction.basic"),
                       "validating upgraded key must clear active permission pause")
        let refetched = await eventually { session.userPolls() >= 1 }
        XCTAssertTrue(refetched, "validating upgraded key must trigger a follow-up data fetch")
    }

    func testStartupWithStaleCachedCapabilitiesRefetchesOnceLiveCapabilitiesExpand() async {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "stale-expand-\(UUID().uuidString)"

        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        seedApp.apiKey = apiKey
        seedApp.requester.adopt(TornKeyInfo.testFixture(factionID: nil), at: clock.now)

        clock.advance(10)
        let session = FirstPollRoutingSession(holdKeyInfo: true, keyInfoFactionID: 555)
        let accountSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: false
        )
        let coldApp = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: accountSession
        )
        defer { session.releaseKeyInfo(); coldApp.stopPolling() }

        await coldApp.hydrateCredentialsIfNeeded()

        let initialPoll = await eventually {
            session.userPolls() == 1 && session.requestedPaths().contains("/v2/key/info")
        }
        XCTAssertTrue(initialPoll, "cold launch must start polling immediately from cached capabilities")

        session.releaseKeyInfo()
        let refetched = await eventually {
            coldApp.requester.keyInfo?.user.factionId == 555
                && !coldApp.requester.isKeyInfoFromCache
                && session.userPolls() >= 2
        }
        XCTAssertTrue(refetched, "expanded live capabilities must trigger a follow-up fetch")
    }

    func testStartupWithUnchangedCachedCapabilitiesDoesNotTriggerDuplicatePoll() async {
        let defaults = UserDefaults.createMockDefaults()
        let clock = MutableTimeSource(Date(timeIntervalSince1970: 1_700_000_000))
        let apiKey = "unchanged-cache-\(UUID().uuidString)"

        // Exact match for FirstPollRoutingSession(holdKeyInfo: true, keyInfoFactionID: nil).
        let cachedInfo = TornKeyInfo(
            access: .init(level: 4, type: "Full Access", faction: false, company: false),
            user: .init(id: 42, factionId: nil, companyId: nil),
            selections: .init(
                user: ["basic", "bars", "cooldowns", "travel", "profile",
                       "money", "battlestats", "properties", "stocks", "icons",
                       "organizedcrime", "refills", "education", "bounties",
                       "notifications", "events", "attacks"],
                faction: [],
                market: ["itemmarket"],
                property: [],
                torn: ["stocks", "items"],
                racing: [],
                forum: [],
                key: ["info"],
                company: []
            )
        )

        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock
        )
        seedApp.apiKey = apiKey
        seedApp.requester.adopt(cachedInfo, at: clock.now)

        clock.advance(10)
        let session = FirstPollRoutingSession(holdKeyInfo: true, keyInfoFactionID: nil)
        let accountSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: false
        )
        let coldApp = AppState(
            session: session,
            connectivity: ControllableConnectivity(connected: true),
            defaults: defaults,
            time: clock,
            accountSession: accountSession
        )
        defer { session.releaseKeyInfo(); coldApp.stopPolling() }

        await coldApp.hydrateCredentialsIfNeeded()

        let initialPoll = await eventually {
            session.userPolls() == 1 && session.requestedPaths().contains("/v2/key/info")
        }
        XCTAssertTrue(initialPoll)

        session.releaseKeyInfo()
        let liveAdopted = await eventually { !coldApp.requester.isKeyInfoFromCache }
        XCTAssertTrue(liveAdopted)

        await settle()
        XCTAssertEqual(session.userPolls(), 1,
                       "unchanged live capabilities must not trigger a redundant second startup poll")
    }

    func testKeyInfoExpandsCapabilitiesAndNewlyUnlockedEndpointsCoverAllDimensions() {
        let base = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: false, company: false),
            user: .init(id: 42, factionId: nil, companyId: nil),
            selections: .init(
                user: ["bars"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertFalse(base.expandsCapabilities(over: base))
        XCTAssertTrue(base.newlyUnlockedEndpointIDs(over: base).isEmpty)

        // Access level upgrade unlocks dedicated minimal endpoints.
        let minimal = TornKeyInfo(
            access: .init(level: 2, type: "Custom", faction: false, company: false),
            user: base.user,
            selections: base.selections
        )
        XCTAssertTrue(minimal.expandsCapabilities(over: base))
        XCTAssertTrue(minimal.newlyUnlockedEndpointIDs(over: base).contains("user.virus"))

        // Switching from Custom to standard key unlocks dedicated required-capability endpoints.
        let standard = TornKeyInfo(
            access: .init(level: 1, type: "Public Only", faction: false, company: false),
            user: base.user,
            selections: base.selections
        )
        XCTAssertTrue(standard.expandsCapabilities(over: base))
        XCTAssertTrue(standard.newlyUnlockedEndpointIDs(over: base).contains("user.races"))

        // Custom key gaining a dedicated capability unlocks that endpoint.
        let customWithRaces = TornKeyInfo(
            access: base.access,
            user: base.user,
            selections: .init(
                user: ["bars", "races"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertTrue(customWithRaces.expandsCapabilities(over: base))
        XCTAssertTrue(customWithRaces.newlyUnlockedEndpointIDs(over: base).contains("user.races"))

        // Faction membership and faction API access expansion.
        let withFaction = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: true, company: false),
            user: .init(id: 42, factionId: 555, companyId: nil),
            selections: base.selections
        )
        XCTAssertTrue(withFaction.expandsCapabilities(over: base))
        let factionUnlocked = Set(withFaction.newlyUnlockedEndpointIDs(over: base))
        XCTAssertTrue(factionUnlocked.contains("faction.basic"))
        XCTAssertTrue(factionUnlocked.contains("faction.news"))

        // Company membership and company API access expansion.
        let withCompany = TornKeyInfo(
            access: .init(level: 1, type: "Custom", faction: false, company: true),
            user: .init(id: 42, factionId: nil, companyId: 98765),
            selections: base.selections
        )
        XCTAssertTrue(withCompany.expandsCapabilities(over: base))
        let companyUnlocked = Set(withCompany.newlyUnlockedEndpointIDs(over: base))
        XCTAssertTrue(companyUnlocked.contains("company.profile"))
        XCTAssertTrue(companyUnlocked.contains("company.employees"))
        XCTAssertTrue(companyUnlocked.contains("company.stock"))

        // Selection expansion unlocks selection-bearing endpoints.
        let withActivity = TornKeyInfo(
            access: base.access,
            user: base.user,
            selections: .init(
                user: ["bars", "events"], faction: [], market: [], property: [],
                torn: [], racing: [], forum: [], key: ["info"], company: []
            )
        )
        XCTAssertTrue(withActivity.expandsCapabilities(over: base))
        XCTAssertTrue(withActivity.newlyUnlockedEndpointIDs(over: base).contains("user.activity"))
    }
}

private final class FirstPollRoutingSession: NetworkSession, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private var held: [CheckedContinuation<Void, Never>] = []
    private var holding: Bool
    private let keyInfoFactionID: Int?

    /// With `holdKeyInfo`, `/key/info` stays unanswered until `releaseKeyInfo()`.
    init(holdKeyInfo: Bool, keyInfoFactionID: Int? = nil) {
        holding = holdKeyInfo
        self.keyInfoFactionID = keyInfoFactionID
    }

    func requestedURLs() -> [URL] { lock.withLock { urls } }
    func requestedPaths() -> [String] { requestedURLs().map(\.path) }
    /// Fast user polls only: the fan-out also sends row-based `/user` calls without `bars`.
    func userPolls() -> Int {
        requestedURLs().filter { $0.path == "/user" && ($0.query ?? "").contains("bars") }.count
    }

    func releaseKeyInfo() {
        let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            holding = false
            defer { held = [] }
            return held
        }
        pending.forEach { $0.resume() }
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        let url = request.url ?? URL(string: "https://api.torn.com")!
        lock.withLock { urls.append(url) }
        if url.path == "/v2/key/info" {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if holding { held.append(continuation); return false }
                    return true
                }
                if resumeNow { continuation.resume() }
            }
        }
        let json: [String: Any]
        if url.path == "/v2/key/info" {
            json = [
                "info": [
                    "access": ["level": 4, "type": "Full Access", "faction": keyInfoFactionID != nil,
                               "company": false],
                    "user": ["id": 42,
                             "faction_id": keyInfoFactionID.map { $0 as Any } ?? NSNull(),
                             "company_id": NSNull()],
                    "selections": [
                        "user": ["basic", "bars", "cooldowns", "travel", "profile",
                                 "money", "battlestats", "properties", "stocks", "icons",
                                 "organizedcrime", "refills", "education", "bounties",
                                 "notifications", "events", "attacks"],
                        "faction": [], "market": ["itemmarket"], "property": [],
                        "torn": ["stocks", "items"], "racing": [], "forum": [],
                        "key": ["info"], "company": [],
                    ],
                ],
            ]
        } else {
            json = TornAPIFixtures.validFullResponse()
        }
        let data = try TornAPIFixtures.toData(json)
        let response = HTTPURLResponse(url: url, statusCode: 200,
                                       httpVersion: nil, headerFields: nil)!
        return (data, response)
    }
}

// MARK: - Fixtures

extension TornKeyInfo {
    /// A Full Access key, decoded through the real decoder so the shape stays honest.
    static func testFixture(factionID: Int? = 100) -> TornKeyInfo {
        let json: [String: Any] = [
            "info": [
                "access": ["level": 4, "type": "Full Access", "faction": true, "company": false,
                           "log": ["custom_permissions": false, "available": []]],
                "user": ["id": 42,
                         "faction_id": factionID.map { $0 as Any } ?? NSNull(),
                         "company_id": NSNull()],
                "selections": [
                    "user": ["basic", "bars", "cooldowns", "travel", "profile", "money",
                             "battlestats", "properties", "stocks", "icons", "organizedcrime",
                             "refills", "education", "bounties", "notifications",
                             "events", "attacks"],
                    "faction": ["basic", "chain"],
                    "market": ["itemmarket"],
                    "property": [],
                    "torn": ["stocks", "items"],
                    "racing": [],
                    "forum": [],
                    "key": ["info"],
                    "company": [],
                ],
            ],
        ]
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(TornKeyInfo.Response.self, from: data).info
    }
}
