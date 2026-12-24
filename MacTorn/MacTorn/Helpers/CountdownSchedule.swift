import Foundation
import SwiftUI

/// Bounded, pure SwiftUI `TimelineSchedule` for live countdowns anchored to a Torn server timestamp.
///
/// - Emits only the initial anchor date (zero future ticks) when `targetTimestamp` is `nil`,
///   non-positive, or already elapsed relative to `serverClock`.
/// - In `.perSecond` mode, ticks once per server second until expiry (`remaining == 0`) and stops.
/// - In `.perMinute` mode, ticks on exact `TornFormatter.coarseDuration` boundaries (hourly while
///   `remaining >= 86_400`, per-minute below `86_400`), emits one final tick at expiry (`remaining == 0`),
///   and stops.
/// - In `.coarseThenPerSecond` mode, ticks on exact `TornFormatter.coarseDuration` hour boundaries
///   while `remaining >= 86_400`, switches automatically to 1 Hz below `86_400`, and emits one
///   final tick at expiry before stopping.
/// - Generates entries lazily in O(1) memory so multi-week timers never allocate unbounded arrays.
struct CountdownSchedule: TimelineSchedule, Equatable, Sendable {
    static let coarseThresholdSeconds = 86_400

    enum Precision: Equatable, Sendable {
        /// 1 Hz ticks until expiry (`remaining == 0`), then stops.
        case perSecond
        /// Exact `TornFormatter.coarseDuration` boundary ticks (hourly while `remaining >= 86_400`,
        /// minute boundaries below `86_400`), plus one final tick at expiry (`remaining == 0`).
        case perMinute
        /// Exact hour-boundary ticks while `remaining >= 86_400`, then 1 Hz until expiry.
        case coarseThenPerSecond
    }

    let targetTimestamp: Int?
    let serverClock: ServerClock
    let precision: Precision
    let includeLocalMidnight: Bool
    let calendar: Calendar

    init(
        targetTimestamp: Int?,
        serverClock: ServerClock = .synchronized,
        precision: Precision = .perSecond,
        includeLocalMidnight: Bool = false,
        calendar: Calendar = .current
    ) {
        self.targetTimestamp = targetTimestamp
        self.serverClock = serverClock
        self.precision = precision
        self.includeLocalMidnight = includeLocalMidnight
        self.calendar = calendar
    }

    /// Returns the next server Unix timestamp (`> currentUnix`, `<= targetTimestamp`) at which
    /// a countdown tick should fire, or `nil` once `targetTimestamp` has been reached.
    static func nextTickServerUnix(
        after currentUnix: Int,
        targetTimestamp: Int,
        precision: Precision
    ) -> Int? {
        let (remaining, overflow) = targetTimestamp.subtractingReportingOverflow(currentUnix)
        guard !overflow, remaining > 0 else { return nil }

        switch precision {
        case .perSecond:
            return currentUnix + 1
        case .perMinute:
            if remaining >= coarseThresholdSeconds {
                let currentHours = remaining / 3600
                let transitionUnix = targetTimestamp - (currentHours * 3600 - 1)
                return max(currentUnix + 1, transitionUnix)
            }
            let currentMinutes = remaining / 60
            guard currentMinutes > 0 else {
                return targetTimestamp
            }
            let transitionUnix = targetTimestamp - (currentMinutes * 60 - 1)
            return max(currentUnix + 1, transitionUnix)
        case .coarseThenPerSecond:
            guard remaining >= coarseThresholdSeconds else {
                return currentUnix + 1
            }
            let currentHours = remaining / 3600
            let transitionUnix = targetTimestamp - (currentHours * 3600 - 1)
            return max(currentUnix + 1, transitionUnix)
        }
    }

    /// Future hour-boundary dates (`> now`) at which `TornFormatter.coarseDuration` changes
    /// while remaining time is `>= 86_400` seconds, bounded by `maxEntries`.
    static func coarseTransitionDates(
        targetTimestamp: Int,
        serverClock: ServerClock,
        now: Date,
        maxEntries: Int = 25
    ) -> [Date] {
        guard maxEntries > 0 else { return [] }
        let nowUnix = serverClock.serverUnix(now)
        let (initialRemaining, overflow) = targetTimestamp.subtractingReportingOverflow(nowUnix)
        guard !overflow, initialRemaining >= coarseThresholdSeconds else { return [] }

        var dates: [Date] = []
        dates.reserveCapacity(min(maxEntries, initialRemaining / 3600 - 23))

        var cursorUnix = nowUnix
        while dates.count < maxEntries {
            let (remaining, remOverflow) = targetTimestamp.subtractingReportingOverflow(cursorUnix)
            guard !remOverflow, remaining >= coarseThresholdSeconds else { break }
            guard let nextUnix = nextTickServerUnix(
                after: cursorUnix,
                targetTimestamp: targetTimestamp,
                precision: .coarseThenPerSecond
            ) else {
                break
            }
            let date = serverClock.localDate(forServerTimestamp: nextUnix)
            if date > now {
                dates.append(date)
            }
            cursorUnix = nextUnix
        }
        return dates
    }

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(
            startDate: startDate,
            targetTimestamp: targetTimestamp,
            serverClock: serverClock,
            precision: precision,
            includeLocalMidnight: includeLocalMidnight,
            calendar: calendar
        )
    }

    struct Entries: Sequence, IteratorProtocol, Sendable {
        private let startDate: Date
        private let targetTimestamp: Int?
        private let serverClock: ServerClock
        private let precision: Precision
        private let calendar: Calendar
        private let expiryDate: Date?

        private var emittedAnchor = false
        private var currentUnix: Int = 0
        private var nextCountdownDate: Date?
        private var nextMidnightDate: Date?

        init(
            startDate: Date,
            targetTimestamp: Int?,
            serverClock: ServerClock,
            precision: Precision,
            includeLocalMidnight: Bool,
            calendar: Calendar
        ) {
            self.startDate = startDate
            self.serverClock = serverClock
            self.precision = precision
            self.calendar = calendar

            let startUnix = serverClock.serverUnix(startDate)
            guard let targetTimestamp,
                  let remaining = NumericSafety.remaining(until: targetTimestamp, now: startUnix),
                  remaining > 0 else {
                self.targetTimestamp = nil
                self.expiryDate = nil
                self.nextCountdownDate = nil
                self.nextMidnightDate = nil
                return
            }

            self.targetTimestamp = targetTimestamp
            let expiry = serverClock.localDate(forServerTimestamp: targetTimestamp)
            self.expiryDate = expiry

            if let firstTickUnix = CountdownSchedule.nextTickServerUnix(
                after: startUnix,
                targetTimestamp: targetTimestamp,
                precision: precision
            ) {
                self.currentUnix = firstTickUnix
                self.nextCountdownDate = serverClock.localDate(forServerTimestamp: firstTickUnix)
            } else {
                self.nextCountdownDate = nil
            }

            if includeLocalMidnight,
               let midnight = Self.nextMidnight(after: startDate, calendar: calendar),
               midnight > startDate,
               midnight < expiry {
                self.nextMidnightDate = midnight
            } else {
                self.nextMidnightDate = nil
            }
        }

        mutating func next() -> Date? {
            if !emittedAnchor {
                emittedAnchor = true
                return startDate
            }

            switch (nextCountdownDate, nextMidnightDate) {
            case (nil, nil):
                return nil
            case (let countdown?, nil):
                advanceCountdown()
                return countdown
            case (nil, let midnight?):
                advanceMidnight(after: midnight)
                return midnight
            case (let countdown?, let midnight?):
                if midnight < countdown {
                    advanceMidnight(after: midnight)
                    return midnight
                } else if midnight == countdown {
                    advanceCountdown()
                    advanceMidnight(after: midnight)
                    return countdown
                } else {
                    advanceCountdown()
                    return countdown
                }
            }
        }

        private mutating func advanceCountdown() {
            guard let targetTimestamp,
                  let nextUnix = CountdownSchedule.nextTickServerUnix(
                      after: currentUnix,
                      targetTimestamp: targetTimestamp,
                      precision: precision
                  ) else {
                nextCountdownDate = nil
                return
            }
            currentUnix = nextUnix
            nextCountdownDate = serverClock.localDate(forServerTimestamp: nextUnix)
        }

        private mutating func advanceMidnight(after date: Date) {
            guard let expiryDate,
                  let candidate = Self.nextMidnight(after: date, calendar: calendar),
                  candidate > date,
                  candidate < expiryDate else {
                nextMidnightDate = nil
                return
            }
            nextMidnightDate = candidate
        }

        private static func nextMidnight(after date: Date, calendar: Calendar) -> Date? {
            let startOfDay = calendar.startOfDay(for: date)
            return calendar.date(byAdding: .day, value: 1, to: startOfDay)
        }
    }
}
