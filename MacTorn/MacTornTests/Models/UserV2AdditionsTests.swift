import XCTest
@testable import MacTorn

/// The two v2 additions: the free notification counters, and virus programming.
///
/// Both wire shapes are pinned to Torn's OpenAPI document (`UserNotificationsResponse`,
/// `UserVirusResponse`, spec 6.13.1) rather than to whatever the app happens to accept.
final class UserV2AdditionsTests: XCTestCase {

    private func decode<T: Decodable>(_ type: T.Type, _ json: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: json))
    }

    // MARK: - Notification counters

    func testDecodesTheSpecShape() throws {
        let counts = try decode(TornNotifications.self,
                                ["messages": 3, "events": 12, "awards": 1, "competition": 0])
        XCTAssertEqual(counts.messages, 3)
        XCTAssertEqual(counts.events, 12)
        XCTAssertEqual(counts.awards, 1)
        XCTAssertEqual(counts.competition, 0)
        XCTAssertEqual(counts.total, 16)
        XCTAssertTrue(counts.hasAny)
    }

    func testAllZeroCountsMeanNothingIsWaiting() {
        XCTAssertFalse(TornNotifications().hasAny)
        XCTAssertEqual(TornNotifications().total, 0)
    }

    /// Every field is `required` in the spec, so a payload missing one is a shape change
    /// worth failing on rather than quietly reading as zero.
    func testMissingFieldIsRejectedRatherThanDefaulted() {
        XCTAssertThrowsError(try decode(TornNotifications.self,
                                        ["messages": 1, "events": 2, "awards": 3]))
    }

    // MARK: - Virus programming

    private let virusJSON: [String: Any] = [
        "item": ["id": 226, "name": "Nock Virus"],
        "until": 1_700_086_400,
    ]

    func testDecodesTheNestedItemShape() throws {
        let virus = try decode(VirusProgramming.self, virusJSON)
        XCTAssertEqual(virus.itemID, 226)
        XCTAssertEqual(virus.name, "Nock Virus")
        XCTAssertEqual(virus.until, 1_700_086_400)
    }

    func testRoundTripsThroughItsOwnEncoder() throws {
        let original = try decode(VirusProgramming.self, virusJSON)
        let reencoded = try JSONDecoder().decode(VirusProgramming.self,
                                                 from: JSONEncoder().encode(original))
        XCTAssertEqual(original, reencoded)
    }

    func testCountdownIsMeasuredOnTheServerClock() throws {
        let virus = try decode(VirusProgramming.self, virusJSON)
        let serverNow = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(virus.secondsRemaining(at: serverNow), 86_400)
        XCTAssertFalse(virus.isReady(at: serverNow))
    }

    /// A countdown must never run backwards past zero — the same rule every other timer in
    /// the app follows (issue #46).
    func testAFinishedVirusReadsAsZeroNotNegative() throws {
        let virus = try decode(VirusProgramming.self, virusJSON)
        let wellPast = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertEqual(virus.secondsRemaining(at: wellPast), 0)
        XCTAssertTrue(virus.isReady(at: wellPast))
    }

    func testReadyExactlyOnTheBoundary() throws {
        let virus = try decode(VirusProgramming.self, virusJSON)
        let exactly = Date(timeIntervalSince1970: TimeInterval(virus.until))
        XCTAssertTrue(virus.isReady(at: exactly))
        XCTAssertEqual(virus.secondsRemaining(at: exactly), 0)
    }

    // MARK: - Timeline integration

    func testVirusAppearsOnTheNextActionTimelineUntilItFinishes() {
        var snapshot = NextActionSnapshot(now: 1_000)
        snapshot.virusFinishesAt = 1_600
        let events = NextActionEngine().events(from: snapshot)

        let virus = events.first { $0.category == .virus }
        XCTAssertNotNil(virus)
        XCTAssertEqual(virus?.eta, 600)
        XCTAssertFalse(virus?.isReady ?? true)
    }

    func testAFinishedVirusLeavesTheTimeline() {
        var snapshot = NextActionSnapshot(now: 2_000)
        snapshot.virusFinishesAt = 1_600
        XCTAssertNil(NextActionEngine().events(from: snapshot).first { $0.category == .virus },
                     "a past event is not an upcoming one")
    }

    func testVirusCanBeHiddenLikeAnyOtherCategory() {
        var snapshot = NextActionSnapshot(now: 1_000)
        snapshot.virusFinishesAt = 1_600
        let events = NextActionEngine().events(from: snapshot, hidden: [.virus])
        XCTAssertTrue(events.isEmpty)
    }

    func testTimelineOrdersVirusPurelyByWhenItFires() {
        var snapshot = NextActionSnapshot(now: 1_000)
        snapshot.virusFinishesAt = 1_100
        snapshot.energyFullAt = 1_500
        let categories = NextActionEngine().events(from: snapshot).map(\.category)
        XCTAssertEqual(categories, [.virus, .energy])
    }

    // MARK: - Racing

    func testActiveRaceCountdownAndCompletionBoundary() {
        let race = ActiveRace(id: 77, title: "Mudpit", finishesAt: 1_700_000_900)
        let before = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(race.secondsRemaining(at: before), 900)
        XCTAssertFalse(race.hasFinished(at: before))

        let exact = Date(timeIntervalSince1970: 1_700_000_900)
        XCTAssertEqual(race.secondsRemaining(at: exact), 0)
        XCTAssertTrue(race.hasFinished(at: exact))

        let openRace = ActiveRace(id: 78, title: "Waiting", finishesAt: nil)
        XCTAssertEqual(openRace.secondsRemaining(at: exact), 0)
        XCTAssertFalse(openRace.hasFinished(at: exact))
        XCTAssertFalse(RacingStatus(activeRace: openRace).isIdle(at: exact))
        XCTAssertTrue(RacingStatus(activeRace: nil).isIdle(at: before))
    }

    func testRacingAppearsOnTimelineWithFlagCheckeredAndCanBeHidden() {
        var snapshot = NextActionSnapshot(now: 1_000)
        snapshot.raceFinishesAt = 1_200
        snapshot.energyFullAt = 1_500
        let events = NextActionEngine().events(from: snapshot)

        XCTAssertEqual(events.map(\.category), [.racing, .energy])
        XCTAssertEqual(events.first?.title, "Race finishes")
        XCTAssertEqual(events.first?.systemImage, "flag.checkered")
        XCTAssertEqual(events.first?.eta, 200)
        XCTAssertFalse(events.first?.isReady ?? true)

        let hidden = NextActionEngine().events(from: snapshot, hidden: [.racing])
        XCTAssertEqual(hidden.map(\.category), [.energy])
    }

    func testRacingReadyEmitsReadyEventAndDoesNotDuplicateFutureEvent() {
        var readySnapshot = NextActionSnapshot(now: 1_000)
        readySnapshot.racingReady = true
        let readyEvents = NextActionEngine().events(from: readySnapshot)
        XCTAssertEqual(readyEvents.map(\.category), [.racing])
        XCTAssertTrue(readyEvents.first?.isReady == true)
        XCTAssertTrue(NextActionEngine().events(from: readySnapshot, hidden: [.racing]).isEmpty)

        var bothSnapshot = NextActionSnapshot(now: 1_000)
        bothSnapshot.raceFinishesAt = 1_300
        bothSnapshot.racingReady = true
        let bothEvents = NextActionEngine().events(from: bothSnapshot)
        XCTAssertEqual(bothEvents.filter { $0.category == .racing }.count, 1)
        XCTAssertEqual(bothEvents.first?.eta, 300)
    }

    // MARK: - Personal Drug Stats & Switzerland Rehab Estimator

    func testDecodePersonalDrugStatsDecodesValidPayloadAndRejectsMalformed() throws {
        let validJSON: [String: Any] = [
            "personalstats": [
                "drugs": [
                    "xanax": 245,
                    "overdoses": 7,
                    "rehabilitations": [
                        "amount": 42,
                        "fees": 10_500_000,
                    ],
                ],
            ],
        ]
        let validData = try JSONSerialization.data(withJSONObject: validJSON)
        let decoded = UserSnapshotService.decodePersonalDrugStats(validData, validJSON)
        XCTAssertEqual(
            decoded,
            PersonalDrugStats(
                rehabilitations: 42,
                rehabilitationFees: 10_500_000,
                xanax: 245,
                overdoses: 7
            )
        )

        // Optional fields default cleanly to 0; negative values clamp to 0.
        let minimalJSON: [String: Any] = [
            "personalstats": [
                "drugs": [
                    "rehabilitations": ["amount": -3],
                ],
            ],
        ]
        let minimal = UserSnapshotService.decodePersonalDrugStats(Data(), minimalJSON)
        XCTAssertEqual(minimal, PersonalDrugStats(rehabilitations: 0, rehabilitationFees: 0, xanax: 0, overdoses: 0))

        // Malformed or missing contract returns nil so prior good stats are preserved.
        XCTAssertNil(UserSnapshotService.decodePersonalDrugStats(Data(), [:]))
        XCTAssertNil(UserSnapshotService.decodePersonalDrugStats(Data(), ["personalstats": NSNull()]))
        XCTAssertNil(UserSnapshotService.decodePersonalDrugStats(Data(), ["personalstats": ["drugs": [:]]]))
    }

    func testRehabEstimatorBoundaryCasesAndExactVsIconAddiction() {
        // Zero addiction returns nil.
        XCTAssertNil(
            RehabEstimator.estimate(
                exactCompanyPenalty: 0,
                addictionTier: nil,
                personalDrugStats: PersonalDrugStats(rehabilitations: 42)
            )
        )

        // Zero addiction percentage directly produces zeroed safe plan.
        let zeroPlan = RehabEstimator.calculateSafeRehabs(addictionPercent: 0, lifetimeRehabs: 0)
        XCTAssertEqual(zeroPlan.totalNeeded, 0)
        XCTAssertEqual(zeroPlan.recommendedRehabs, 0)
        XCTAssertEqual(zeroPlan.leaveRehabs, 0)
        XCTAssertEqual(zeroPlan.estimatedFee, 0)

        // Moderate icon58 with 42 lifetime rehabs -> Take 3 · Leave 1 ($750,000).
        let moderateEstimate = RehabEstimator.estimate(
            exactCompanyPenalty: nil,
            addictionTier: .moderate,
            personalDrugStats: PersonalDrugStats(rehabilitations: 42)
        )
        XCTAssertEqual(moderateEstimate?.isExact, false)
        XCTAssertEqual(moderateEstimate?.addictionDisplayLabel, "Moderate (-5% to -10%)")
        XCTAssertEqual(moderateEstimate?.safePlan?.recommendedRehabs, 3)
        XCTAssertEqual(moderateEstimate?.safePlan?.leaveRehabs, 1)
        XCTAssertEqual(moderateEstimate?.safePlan?.estimatedFee, 750_000)
        XCTAssertEqual(moderateEstimate?.safePlan?.safeRehabsLabel, "Take 3 · Leave 1")

        // Zero lifetime rehabs vs. high lifetime rehabs (decay increases required sessions).
        let zeroRehabs = RehabEstimator.calculateSafeRehabs(addictionPercent: 10.0, lifetimeRehabs: 0)
        let highRehabs = RehabEstimator.calculateSafeRehabs(addictionPercent: 10.0, lifetimeRehabs: 800)
        XCTAssertEqual(zeroRehabs.totalNeeded, 5)
        XCTAssertEqual(zeroRehabs.recommendedRehabs, 4)
        XCTAssertEqual(zeroRehabs.leaveRehabs, 1)
        XCTAssertEqual(zeroRehabs.estimatedFee, 1_000_000)
        XCTAssertGreaterThan(highRehabs.totalNeeded, zeroRehabs.totalNeeded)
        XCTAssertEqual(highRehabs.leaveRehabs, 2)
        XCTAssertEqual(highRehabs.recommendedRehabs + highRehabs.leaveRehabs, highRehabs.totalNeeded)
        XCTAssertEqual(highRehabs.estimatedFee, highRehabs.recommendedRehabs * RehabEstimator.sessionFee)

        // Exact company penalty takes precedence over coarse icon tier.
        let exactEstimate = RehabEstimator.estimate(
            exactCompanyPenalty: -8,
            addictionTier: .moderate,
            personalDrugStats: PersonalDrugStats(rehabilitations: 0)
        )
        XCTAssertEqual(exactEstimate?.isExact, true)
        XCTAssertEqual(exactEstimate?.addictionDisplayLabel, "-8 penalty")
        XCTAssertEqual(exactEstimate?.safePlan?.recommendedRehabs, 3)
        XCTAssertEqual(exactEstimate?.safePlan?.estimatedFee, 750_000)

        // Missing personalstats keeps icon-based tier without fabricating safe-rehab math.
        let iconOnly = RehabEstimator.estimate(
            exactCompanyPenalty: nil,
            addictionTier: .heavy,
            personalDrugStats: nil
        )
        XCTAssertEqual(iconOnly?.addictionDisplayLabel, "Heavy (-11% to -20%)")
        XCTAssertNil(iconOnly?.safePlan)
    }
}
