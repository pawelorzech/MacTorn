import XCTest
@testable import MacTorn

final class PlayerStatusTests: XCTestCase {

    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    // MARK: - Status Predicates

    func testPredicates_coverAllTornStatesConsistentlyAcrossConformingModels() {
        let states: [(state: String?, lastAction: String?, expected: (okay: Bool, hospital: Bool, jail: Bool, traveling: Bool, abroad: Bool, away: Bool, confined: Bool, online: Bool))] = [
            ("Okay", "Online", (true, false, false, false, false, false, false, true)),
            ("Okay", "Idle", (true, false, false, false, false, false, false, false)),
            ("Hospital", "Offline", (false, true, false, false, false, false, true, false)),
            ("Jail", "Online", (false, false, true, false, false, false, true, true)),
            ("Traveling", "Offline", (false, false, false, true, false, true, false, false)),
            ("Abroad", "Online", (false, false, false, false, true, true, false, true)),
            ("Fallen", nil, (false, false, false, false, false, false, false, false)),
            (nil, nil, (false, false, false, false, false, false, false, false)),
        ]

        for entry in states {
            let member = EnemyFactionMember(
                id: 1,
                name: "Enemy",
                level: 50,
                statusState: entry.state,
                lastActionStatus: entry.lastAction
            )
            let target = StakeoutTarget(
                id: 1,
                name: "Target",
                statusState: entry.state,
                lastActionStatus: entry.lastAction
            )

            for subject in [member as any PlayerStatusRepresentable, target as any PlayerStatusRepresentable] {
                XCTAssertEqual(subject.isOkay, entry.expected.okay, "isOkay for \(String(describing: entry.state))")
                XCTAssertEqual(subject.isInHospital, entry.expected.hospital)
                XCTAssertEqual(subject.isInJail, entry.expected.jail)
                XCTAssertEqual(subject.isTraveling, entry.expected.traveling)
                XCTAssertEqual(subject.isAbroad, entry.expected.abroad)
                XCTAssertEqual(subject.isAwayFromTorn, entry.expected.away)
                XCTAssertEqual(subject.isConfined, entry.expected.confined)
                XCTAssertEqual(subject.isOnline, entry.expected.online)
            }
        }
    }

    // MARK: - Countdown Edge Cases

    func testCountdown_handlesFutureBoundaryPastNilZeroNegativeAndNonConfined() {
        let nowUnix = Int(now.timeIntervalSince1970)

        let futureHospital = EnemyFactionMember(
            id: 1, name: "A", level: 10, statusState: "Hospital", statusUntil: nowUnix + 90
        )
        XCTAssertEqual(futureHospital.releaseTimeRemaining(at: now), 90)
        XCTAssertTrue(futureHospital.hasActiveCountdown(at: now))

        let exactBoundary = StakeoutTarget(
            id: 2, name: "B", statusState: "Jail", statusUntil: nowUnix
        )
        XCTAssertEqual(exactBoundary.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(exactBoundary.hasActiveCountdown(at: now))

        let pastHospital = EnemyFactionMember(
            id: 3, name: "C", level: 10, statusState: "Hospital", statusUntil: nowUnix - 120
        )
        XCTAssertEqual(pastHospital.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(pastHospital.hasActiveCountdown(at: now))

        let nilUntil = StakeoutTarget(
            id: 4, name: "D", statusState: "Hospital", statusUntil: nil
        )
        XCTAssertEqual(nilUntil.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(nilUntil.hasActiveCountdown(at: now))

        let zeroUntil = EnemyFactionMember(
            id: 5, name: "E", level: 10, statusState: "Jail", statusUntil: 0
        )
        XCTAssertEqual(zeroUntil.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(zeroUntil.hasActiveCountdown(at: now))

        let negativeUntil = StakeoutTarget(
            id: 6, name: "F", statusState: "Jail", statusUntil: -42
        )
        XCTAssertEqual(negativeUntil.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(negativeUntil.hasActiveCountdown(at: now))

        // Non-confined players never expose a countdown even if statusUntil is in the future.
        let okayWithFutureUntil = EnemyFactionMember(
            id: 7, name: "G", level: 10, statusState: "Okay", statusUntil: nowUnix + 300
        )
        XCTAssertEqual(okayWithFutureUntil.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(okayWithFutureUntil.hasActiveCountdown(at: now))

        let travelingWithFutureUntil = StakeoutTarget(
            id: 8, name: "H", statusState: "Traveling", statusUntil: nowUnix + 300
        )
        XCTAssertEqual(travelingWithFutureUntil.releaseTimeRemaining(at: now), 0)
        XCTAssertFalse(travelingWithFutureUntil.hasActiveCountdown(at: now))
    }

    // MARK: - Per-Feature Status Text

    func testEnemyFactionMemberStatusText_preservesRefreshingStaleAndUnavailableCopy() {
        let nowUnix = Int(now.timeIntervalSince1970)

        let okayPlain = EnemyFactionMember(id: 1, name: "A", level: 50, statusState: "Okay", lastActionStatus: "")
        XCTAssertEqual(okayPlain.statusText(at: now), "Okay")

        let okayIdle = EnemyFactionMember(id: 2, name: "B", level: 50, statusState: "Okay", lastActionStatus: "Idle")
        XCTAssertEqual(okayIdle.statusText(at: now), "Okay · Idle")

        let expiredHospital = EnemyFactionMember(id: 3, name: "C", level: 50, statusState: "Hospital", statusUntil: nowUnix)
        XCTAssertEqual(expiredHospital.statusText(at: now, isRefreshing: false), "Hospital · Stale")
        XCTAssertEqual(expiredHospital.statusText(at: now, isRefreshing: true), "Hospital · Refreshing")

        let expiredJail = EnemyFactionMember(id: 4, name: "D", level: 50, statusState: "Jail", statusUntil: nowUnix - 5)
        XCTAssertEqual(expiredJail.statusText(at: now, isRefreshing: false), "Jail · Stale")
        XCTAssertEqual(expiredJail.statusText(at: now, isRefreshing: true), "Jail · Refreshing")

        let abroadNoDesc = EnemyFactionMember(id: 5, name: "E", level: 50, statusState: "Abroad", statusDescription: "")
        XCTAssertEqual(abroadNoDesc.statusText(at: now), "Abroad")

        let fallen = EnemyFactionMember(id: 6, name: "F", level: 50, statusState: "Fallen")
        XCTAssertEqual(fallen.statusText(at: now), "Fallen")

        let unknown = EnemyFactionMember(id: 7, name: "G", level: 50, statusState: nil)
        XCTAssertEqual(unknown.statusText(at: now), "Unavailable")
    }

    func testStakeoutTargetStatusText_preservesPausedRefreshingCheckingAndUnavailableCopy() {
        let nowUnix = Int(now.timeIntervalSince1970)

        let checking = StakeoutTarget(id: 1, name: "A", statusState: nil, lastChecked: nil, error: nil)
        XCTAssertEqual(checking.statusText(at: now), "Checking…")

        let unavailableAfterCheck = StakeoutTarget(id: 2, name: "B", statusState: nil, lastChecked: now, error: nil)
        XCTAssertEqual(unavailableAfterCheck.statusText(at: now), "Unavailable")

        let unavailableOnError = StakeoutTarget(id: 3, name: "C", statusState: nil, lastChecked: nil, error: "Network error")
        XCTAssertEqual(unavailableOnError.statusText(at: now), "Unavailable")

        let expiredHospital = StakeoutTarget(id: 4, name: "D", statusState: "Hospital", statusUntil: nowUnix)
        XCTAssertEqual(expiredHospital.statusText(at: now, isPaused: false), "Hospital · Refreshing")
        XCTAssertEqual(expiredHospital.statusText(at: now, isPaused: true), "Hospital · Stale")

        let abroadWithDesc = StakeoutTarget(id: 5, name: "E", statusState: "Abroad", statusDescription: "In Switzerland")
        XCTAssertEqual(abroadWithDesc.statusText(at: now), "In Switzerland")

        let travelingNoDesc = StakeoutTarget(id: 6, name: "F", statusState: "Traveling", statusDescription: nil)
        XCTAssertEqual(travelingNoDesc.statusText(at: now), "Traveling")

        let federal = StakeoutTarget(id: 7, name: "G", statusState: "Federal")
        XCTAssertEqual(federal.statusText(at: now), "Federal")
    }
}
