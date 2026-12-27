import XCTest
@testable import MacTorn

final class TravelConflictEvaluatorTests: XCTestCase {
    private let now = 1_700_000_000

    private func makeSnapshot(_ configure: (inout NextActionSnapshot) -> Void) -> NextActionSnapshot {
        var snapshot = NextActionSnapshot(now: now)
        configure(&snapshot)
        return snapshot
    }

    // MARK: - All Six Tracked Deadlines & Flight Methods

    func testFlagsAllSixTrackedDeadlinesForStandardAndAirstripMethods() {
        // Mexico: standard = 24m one-way (48m = 2,880s RT), airstrip = 17m one-way (34m = 2,040s RT)
        // Hawaii: standard = 127m one-way (254m = 15,240s RT), airstrip = 89m one-way (178m = 10,680s RT)
        let cases: [(NextActionCategory, (inout NextActionSnapshot, Int) -> Void, TravelTimerConflict.Severity)] = [
            (.energy, { $0.energyFullAt = $1 }, .bar),
            (.nerve, { $0.nerveFullAt = $1 }, .bar),
            (.drug, { $0.drugReadyAt = $1 }, .urgent),
            (.medical, { $0.medicalReadyAt = $1 }, .urgent),
            (.booster, { $0.boosterReadyAt = $1 }, .urgent),
            (.organizedCrime, { $0.ocReadyAt = $1 }, .urgent),
        ]

        for (category, setDeadline, expectedSeverity) in cases {
            // Deadline at 40m (2,400s): overlaps Mexico standard (48m RT), safe for Mexico airstrip (34m RT)
            let snapshot = makeSnapshot { setDeadline(&$0, now + 40 * 60) }

            let standardConflicts = TravelConflictEvaluator.conflicts(
                for: .mexico,
                method: .standard,
                snapshot: snapshot
            )
            XCTAssertEqual(standardConflicts.map(\.category), [category], "Expected \(category) conflict for standard Mexico")
            XCTAssertEqual(standardConflicts.first?.severity, expectedSeverity)

            let airstripConflicts = TravelConflictEvaluator.conflicts(
                for: .mexico,
                method: .airstrip,
                snapshot: snapshot
            )
            XCTAssertTrue(airstripConflicts.isEmpty, "Expected no \(category) conflict for airstrip Mexico")

            // Both methods conflict for Hawaii (178m airstrip RT / 254m standard RT)
            XCTAssertEqual(
                TravelConflictEvaluator.conflicts(for: .hawaii, method: .airstrip, snapshot: snapshot).map(\.category),
                [category]
            )
            XCTAssertEqual(
                TravelConflictEvaluator.conflicts(for: .hawaii, method: .standard, snapshot: snapshot).map(\.category),
                [category]
            )
        }
    }

    func testExactRoundTripBoundaryAndOptionalVarianceMargin() {
        // Mexico airstrip: 17m * 2 = 34m = 2,040s
        let exactBoundary = makeSnapshot { $0.drugReadyAt = now + 2_040 }
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(for: .mexico, method: .airstrip, snapshot: exactBoundary).map(\.category),
            [.drug]
        )

        // 1 second after round-trip return is conflict-free under base math,
        // but flagged when the +3% variance safety margin is requested.
        let oneSecondAfter = makeSnapshot { $0.drugReadyAt = now + 2_041 }
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .mexico, method: .airstrip, snapshot: oneSecondAfter).isEmpty
        )
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(
                for: .mexico,
                method: .airstrip,
                snapshot: oneSecondAfter,
                includeVarianceMargin: true
            ).map(\.category),
            [.drug]
        )
    }

    func testRoundTripSecondsAndConflictThresholdsForWLTAndBusinessClass() {
        // South Africa round-trip durations:
        // Airstrip = 197m * 2 = 394m (6h 34m = 23,640s)
        // WLT = 141m * 2 = 282m (4h 42m = 16,920s)
        // Business Class = 85m * 2 = 170m (2h 50m = 10,200s)
        XCTAssertEqual(TravelConflictEvaluator.roundTripSeconds(for: .southAfrica, method: .airstrip), 23_640)
        XCTAssertEqual(TravelConflictEvaluator.roundTripSeconds(for: .southAfrica, method: .wlt), 16_920)
        XCTAssertEqual(TravelConflictEvaluator.roundTripSeconds(for: .southAfrica, method: .businessClass), 10_200)

        // Deadline in 5h (18,000s): conflicts on Airstrip, safe on WLT and Business Class.
        let fiveHourDeadline = makeSnapshot { $0.drugReadyAt = now + 5 * 3_600 }
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(for: .southAfrica, method: .airstrip, snapshot: fiveHourDeadline).map(\.category),
            [.drug]
        )
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .southAfrica, method: .wlt, snapshot: fiveHourDeadline).isEmpty
        )
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .southAfrica, method: .businessClass, snapshot: fiveHourDeadline).isEmpty
        )

        // Deadline in 3h (10,800s): conflicts on WLT, safe on Business Class.
        let threeHourDeadline = makeSnapshot { $0.drugReadyAt = now + 3 * 3_600 }
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(for: .southAfrica, method: .wlt, snapshot: threeHourDeadline).map(\.category),
            [.drug]
        )
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .southAfrica, method: .businessClass, snapshot: threeHourDeadline).isEmpty
        )

        // Exact boundary and +3% variance margin for Mexico WLT (12m * 2 = 1,440s)
        // and Mexico Business Class (7m * 2 = 840s).
        let wltExact = makeSnapshot { $0.energyFullAt = now + 1_440 }
        let wltAfter = makeSnapshot { $0.energyFullAt = now + 1_441 }
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(for: .mexico, method: .wlt, snapshot: wltExact).map(\.category),
            [.energy]
        )
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .mexico, method: .wlt, snapshot: wltAfter).isEmpty
        )
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(
                for: .mexico,
                method: .wlt,
                snapshot: wltAfter,
                includeVarianceMargin: true
            ).map(\.category),
            [.energy]
        )

        let businessExact = makeSnapshot { $0.energyFullAt = now + 840 }
        let businessAfter = makeSnapshot { $0.energyFullAt = now + 841 }
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(for: .mexico, method: .businessClass, snapshot: businessExact).map(\.category),
            [.energy]
        )
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .mexico, method: .businessClass, snapshot: businessAfter).isEmpty
        )
        XCTAssertEqual(
            TravelConflictEvaluator.conflicts(
                for: .mexico,
                method: .businessClass,
                snapshot: businessAfter,
                includeVarianceMargin: true
            ).map(\.category),
            [.energy]
        )
    }

    // MARK: - Hidden Categories, Expired Deadlines & Empty Snapshots

    func testHiddenCategoriesProduceZeroConflicts() {
        let snapshot = makeSnapshot {
            $0.energyFullAt = now + 600
            $0.drugReadyAt = now + 900
            $0.ocReadyAt = now + 1_200
        }

        let hidden: Set<NextActionCategory> = [.energy, .drug, .organizedCrime]
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .southAfrica, method: .standard, snapshot: snapshot, hidden: hidden).isEmpty
        )
        XCTAssertTrue(
            TravelConflictEvaluator.summariesByDestination(method: .standard, snapshot: snapshot, hidden: hidden).isEmpty
        )
        XCTAssertTrue(
            TravelConflictEvaluator.conflictingDestinations(method: .standard, snapshot: snapshot, hidden: hidden).isEmpty
        )

        // Hiding only drug leaves energy and OC intact
        let partiallyHidden = TravelConflictEvaluator.conflicts(
            for: .mexico,
            method: .standard,
            snapshot: snapshot,
            hidden: [.drug]
        )
        XCTAssertEqual(partiallyHidden.map(\.category), [.energy, .organizedCrime])
    }

    func testExpiredDeadlinesAndEmptySnapshotsProduceZeroConflicts() {
        let empty = NextActionSnapshot(now: now)
        XCTAssertTrue(TravelConflictEvaluator.activeDeadlines(in: empty).isEmpty)
        XCTAssertTrue(TravelConflictEvaluator.summariesByDestination(method: .standard, snapshot: empty).isEmpty)
        XCTAssertTrue(TravelConflictEvaluator.conflictingDestinations(method: .airstrip, snapshot: empty).isEmpty)

        let expired = makeSnapshot {
            $0.energyFullAt = now - 60
            $0.nerveFullAt = now
            $0.drugReadyAt = 0
            $0.medicalReadyAt = now - 1
            $0.boosterReadyAt = now
            $0.ocReadyAt = now - 3_600
        }
        XCTAssertTrue(TravelConflictEvaluator.activeDeadlines(in: expired).isEmpty)
        XCTAssertNil(TravelConflictEvaluator.summary(for: .southAfrica, method: .standard, snapshot: expired))
    }

    func testUntrackedNextActionCategoriesDoNotTriggerTravelConflicts() {
        let snapshot = makeSnapshot {
            $0.happyFullAt = now + 300
            $0.lifeFullAt = now + 300
            $0.travelArrivalAt = now + 300
            $0.hospitalReleaseAt = now + 300
            $0.jailReleaseAt = now + 300
            $0.educationEndsAt = now + 300
            $0.chainTimeoutAt = now + 300
            $0.virusFinishesAt = now + 300
            $0.cityBankMaturesAt = now + 300
            $0.raceFinishesAt = now + 300
            $0.refillsAvailable = true
            $0.stockBonusReady = true
            $0.cityBankReady = true
            $0.racingReady = true
        }

        XCTAssertTrue(TravelConflictEvaluator.activeDeadlines(in: snapshot).isEmpty)
        XCTAssertTrue(TravelConflictEvaluator.summariesByDestination(method: .standard, snapshot: snapshot).isEmpty)
    }

    // MARK: - Severity, Sorting & Formatting

    func testSeverityEscalatesToUrgentWhenAnyConflictIsCooldownOrOC() {
        // Soonest is Energy (bar), second is Drug (urgent) -> overall severity must be .urgent
        // and headline must surface the urgent Drug timer directly.
        let mixed = makeSnapshot {
            $0.energyFullAt = now + 1_200 // 20m
            $0.drugReadyAt = now + 1_800  // 30m
        }
        let mixedSummary = TravelConflictEvaluator.summary(for: .mexico, method: .standard, snapshot: mixed)
        XCTAssertEqual(mixedSummary?.soonest.category, .energy)
        XCTAssertEqual(mixedSummary?.headline.category, .drug)
        XCTAssertEqual(mixedSummary?.additionalCount, 1)
        XCTAssertEqual(mixedSummary?.severity, .urgent)
        XCTAssertEqual(mixedSummary?.inlineLabel, "Drug in 30m · +1 more")
        XCTAssertEqual(
            mixedSummary?.tooltipSummary,
            "Overlaps round trip:\nEnergy full in 20m\nDrug ready in 30m"
        )
        XCTAssertEqual(
            mixedSummary?.spokenSummary,
            "Conflicts with Energy full in 20 minutes and Drug ready in 30 minutes"
        )

        // Bars only -> .bar severity, headline falls back to soonest bar conflict
        let barsOnly = makeSnapshot {
            $0.energyFullAt = now + 2 * 3600 + 10 * 60 // 2h 10m
            $0.nerveFullAt = now + 2 * 3600 + 30 * 60  // 2h 30m
        }
        let hawaiiSummary = TravelConflictEvaluator.summary(for: .hawaii, method: .airstrip, snapshot: barsOnly)
        XCTAssertEqual(hawaiiSummary?.severity, .bar)
        XCTAssertEqual(hawaiiSummary?.headline.category, .energy)
        XCTAssertEqual(hawaiiSummary?.inlineLabel, "Energy in 2h 10m · +1 more")
        XCTAssertEqual(
            hawaiiSummary?.tooltipSummary,
            "Overlaps round trip:\nEnergy full in 2h 10m\nNerve full in 2h 30m"
        )
        XCTAssertEqual(
            hawaiiSummary?.spokenSummary,
            "Conflicts with Energy full in 2 hours 10 minutes and Nerve full in 2 hours 30 minutes"
        )
    }

    func testUrgentHeadlineSelectsSoonestUrgentConflictWhenBarsAreEarlier() {
        let mixed = makeSnapshot {
            $0.energyFullAt = now + 10 * 60   // 10m (.bar)
            $0.nerveFullAt = now + 15 * 60    // 15m (.bar)
            $0.medicalReadyAt = now + 25 * 60 // 25m (.urgent)
            $0.ocReadyAt = now + 40 * 60      // 40m (.urgent)
        }
        let summary = TravelConflictEvaluator.summary(for: .mexico, method: .standard, snapshot: mixed)
        XCTAssertEqual(summary?.soonest.category, .energy)
        XCTAssertEqual(summary?.headline.category, .medical)
        XCTAssertEqual(summary?.severity, .urgent)
        XCTAssertEqual(summary?.inlineLabel, "Medical in 25m · +3 more")
        XCTAssertEqual(
            summary?.tooltipSummary,
            "Overlaps round trip:\nEnergy full in 10m\nNerve full in 15m\nMedical ready in 25m\nOrganized crime ready in 40m"
        )
        XCTAssertEqual(
            summary?.spokenSummary,
            "Conflicts with Energy full in 10 minutes, Nerve full in 15 minutes, Medical ready in 25 minutes, and Organized crime ready in 40 minutes"
        )
    }

    func testInlineAndSpokenFormattingForSingleAndMultipleConflicts() {
        let singleOC = makeSnapshot {
            $0.ocReadyAt = now + 45 // <1m
        }
        let singleSummary = TravelConflictEvaluator.summary(for: .mexico, method: .airstrip, snapshot: singleOC)
        XCTAssertEqual(singleSummary?.headline.category, .organizedCrime)
        XCTAssertEqual(singleSummary?.inlineLabel, "OC in <1m")
        XCTAssertEqual(
            singleSummary?.tooltipSummary,
            "Overlaps round trip: Organized crime ready in <1m"
        )
        XCTAssertEqual(
            singleSummary?.spokenSummary,
            "Conflicts with Organized crime ready in less than 1 minute"
        )

        let threeConflicts = makeSnapshot {
            $0.drugReadyAt = now + 72 * 60       // 1h 12m
            $0.medicalReadyAt = now + 90 * 60    // 1h 30m
            $0.boosterReadyAt = now + 120 * 60   // 2h
        }
        let ukSummary = TravelConflictEvaluator.summary(
            for: .unitedKingdom,
            method: .airstrip,
            snapshot: threeConflicts
        )
        XCTAssertEqual(ukSummary?.headline.category, .drug)
        XCTAssertEqual(ukSummary?.inlineLabel, "Drug in 1h 12m · +2 more")
        XCTAssertEqual(
            ukSummary?.tooltipSummary,
            "Overlaps round trip:\nDrug ready in 1h 12m\nMedical ready in 1h 30m\nBooster ready in 2h"
        )
        XCTAssertEqual(
            ukSummary?.spokenSummary,
            "Conflicts with Drug ready in 1 hour 12 minutes, Medical ready in 1 hour 30 minutes, and Booster ready in 2 hours"
        )
        XCTAssertEqual(TravelConflictEvaluator.compactDuration(2 * 3600), "2h")
        XCTAssertEqual(TravelConflictEvaluator.compactDuration(26 * 3600), "1d 2h")
        XCTAssertEqual(TravelConflictEvaluator.compactDuration(24 * 3600), "1d")
    }

    func testSummariesByDestinationAndConflictingDestinationsMatchAcrossAllDestinations() {
        // Deadline in 60m (3,600s) under airstrip:
        // Safe: Mexico (34m RT), Cayman Islands (46m RT), Canada (54m RT)
        // Conflicting: Hawaii (178m RT) and everything farther (8 destinations)
        let snapshot = makeSnapshot { $0.energyFullAt = now + 60 * 60 }

        let summaries = TravelConflictEvaluator.summariesByDestination(method: .airstrip, snapshot: snapshot)
        let conflicting = TravelConflictEvaluator.conflictingDestinations(method: .airstrip, snapshot: snapshot)

        XCTAssertEqual(Set(summaries.keys), conflicting)
        XCTAssertFalse(conflicting.contains(.mexico))
        XCTAssertFalse(conflicting.contains(.caymanIslands))
        XCTAssertFalse(conflicting.contains(.canada))
        XCTAssertTrue(conflicting.contains(.hawaii))
        XCTAssertTrue(conflicting.contains(.southAfrica))
        XCTAssertEqual(conflicting.count, 8)
    }

    func testSummariesByDestinationWithPrecomputedDeadlinesMatchesSnapshotOverload() {
        let snapshot = makeSnapshot {
            $0.energyFullAt = now + 2_041
            $0.drugReadyAt = now + 5_000
            $0.ocReadyAt = now + 10_000
        }
        let hidden: Set<NextActionCategory> = [.drug]
        let deadlines = TravelConflictEvaluator.activeDeadlines(in: snapshot, hidden: hidden)

        XCTAssertEqual(
            TravelConflictEvaluator.summariesByDestination(
                method: .airstrip,
                activeDeadlines: deadlines
            ),
            TravelConflictEvaluator.summariesByDestination(
                method: .airstrip,
                snapshot: snapshot,
                hidden: hidden
            )
        )
        XCTAssertEqual(
            TravelConflictEvaluator.summariesByDestination(
                method: .airstrip,
                activeDeadlines: deadlines,
                includeVarianceMargin: true
            ),
            TravelConflictEvaluator.summariesByDestination(
                method: .airstrip,
                snapshot: snapshot,
                hidden: hidden,
                includeVarianceMargin: true
            )
        )
        XCTAssertTrue(
            TravelConflictEvaluator.summariesByDestination(
                method: .standard,
                activeDeadlines: []
            ).isEmpty
        )
    }

    func testRankedWarStartTriggersUrgentTravelConflictAndRespectsHiddenCategories() throws {
        // War starts in 2 hours (7,200s):
        // Mexico airstrip = 34m RT (2,040s) -> safe
        // Hawaii airstrip = 178m RT (10,680s) -> conflicts
        let snapshot = makeSnapshot {
            $0.rankedWarStartAt = now + 7_200
        }

        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(for: .mexico, method: .airstrip, snapshot: snapshot).isEmpty
        )

        let hawaiiConflicts = TravelConflictEvaluator.conflicts(for: .hawaii, method: .airstrip, snapshot: snapshot)
        XCTAssertEqual(hawaiiConflicts.map(\.category), [.rankedWarStart])
        let conflict = try XCTUnwrap(hawaiiConflicts.first)
        XCTAssertEqual(conflict.severity, .urgent)
        XCTAssertEqual(conflict.shortLabel, "Ranked War")
        XCTAssertEqual(conflict.spokenLabel, "Ranked war starts")

        let summary = try XCTUnwrap(
            TravelConflictEvaluator.summary(for: .hawaii, method: .airstrip, snapshot: snapshot)
        )
        XCTAssertEqual(summary.severity, .urgent)
        XCTAssertEqual(summary.headline.category, .rankedWarStart)
        XCTAssertEqual(summary.inlineLabel, "Ranked War in 2h")

        // Hiding .rankedWarStart suppresses the travel conflict warning.
        XCTAssertTrue(
            TravelConflictEvaluator.conflicts(
                for: .hawaii,
                method: .airstrip,
                snapshot: snapshot,
                hidden: [.rankedWarStart]
            ).isEmpty
        )
    }
}
