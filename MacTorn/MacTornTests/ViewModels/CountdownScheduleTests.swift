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
        let precisions: [CountdownSchedule.Precision] = [.perSecond, .perMinute, .coarseThenPerSecond]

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

    // MARK: - Per-Minute Schedule Cadence

    func testPerMinuteSchedule_emitsMinuteBoundariesThenFinalExpiryTick() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)

        // 125s = 2m 5s -> "2m".
        // First minute boundary at +6s (119s -> "1m").
        // Second minute boundary at +66s (59s -> "0m").
        // Final expiry tick at +125s (0s -> "0m"), then stops.
        let target = nowUnix + 125
        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .perMinute
        )
        let entries = Array(schedule.entries(from: now, mode: .normal))

        XCTAssertEqual(entries, [
            now,
            now.addingTimeInterval(6),
            now.addingTimeInterval(66),
            now.addingTimeInterval(125),
        ])

        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(entries[0])), "2m")
        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(entries[1])), "1m")
        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(entries[2])), "0m")
        XCTAssertEqual(target - clock.serverUnix(entries[3]), 0)

        // Exact minute boundary (120s -> "2m") transitions after 1s (119s -> "1m").
        let exactMinuteSchedule = CountdownSchedule(
            targetTimestamp: nowUnix + 120,
            serverClock: clock,
            precision: .perMinute
        )
        XCTAssertEqual(Array(exactMinuteSchedule.entries(from: now, mode: .normal)), [
            now,
            now.addingTimeInterval(1),
            now.addingTimeInterval(61),
            now.addingTimeInterval(120),
        ])

        // Under 60 seconds remaining: single future tick at expiry, zero intermediate ticks.
        let subMinuteSchedule = CountdownSchedule(
            targetTimestamp: nowUnix + 45,
            serverClock: clock,
            precision: .perMinute
        )
        XCTAssertEqual(Array(subMinuteSchedule.entries(from: now, mode: .normal)), [
            now,
            now.addingTimeInterval(45),
        ])
    }

    func testPerMinuteSchedule_above24HoursEmitsHourBoundariesThenMinuteBoundaries() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)

        // 90_050s = 25h 0m 50s -> "1d 1h".
        // +51s -> 89_999s ("1d 0h"), +3_651s -> 86_399s ("23h 59m"), +3_711s -> 86_339s ("23h 58m").
        let target = nowUnix + 90_050
        let schedule = CountdownSchedule(
            targetTimestamp: target,
            serverClock: clock,
            precision: .perMinute
        )
        let prefix = Array(schedule.entries(from: now, mode: .normal).prefix(5))

        XCTAssertEqual(prefix, [
            now,
            now.addingTimeInterval(51),
            now.addingTimeInterval(3_651),
            now.addingTimeInterval(3_711),
            now.addingTimeInterval(3_771),
        ])
        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(prefix[0])), "1d 1h")
        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(prefix[1])), "1d 0h")
        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(prefix[2])), "23h 59m")
        XCTAssertEqual(TornFormatter.coarseDuration(target - clock.serverUnix(prefix[3])), "23h 58m")

        // Multi-week timer remains lazy in O(1) memory when prefixing.
        let multiWeek = CountdownSchedule(
            targetTimestamp: nowUnix + 30 * 86_400,
            serverClock: clock,
            precision: .perMinute
        )
        let firstThree = Array(multiWeek.entries(from: now, mode: .normal).prefix(3))
        XCTAssertEqual(firstThree, [
            now,
            now.addingTimeInterval(1),
            now.addingTimeInterval(3_601),
        ])
    }

    func testPerMinuteSchedule_withNonZeroServerClockSkew() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let behindClock = ServerClock(offset: 45)
        let target = behindClock.serverUnix(now) + 125

        let entries = Array(
            CountdownSchedule(
                targetTimestamp: target,
                serverClock: behindClock,
                precision: .perMinute
            ).entries(from: now, mode: .normal)
        )
        XCTAssertEqual(entries, [
            now,
            now.addingTimeInterval(6),
            now.addingTimeInterval(66),
            now.addingTimeInterval(125),
        ])
        XCTAssertEqual(behindClock.serverUnix(entries.last!), target)
    }

    // MARK: - NPCLootRow Level Transitions & Tick-Count Reduction

    func testNPCLootRowLevelSchedule_emitsExactTransitionDatesAndZeroWhenLevel5() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock(offset: 30)
        let nowUnix = clock.serverUnix(now)

        // NPC in hospital: releases in 600s, then transitions at L2, L3, L4, L5.
        let hospNPC = NPCLootEntry(id: 4, name: "Duke", hospOut: nowUnix + 600, inNextAttack: true)
        let hospTransitions = NPCLootRow.levelTransitionDates(for: hospNPC, serverClock: clock, now: now)
        XCTAssertEqual(hospTransitions.count, 5)

        let expectedLevels: [NPCLootLevel] = [.level1, .level2, .level3, .level4, .level5]
        for (date, expectedLevel) in zip(hospTransitions, expectedLevels) {
            let atTransition = clock.serverUnix(date)
            let oneSecondBefore = atTransition - 1
            XCTAssertLessThan(hospNPC.currentLevel(at: oneSecondBefore), expectedLevel)
            XCTAssertEqual(hospNPC.currentLevel(at: atTransition), expectedLevel)
        }

        // NPC already at Level II: only L3, L4, L5 remain.
        let level2NPC = NPCLootEntry(id: 15, name: "Leslie", hospOut: nowUnix - 2_000, inNextAttack: true)
        let level2Transitions = NPCLootRow.levelTransitionDates(for: level2NPC, serverClock: clock, now: now)
        XCTAssertEqual(level2Transitions.count, 3)
        XCTAssertEqual(level2NPC.currentLevel(at: clock.serverUnix(level2Transitions[0])), .level3)
        XCTAssertEqual(level2NPC.currentLevel(at: clock.serverUnix(level2Transitions[1])), .level4)
        XCTAssertEqual(level2NPC.currentLevel(at: clock.serverUnix(level2Transitions[2])), .level5)

        // NPC already at Level IV: only L5 remains.
        let level4NPC = NPCLootEntry(id: 19, name: "Jimmy", hospOut: nowUnix - 13_000, inNextAttack: true)
        let level4Transitions = NPCLootRow.levelTransitionDates(for: level4NPC, serverClock: clock, now: now)
        XCTAssertEqual(level4Transitions.count, 1)
        XCTAssertEqual(level4NPC.currentLevel(at: clock.serverUnix(level4Transitions[0])), .level5)

        // NPC already at Level V: zero future transitions (anchor only).
        let level5NPC = NPCLootEntry(id: 20, name: "Fernando", hospOut: nowUnix - 30_000, inNextAttack: false)
        XCTAssertEqual(NPCLootRow.levelScheduleDates(for: level5NPC, serverClock: clock, now: now), [now])

        // Invalid hospOut == 0: zero future transitions (anchor only).
        let invalidNPC = NPCLootEntry(id: 21, name: "Tiny", hospOut: 0, inNextAttack: false)
        XCTAssertEqual(NPCLootRow.levelScheduleDates(for: invalidNPC, serverClock: clock, now: now), [now])
    }

    func testNPCLootRowTickCountReduction_steadyStateEvaluationsDropFromPerSecondToDiscreteTransitions() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock.synchronized
        let nowUnix = clock.serverUnix(now)
        let oneMinuteLater = now.addingTimeInterval(60)

        // 7 tracked NPCs across typical steady-state loot windows (no level boundary within the next 60s):
        // 1 in hospital, 4 in Levels I-III, 1 in Level IV, 1 in Level V.
        let npcs: [NPCLootEntry] = [
            NPCLootEntry(id: 4, name: "Duke", hospOut: nowUnix + 1_200, inNextAttack: true),
            NPCLootEntry(id: 7, name: "Amanda", hospOut: nowUnix - 300, inNextAttack: true),
            NPCLootEntry(id: 10, name: "Scrooge", hospOut: nowUnix - 2_400, inNextAttack: true),
            NPCLootEntry(id: 15, name: "Leslie", hospOut: nowUnix - 6_000, inNextAttack: true),
            NPCLootEntry(id: 17, name: "Easter Bunny", hospOut: nowUnix - 9_000, inNextAttack: true),
            NPCLootEntry(id: 19, name: "Jimmy", hospOut: nowUnix - 14_000, inNextAttack: true),
            NPCLootEntry(id: 20, name: "Fernando", hospOut: nowUnix - 30_000, inNextAttack: false),
        ]

        // Baseline: wrapping every active NPCLootRow in a 1 Hz TimelineView evaluated 6 active rows * 60s = 360 full rows/min
        // (and 7 * 60 = 420 full rows/min when all 7 are below Level V).
        let baselineFullRowEvaluationsPerMinute = npcs.filter { $0.currentLevel(at: nowUnix) != .level5 }.count * 60
        XCTAssertEqual(baselineFullRowEvaluationsPerMinute, 360)

        var outerRowTicksInMinute = 0
        var subtitleTicksInMinute = 0
        var figureTicksInMinute = 0

        for npc in npcs {
            let outerTicks = NPCLootRow
                .levelTransitionDates(for: npc, serverClock: clock, now: now)
                .filter { $0 > now && $0 <= oneMinuteLater }
            outerRowTicksInMinute += outerTicks.count

            let level = npc.currentLevel(at: nowUnix)
            if level >= .level1 && level <= .level3 {
                let subtitleSchedule = CountdownSchedule(
                    targetTimestamp: npc.levelTimestamp(.level4),
                    serverClock: clock,
                    precision: .perMinute
                )
                subtitleTicksInMinute += subtitleSchedule
                    .entries(from: now, mode: .normal)
                    .prefix(5)
                    .filter { $0 > now && $0 <= oneMinuteLater }
                    .count
            }

            let figureTarget: Int?
            switch level {
            case .hospital: figureTarget = npc.hospOut
            case .level1, .level2, .level3: figureTarget = npc.levelTimestamp(.level4)
            case .level4: figureTarget = npc.levelTimestamp(.level5)
            case .level5: figureTarget = nil
            }
            let figureSchedule = CountdownSchedule(
                targetTimestamp: figureTarget,
                serverClock: clock,
                precision: .perSecond
            )
            figureTicksInMinute += figureSchedule
                .entries(from: now, mode: .normal)
                .prefix(65)
                .filter { $0 > now && $0 <= oneMinuteLater }
                .count
        }

        XCTAssertEqual(
            outerRowTicksInMinute,
            0,
            "Steady-state full-row rebuilds drop from \(baselineFullRowEvaluationsPerMinute)/min to 0/min between level boundaries"
        )
        XCTAssertEqual(
            subtitleTicksInMinute,
            4,
            "4 NPCs in Levels I-III update their coarseDuration subtitle once per minute instead of 240 times/min"
        )
        XCTAssertEqual(
            figureTicksInMinute,
            6 * 60,
            "Only the 6 active countdown figure Text leaves tick at 1 Hz; Level V emits 0 ticks"
        )
    }

    // MARK: - PlayerStateLine Confinement Bounded Schedule

    func testPlayerStateLineConfinementSchedule_stopsAtZeroWithSkewCompensation() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let skewedClock = ServerClock(offset: -25)
        let nowUnix = skewedClock.serverUnix(now)

        let hospital = Status(description: "In hospital", details: nil, state: "Hospital", until: nowUnix + 5)
        let activeSchedule = CountdownSchedule(
            targetTimestamp: hospital.until,
            serverClock: skewedClock,
            precision: .perSecond
        )
        let activeEntries = Array(activeSchedule.entries(from: now, mode: .normal))
        XCTAssertEqual(activeEntries.count, 6) // anchor + 5 ticks ending at remaining == 0
        XCTAssertEqual(hospital.timeRemaining(at: skewedClock.serverNow(activeEntries.last!)), 0)

        // Post-expiry: zero future ticks (compared to 60/min from unbounded .periodic(by: 1)).
        let afterExpiry = activeEntries.last!.addingTimeInterval(1)
        let postExpiryEntries = Array(activeSchedule.entries(from: afterExpiry, mode: .normal))
        XCTAssertEqual(postExpiryEntries, [afterExpiry])

        // Nil until: zero future ticks.
        let jailWithoutUntil = Status(description: "In jail", details: nil, state: "Jail", until: nil)
        let nilEntries = Array(
            CountdownSchedule(
                targetTimestamp: jailWithoutUntil.until,
                serverClock: skewedClock,
                precision: .perSecond
            ).entries(from: now, mode: .normal)
        )
        XCTAssertEqual(nilEntries, [now])
    }

    // MARK: - ChainView Urgency Schedule & Zero-Termination

    func testChainViewUrgencySchedule_emitsExact180sAnd60sTransitionsAndStopsAtZero() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let clock = ServerClock(offset: 15)
        let nowUnix = clock.serverUnix(now)

        // Healthy chain (300s remaining): transitions at +121s (179s -> .warning) and +241s (59s -> .critical).
        let healthyChain = Chain(current: 25, maximum: 100, timeout: nowUnix + 300, cooldown: 0)
        let transitions = ChainView.urgencyTransitionDates(for: healthyChain, serverClock: clock, now: now)
        XCTAssertEqual(transitions, [
            now.addingTimeInterval(121),
            now.addingTimeInterval(241),
        ])

        // Verify exact urgency before and at each transition date.
        let beforeWarning = healthyChain.timeoutRemaining(at: clock.serverNow(transitions[0].addingTimeInterval(-1)))
        let atWarning = healthyChain.timeoutRemaining(at: clock.serverNow(transitions[0]))
        XCTAssertEqual(beforeWarning, 180)
        XCTAssertEqual(ChainUrgency(remaining: beforeWarning), .healthy)
        XCTAssertEqual(atWarning, 179)
        XCTAssertEqual(ChainUrgency(remaining: atWarning), .warning)

        let beforeCritical = healthyChain.timeoutRemaining(at: clock.serverNow(transitions[1].addingTimeInterval(-1)))
        let atCritical = healthyChain.timeoutRemaining(at: clock.serverNow(transitions[1]))
        XCTAssertEqual(beforeCritical, 60)
        XCTAssertEqual(ChainUrgency(remaining: beforeCritical), .warning)
        XCTAssertEqual(atCritical, 59)
        XCTAssertEqual(ChainUrgency(remaining: atCritical), .critical)

        // Warning chain (150s remaining): only the 60s -> critical transition remains.
        let warningChain = Chain(current: 5, maximum: 10, timeout: nowUnix + 150, cooldown: 0)
        XCTAssertEqual(
            ChainView.urgencyTransitionDates(for: warningChain, serverClock: clock, now: now),
            [now.addingTimeInterval(91)]
        )

        // Critical chain (45s remaining): zero outer urgency transitions; inner leaf ticks 45 times then stops.
        let criticalChain = Chain(current: 5, maximum: 10, timeout: nowUnix + 45, cooldown: 0)
        XCTAssertEqual(ChainView.urgencyScheduleDates(for: criticalChain, serverClock: clock, now: now), [now])

        let leafSchedule = CountdownSchedule(
            targetTimestamp: criticalChain.timeout,
            serverClock: clock,
            precision: .perSecond
        )
        let leafEntries = Array(leafSchedule.entries(from: now, mode: .normal))
        XCTAssertEqual(leafEntries.count, 46) // anchor + 45 ticks to remaining == 0
        XCTAssertEqual(criticalChain.timeoutRemaining(at: clock.serverNow(leafEntries.last!)), 0)

        // Post-expiry: zero future ticks (compared to 60/min from unbounded .periodic(by: 1.0)).
        let expiredChain = Chain(current: 5, maximum: 10, timeout: nowUnix - 10, cooldown: 0)
        XCTAssertEqual(ChainView.urgencyScheduleDates(for: expiredChain, serverClock: clock, now: now), [now])
        XCTAssertEqual(
            Array(
                CountdownSchedule(
                    targetTimestamp: expiredChain.timeout,
                    serverClock: clock,
                    precision: .perSecond
                ).entries(from: now, mode: .normal)
            ),
            [now]
        )
    }
}
