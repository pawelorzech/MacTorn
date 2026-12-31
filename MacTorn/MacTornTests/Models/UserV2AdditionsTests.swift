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

    func testRehabEstimatorLowHighCountsLiveSliderAndUnavailableData() {
        // Daily addiction decay time per official Torn wiki (https://wiki.torn.com/wiki/Drugs).
        XCTAssertEqual(RehabEstimator.dailyDecayTimeLabel, "03:30 TCT")

        // Zero addiction returns nil.
        XCTAssertNil(
            RehabEstimator.estimate(
                companyAddictionPenalty: 0,
                addictionTier: nil,
                personalDrugStats: PersonalDrugStats(rehabilitations: 42),
                liveSliderMax: 4
            )
        )

        // Recommended leave count scales smoothly from low to very high lifetime rehabs
        // under inverse-linear effectiveness degradation (1 + R / 1000).
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: -10), 1)
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: 0), 1)
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: 42), 1)
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: 999), 1)
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: 1_000), 2)
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: 5_000), 6)
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: 10_000), 11)
        XCTAssertEqual(RehabEstimator.recommendedLeaveCount(lifetimeRehabs: 25_000), 26)

        // Zero or negative live slider max produces zeroed safe plan.
        let zeroPlan = RehabEstimator.calculateSafeRehabs(liveSliderMax: 0, lifetimeRehabs: 42)
        XCTAssertEqual(zeroPlan.totalAvailable, 0)
        XCTAssertEqual(zeroPlan.recommendedRehabs, 0)
        XCTAssertEqual(zeroPlan.leaveRehabs, 0)
        XCTAssertEqual(zeroPlan.estimatedFee, 0)

        let negativePlan = RehabEstimator.calculateSafeRehabs(liveSliderMax: -3, lifetimeRehabs: 0)
        XCTAssertEqual(negativePlan.totalAvailable, 0)
        XCTAssertEqual(negativePlan.recommendedRehabs, 0)

        // Low lifetime rehabs with live slider max = 4 -> Take 3 · Leave 1 ($750,000).
        let lowPlan = RehabEstimator.calculateSafeRehabs(liveSliderMax: 4, lifetimeRehabs: 42)
        XCTAssertEqual(lowPlan.totalAvailable, 4)
        XCTAssertEqual(lowPlan.recommendedRehabs, 3)
        XCTAssertEqual(lowPlan.leaveRehabs, 1)
        XCTAssertEqual(lowPlan.estimatedFee, 750_000)
        XCTAssertEqual(lowPlan.safeRehabsLabel, "Take 3 · Leave 1")

        // High lifetime rehabs (10,000) with live slider max = 20 -> leaves 11, takes 9.
        let highPlan = RehabEstimator.calculateSafeRehabs(liveSliderMax: 20, lifetimeRehabs: 10_000)
        XCTAssertEqual(highPlan.totalAvailable, 20)
        XCTAssertEqual(highPlan.leaveRehabs, 11)
        XCTAssertEqual(highPlan.recommendedRehabs, 9)
        XCTAssertEqual(highPlan.estimatedFee, 9 * RehabEstimator.sessionFee)
        XCTAssertEqual(highPlan.safeRehabsLabel, "Take 9 · Leave 11")

        // When live slider max is below the recommended leave count, recommends waiting.
        let waitPlan = RehabEstimator.calculateSafeRehabs(liveSliderMax: 5, lifetimeRehabs: 10_000)
        XCTAssertEqual(waitPlan.recommendedRehabs, 0)
        XCTAssertEqual(waitPlan.leaveRehabs, 5)
        XCTAssertEqual(waitPlan.estimatedFee, 0)
        XCTAssertEqual(waitPlan.safeRehabsLabel, "Wait · Leave 5")

        // Partial API-only data (liveSliderMax == nil) NEVER fabricates a safe rehab count/fee.
        let partialIconEstimate = RehabEstimator.estimate(
            companyAddictionPenalty: nil,
            addictionTier: .moderate,
            personalDrugStats: PersonalDrugStats(rehabilitations: 42)
        )
        XCTAssertEqual(partialIconEstimate?.isCompanyPenalty, false)
        XCTAssertEqual(partialIconEstimate?.addictionDisplayLabel, "Moderate (-5% to -10%)")
        XCTAssertEqual(partialIconEstimate?.sourceDetailPrefix, "Battle-stat penalty icon (with modifiers)")
        XCTAssertEqual(partialIconEstimate?.personalDrugStats?.rehabilitations, 42)
        XCTAssertNil(partialIconEstimate?.safePlan)

        // Company effectiveness penalty is labeled honestly (subject to modifiers, not raw addiction)
        // and still omits safePlan when liveSliderMax is unavailable.
        let companyPenaltyPartial = RehabEstimator.estimate(
            companyAddictionPenalty: -8,
            addictionTier: .moderate,
            personalDrugStats: PersonalDrugStats(rehabilitations: 10_000)
        )
        XCTAssertEqual(companyPenaltyPartial?.isCompanyPenalty, true)
        XCTAssertEqual(companyPenaltyPartial?.addictionDisplayLabel, "-8 company penalty")
        XCTAssertEqual(companyPenaltyPartial?.sourceDetailPrefix, "Company effectiveness penalty (with modifiers)")
        XCTAssertNil(companyPenaltyPartial?.safePlan)

        // When both personalDrugStats and liveSliderMax are supplied, safePlan is populated.
        let companyPenaltyWithSlider = RehabEstimator.estimate(
            companyAddictionPenalty: -8,
            addictionTier: .moderate,
            personalDrugStats: PersonalDrugStats(rehabilitations: 10_000),
            liveSliderMax: 20
        )
        XCTAssertEqual(companyPenaltyWithSlider?.safePlan?.leaveRehabs, 11)
        XCTAssertEqual(companyPenaltyWithSlider?.safePlan?.recommendedRehabs, 9)

        // Missing personalstats keeps icon-based tier and omits safePlan even if liveSliderMax is set.
        let iconOnly = RehabEstimator.estimate(
            companyAddictionPenalty: nil,
            addictionTier: .heavy,
            personalDrugStats: nil,
            liveSliderMax: 10
        )
        XCTAssertEqual(iconOnly?.addictionDisplayLabel, "Heavy (-11% to -20%)")
        XCTAssertNil(iconOnly?.personalDrugStats)
        XCTAssertNil(iconOnly?.safePlan)
    }
}
