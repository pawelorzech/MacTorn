import Foundation
import SwiftUI

/// Pure, lazy SwiftUI `TimelineSchedule` that wakes only on exact alert suppression
/// state-transition boundaries (temporary mute expiry and daily quiet-hours start/end).
///
/// - Emits only the initial anchor `startDate` (zero future ticks) when `masterEnabled` is
///   `false`, or when no temporary mute is pending and quiet hours are disabled or equal-bounded.
/// - Emits a single future tick at `mutedUntil` when temporarily muted without active quiet hours.
/// - Advances lazily in O(1) memory across quiet-hours boundaries and DST transitions.
/// - Includes `timeZoneRevision` so SwiftUI rebuilds timeline entries when the system time zone
///   changes while a view is mounted.
struct AlertSuppressionSchedule: TimelineSchedule, Equatable, Sendable {
    let preferences: AlertPreferences
    let calendar: Calendar
    let timeZoneRevision: UInt

    init(
        preferences: AlertPreferences,
        calendar: Calendar = .autoupdatingCurrent,
        timeZoneRevision: UInt = 0
    ) {
        self.preferences = preferences
        self.calendar = calendar
        self.timeZoneRevision = timeZoneRevision
    }

    func entries(from startDate: Date, mode: TimelineScheduleMode) -> Entries {
        Entries(
            startDate: startDate,
            preferences: preferences,
            calendar: calendar
        )
    }

    struct Entries: Sequence, IteratorProtocol, Sendable {
        private let startDate: Date
        private let preferences: AlertPreferences
        private let calendar: Calendar

        private var emittedAnchor = false
        private var cursor: Date

        init(
            startDate: Date,
            preferences: AlertPreferences,
            calendar: Calendar
        ) {
            self.startDate = startDate
            self.preferences = preferences
            self.calendar = calendar
            self.cursor = startDate
        }

        mutating func next() -> Date? {
            if !emittedAnchor {
                emittedAnchor = true
                return startDate
            }

            guard let nextDate = AlertSuppressionEvaluator.nextTransitionDate(
                for: preferences,
                after: cursor,
                calendar: calendar
            ), nextDate > cursor else {
                return nil
            }

            cursor = nextDate
            return nextDate
        }
    }
}
