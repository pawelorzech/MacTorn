import SwiftUI
import XCTest
@testable import MacTorn

final class CountdownScheduleTests: XCTestCase {
    private func utcCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    // MARK: - Static / Nil / Elapsed States (Regression)

    func testNilZeroNegativeAndElapsedTimestamps_yieldOnlyAnchorDate() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)

        let staticTargets: [Int?] = [nil, 0, -100, nowUnix - 60, nowUnix]
        let precisions: [CountdownSchedule.Precision] = [.perSecond, .coarseThenPerSecond]

        for target in staticTargets {
            for precision in precisions {
                let schedule = CountdownSchedule(
                    targetTimestamp: target,
                    serverClock: clock,
                    precision: precision,
                    includeLocalMidnight: true,
                    calendar: utcCalendar()
                )
                let entries = Array(schedule.entries(from: now, mode: .normal))
                XCTAssertEqual(
                    entries,
                    [now],
                    "Static/elapsed target \(String(describing: target)) in \(precision) must emit only the anchor date with zero future ticks"
                )
            }
        }
    }

    // MARK: - Active 1 Hz Bounded Schedule

    func testPerSecondSchedule_ticksUntilExpiryThenStops() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let target = clock.serverUnix(now) + 4

        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .perSecond
        )
        let entries = Array(schedule.entries(from: now, mode: .normal))

        XCTAssertEqual(entries, [
            now,
            now.addingTimeInterval(1),
            now.addingTimeInterval(2),
            now.addingTimeInterval(3),
            now.addingTimeInterval(4),
        ])

        // Final tick lands exactly on expiry (remaining == 0) with zero post-expiry ticks.
        let lastUnix = clock.serverUnix(entries.last!)
        XCTAssertEqual(NumericSafety.remaining(until: target, now: lastUnix), 0)
        XCTAssertTrue(entries.allSatisfy { $0 <= now.addingTimeInterval(4) })
    }

    func testPerSecondSchedule_subSecondStartAlignsToWholeServerSecondBoundaries() {
        let now = Date(timeIntervalSince1970: 1_780_000_000.4)
        let clock = ServerClock.synchronized
        let target = clock.serverUnix(now) + 2 // 1_780_000_002

        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .perSecond
        )
        let entries = Array(schedule.entries(from: now, mode: .normal))

        XCTAssertEqual(entries, [
            now,
            Date(timeIntervalSince1970: 1_780_000_001),
            Date(timeIntervalSince1970: 1_780_000_002),
        ])
    }

    // MARK: - Coarse-to-1 Hz Schedule

    func testCoarseThenPerSecond_emitsHourBoundariesThenTransitionsTo1Hz() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)

        // 90_050s = 25h 0m 50s -> "1d 1h".
        // First hour boundary at +51s (89_999s -> "1d 0h").
        // Second hour boundary at +3_651s (86_399s -> 23:59:59, below 86_400 threshold).
        // Thereafter 1 Hz ticks at +3_652s, +3_653s, ...
        let target = nowUnix + 90_050
        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .coarseThenPerSecond
        )

        let prefix = Array(schedule.entries(from: now, mode: .normal).prefix(6))
        XCTAssertEqual(prefix, [
            now,
            now.addingTimeInterval(51),
            now.addingTimeInterval(3_651),
            now.addingTimeInterval(3_652),
            now.addingTimeInterval(3_653),
            now.addingTimeInterval(3_654),
        ])

        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(prefix[0])), "1d 1h")
        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(prefix[1])), "1d 0h")
        XCTAssertEqual(target - clock.serverUnix(prefix[2]), 86_399)
        XCTAssertEqual(TornFormatter.clock(target - clock.serverUnix(prefix[2])), "23:59:59")
        XCTAssertEqual(target - clock.serverUnix(prefix[3]), 86_398)
    }

    func testCoarseThenPerSecond_exact24HourBoundarySwitchesAfterOneSecond() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let target = clock.serverUnix(now) + CountdownSchedule.coarseThresholdSeconds

        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .coarseThenPerSecond
        )
        let prefix = Array(schedule.entries(from: now, mode: .normal).prefix(4))

        XCTAssertEqual(prefix, [
            now,
            now.addingTimeInterval(1),
            now.addingTimeInterval(2),
            now.addingTimeInterval(3),
        ])
    }

    func testCoarseThenPerSecond_multiWeekInvestmentIsLazyAndBoundedPerHour() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let target = clock.serverUnix(now) + 30 * 86_400 // 30 days

        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .coarseThenPerSecond
        )

        // Taking only the first 5 ticks works lazily without materializing 30 days of entries.
        let firstFive = Array(schedule.entries(from: now, mode: .normal).prefix(5))
        XCTAssertEqual(firstFive, [
            now,
            now.addingTimeInterval(1),
            now.addingTimeInterval(3_601),
            now.addingTimeInterval(7_201),
            now.addingTimeInterval(10_801),
        ])

        // Verify alignment with NextUpSchedule.coarseRowTransitionDates.
        let viaNextUp = NextUpSchedule.coarseRowTransitionDates(
            fireAt: target,
            serverClock: clock,
            now: now,
            maxEntries: 25
        )
        let viaCountdown = CountdownSchedule.coarseTransitionDates(
            targetTimestamp: target,
            serverClock: clock,
            now: now,
            maxEntries: 25
        )
        XCTAssertEqual(viaNextUp, viaCountdown)
        XCTAssertEqual(viaCountdown.count, 25)
    }

    // MARK: - ServerClock Skew Compensation

    func testNonZeroServerClockSkew_alignsTransitionsAndExpiry() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)

        // Positive skew: Mac is 45s behind Torn.
        let behindClock = ServerClock(offset: 45)
        let behindNowUnix = behindClock.serverUnix(now) // 1_780_000_045
        let behindTarget = behindNowUnix + 3

        let behindEntries = Array(
            CountdownSchedule(
                targetTimestamp: behindTarget,
                serverClock: behindClock,
                precision: .perSecond
            ).entries(from: now, mode: .normal)
        )
        XCTAssertEqual(behindEntries, [
            now,
            now.addingTimeInterval(1),
            now.addingTimeInterval(2),
            now.addingTimeInterval(3),
        ])
        XCTAssertEqual(behindClock.serverUnix(behindEntries.last!), behindTarget)

        // Negative skew: Mac is 120s ahead of Torn, coarse multi-day crossing.
        let aheadClock = ServerClock(offset: -120)
        let aheadNowUnix = aheadClock.serverUnix(now) // 1_779_999_880
        let aheadTarget = aheadNowUnix + 90_050

        let aheadPrefix = Array(
            CountdownSchedule(
                targetTimestamp: aheadTarget,
                serverClock: aheadClock,
                precision: .coarseThenPerSecond
            ).entries(from: now, mode: .normal).prefix(4)
        )
        XCTAssertEqual(aheadPrefix, [
            now,
            now.addingTimeInterval(51),
            now.addingTimeInterval(3_651),
            now.addingTimeInterval(3_652),
        ])
        XCTAssertEqual(aheadTarget - aheadClock.serverUnix(aheadPrefix[1]), 89_999)
        XCTAssertEqual(aheadTarget - aheadClock.serverUnix(aheadPrefix[2]), 86_399)

        // Elapsed relative to skewed server clock (even though local unix < target): zero future ticks.
        let elapsedUnderBehindClock = CountdownSchedule(
            targetTimestamp: behindNowUnix - 1, // > local unix, but < server unix
            serverClock: behindClock,
            precision: .perSecond
        )
        XCTAssertEqual(Array(elapsedUnderBehindClock.entries(from: now, mode: .normal)), [now])
    }

    // MARK: - Local Midnight Refresh for City Bank `when` Label

    func testIncludeLocalMidnight_insertsSortedAndDeduplicatedMidnightTicks() {
        let calendar = utcCalendar()
        // 23:30:00 UTC -> next midnight is +1_800s (00:00:00 UTC).
        let now = calendar.date(from: DateComponents(year: 2026, month: 5, day: 20, hour: 23, minute: 30, second: 0))!
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)

        // 25h 15m 0s remaining -> first hour boundary at +901s (23:45:01),
        // midnight at +1_800s (00:00:00), second hour boundary at +4_501s (00:45:01).
        let target = nowUnix + 25 * 3600 + 15 * 60
        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .coarseThenPerSecond,
            includeLocalMidnight: true,
            calendar: calendar
        )
        let prefix = Array(schedule.entries(from: now, mode: .normal).prefix(4))
        let expectedMidnight = calendar.date(from: DateComponents(year: 2026, month: 5, day: 21, hour: 0, minute: 0, second: 0))!

        XCTAssertEqual(prefix, [
            now,
            now.addingTimeInterval(901),
            expectedMidnight,
            now.addingTimeInterval(4_501),
        ])

        // Deduplication when an hour boundary lands exactly on midnight (+1_800s).
        // remaining = 25*3600 + 1799 -> first boundary at +1800s == expectedMidnight.
        let coincidingTarget = nowUnix + 25 * 3600 + 1_799
        let coincidingSchedule = CountdownSchedule(
            targetTimestamp: coincidingTarget,
            serverClock: clock,
            precision: .coarseThenPerSecond,
            includeLocalMidnight: true,
            calendar: calendar
        )
        let coincidingPrefix = Array(coincidingSchedule.entries(from: now, mode: .normal).prefix(3))
        XCTAssertEqual(coincidingPrefix, [
            now,
            expectedMidnight,
            expectedMidnight.addingTimeInterval(3_600),
        ])
    }

    // MARK: - Leaf-Row Isolation Across 15 Stakeout Targets

    func testStakeoutLeafSchedules_onlyConfinedActiveTargetTicks() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)
        let oneMinuteLater = now.addingTimeInterval(60)

        var targets: [StakeoutTarget] = (1...14).map { idx in
            StakeoutTarget(
                id: idx,
                name: "Target\(idx)",
                status: TornPlayerStatus(
                    state: idx % 2 == 0 ? "Okay" : "Traveling",
                    until: nil
                )
            )
        }
        // 15th target is in Hospital for 120 seconds.
        targets.append(
            StakeoutTarget(
                id: 15,
                name: "HospitalTarget",
                status: TornPlayerStatus(
                    state: "Hospital",
                    until: nowUnix + 120
                )
            )
        )

        var activeTickingRows = 0
        var totalTicksInFirstMinute = 0
        for target in targets {
            let countdownTarget: Int? = (target.status.isConfined && (target.status.until ?? 0) > 0)
                ? target.status.until
                : nil
            let schedule = CountdownSchedule(
                targetTimestamp: countdownTarget,
                serverClock: clock,
                precision: .perSecond
            )
            let futureTicksInMinute = schedule
                .entries(from: now, mode: .normal)
                .prefix(65)
                .filter { $0 > now && $0 <= oneMinuteLater }
            if !futureTicksInMinute.isEmpty {
                activeTickingRows += 1
            }
            totalTicksInFirstMinute += futureTicksInMinute.count
        }

        XCTAssertEqual(activeTickingRows, 1, "Only the single confined target should tick")
        XCTAssertEqual(totalTicksInFirstMinute, 60, "Exactly 60 leaf ticks/min instead of 15 * 60 = 900 row evaluations/min")
    }

    func testEnemyRosterLeafSchedules_onlyConfinedActiveMembersTick() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)
        let oneMinuteLater = now.addingTimeInterval(60)

        // 100-member roster: 85 non-confined, 5 expired confined, 1 expiring at +15s, 9 active > 60s.
        var members: [EnemyFactionMember] = (1...85).map { idx in
            EnemyFactionMember(
                id: idx,
                name: "Static\(idx)",
                level: 60,
                status: TornPlayerStatus(
                    state: idx % 3 == 0 ? "Traveling" : (idx % 5 == 0 ? "Abroad" : "Okay"),
                    until: nil
                )
            )
        }
        members.append(contentsOf: (86...90).map { idx in
            EnemyFactionMember(
                id: idx,
                name: "Expired\(idx)",
                level: 70,
                status: TornPlayerStatus(
                    state: "Hospital",
                    until: nowUnix - 10
                )
            )
        })
        members.append(
            EnemyFactionMember(
                id: 91,
                name: "ShortTimer",
                level: 75,
                status: TornPlayerStatus(
                    state: "Jail",
                    until: nowUnix + 15
                )
            )
        )
        members.append(contentsOf: (92...100).map { idx in
            EnemyFactionMember(
                id: idx,
                name: "LongTimer\(idx)",
                level: 80,
                status: TornPlayerStatus(
                    state: "Hospital",
                    until: nowUnix + 180
                )
            )
        })

        var activeTickingRows = 0
        var totalTicksInFirstMinute = 0
        for member in members {
            let countdownTarget: Int? = (member.status.isConfined && (member.status.until ?? 0) > 0)
                ? member.status.until
                : nil
            let schedule = CountdownSchedule(
                targetTimestamp: countdownTarget,
                serverClock: clock,
                precision: .perSecond
            )
            let futureTicksInMinute = schedule
                .entries(from: now, mode: .normal)
                .prefix(65)
                .filter { $0 > now && $0 <= oneMinuteLater }
            if !futureTicksInMinute.isEmpty {
                activeTickingRows += 1
            }
            totalTicksInFirstMinute += futureTicksInMinute.count
        }

        XCTAssertEqual(activeTickingRows, 10, "Only the 10 active confined members should tick")
        XCTAssertEqual(
            totalTicksInFirstMinute,
            15 + 9 * 60,
            "Short timer stops at 15s and 9 long timers tick 60s each, instead of 100 * 60 = 6,000 row evaluations/min"
        )
    }
}
