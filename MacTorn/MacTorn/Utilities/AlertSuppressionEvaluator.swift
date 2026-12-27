import Foundation

/// High-level alert delivery state displayed in the header and Settings.
enum AlertSuppressionState: Equatable, Sendable {
    case active
    case masterDisabled
    case temporaryMute(until: Date)
    case quietHours(until: Date)

    var isSuppressed: Bool {
        self != .active
    }

    var resumeDate: Date? {
        switch self {
        case .temporaryMute(let until), .quietHours(let until):
            return until
        case .active, .masterDisabled:
            return nil
        }
    }

    /// Compact status text for the header suppression strip and Settings pause row.
    func statusText(
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String? {
        switch self {
        case .temporaryMute(let until):
            return "Muted until \(AlertSuppressionEvaluator.formattedTime(until, locale: locale, timeZone: timeZone))"
        case .quietHours(let until):
            return "Quiet until \(AlertSuppressionEvaluator.formattedTime(until, locale: locale, timeZone: timeZone))"
        case .active, .masterDisabled:
            return nil
        }
    }

    /// Descriptive status line for menus, tooltips, and accessibility values.
    func menuStatusText(
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String? {
        switch self {
        case .temporaryMute(let until):
            return "Muted until \(AlertSuppressionEvaluator.formattedTime(until, locale: locale, timeZone: timeZone))"
        case .quietHours(let until):
            return "Quiet hours until \(AlertSuppressionEvaluator.formattedTime(until, locale: locale, timeZone: timeZone))"
        case .active, .masterDisabled:
            return nil
        }
    }

    /// Spoken VoiceOver description of the current alert suppression state.
    func accessibilityStatusLabel(
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        switch self {
        case .temporaryMute(let until):
            return "Alerts muted until \(AlertSuppressionEvaluator.formattedTime(until, locale: locale, timeZone: timeZone))"
        case .quietHours(let until):
            return "Quiet hours active until \(AlertSuppressionEvaluator.formattedTime(until, locale: locale, timeZone: timeZone))"
        case .active:
            return "Alerts active"
        case .masterDisabled:
            return "Alerts disabled"
        }
    }
}

/// Pure, calendar-aware evaluator for temporary alert mutes, daily local-time quiet hours,
/// and critical-alert bypass rules.
enum AlertSuppressionEvaluator {
    private final class ShortTimeFormatterCache: @unchecked Sendable {
        private struct Key: Hashable {
            let locale: Locale
            let timeZone: TimeZone
        }

        private let lock = NSLock()
        private let maxEntries: Int
        private var formatters: [Key: DateFormatter] = [:]

        init(maxEntries: Int = 16) {
            self.maxEntries = maxEntries
        }

        func string(from date: Date, locale: Locale, timeZone: TimeZone) -> String {
            let key = Key(locale: locale, timeZone: timeZone)
            return lock.withLock {
                let formatter: DateFormatter
                if let cached = formatters[key] {
                    formatter = cached
                } else {
                    if formatters.count >= maxEntries {
                        formatters.removeAll(keepingCapacity: true)
                    }
                    let created = DateFormatter()
                    created.locale = locale
                    created.timeZone = timeZone
                    created.dateStyle = .none
                    created.timeStyle = .short
                    formatters[key] = created
                    formatter = created
                }
                return formatter.string(from: date)
            }
        }
    }

    private static let shortTimeFormatterCache = ShortTimeFormatterCache()

    /// Formats a local alert suppression timestamp (such as a mute expiry, quiet-hours end,
    /// or 8:00 AM preset) using the user's locale short clock style (12-hour or 24-hour).
    static func formattedTime(
        _ date: Date,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> String {
        shortTimeFormatterCache.string(from: date, locale: locale, timeZone: timeZone)
    }
    /// Urgent faction, travel, and bounty alerts that can bypass quiet hours and temporary
    /// mutes when `AlertPreferences.allowCriticalAlertsDuringQuietHours` is enabled.
    static let criticalNotificationTypes: Set<NotificationType> = [
        .chainExpiring,
        .landed,
        .travelApproaching,
        .bountyOnMe,
    ]

    static func isCritical(_ type: NotificationType) -> Bool {
        criticalNotificationTypes.contains(type)
    }

    static func isTemporarilyMuted(_ preferences: AlertPreferences, at date: Date) -> Bool {
        guard let mutedUntil = preferences.mutedUntil else { return false }
        return mutedUntil > date
    }

    /// Evaluates whether `date` falls inside the configured daily local-time quiet hours.
    /// Supports same-day windows (`start < end`), midnight-wrapping windows (`start > end`),
    /// and treats equal start/end times (`start == end`) as inactive.
    static func isInQuietHours(
        _ preferences: AlertPreferences,
        at date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        guard preferences.quietHoursEnabled else { return false }
        let start = AlertPreferences.normalizedMinutesOfDay(preferences.quietHoursStartMinutes)
        let end = AlertPreferences.normalizedMinutesOfDay(preferences.quietHoursEndMinutes)
        guard start != end else { return false }

        let components = calendar.dateComponents([.hour, .minute], from: date)
        guard let hour = components.hour, let minute = components.minute else {
            return false
        }
        let currentMinutes = hour * 60 + minute

        if start < end {
            return currentMinutes >= start && currentMinutes < end
        } else {
            return currentMinutes >= start || currentMinutes < end
        }
    }

    /// Resolves the earliest local timestamp strictly after `date` matching `minutesOfDay`.
    /// Evaluates both `.first` and `.last` `repeatedTimePolicy` so repeated fall-back hours
    /// (for example, the second 01:30 on a DST fall-back day) are never skipped.
    private static func nextLocalWallClockDate(
        after date: Date,
        minutesOfDay: Int,
        calendar: Calendar
    ) -> Date? {
        let normalized = AlertPreferences.normalizedMinutesOfDay(minutesOfDay)
        let components = DateComponents(hour: normalized / 60, minute: normalized % 60, second: 0)
        let firstMatch = calendar.nextDate(
            after: date,
            matching: components,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first
        )
        let lastMatch = calendar.nextDate(
            after: date,
            matching: components,
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .last
        )
        switch (firstMatch, lastMatch) {
        case let (first?, last?):
            return min(first, last)
        case let (first?, nil):
            return first
        case let (nil, last?):
            return last
        case (nil, nil):
            return nil
        }
    }

    /// Returns the next local timestamp when the active quiet-hours window ends, or `nil`
    /// when `date` is not inside quiet hours. Uses `Calendar.nextDate` across both `.first`
    /// and `.last` repeated-time policies so DST spring-forward and fall-back transitions
    /// resolve to the earliest true local wall-clock end time.
    static func quietHoursEndDate(
        for preferences: AlertPreferences,
        at date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard isInQuietHours(preferences, at: date, calendar: calendar) else { return nil }
        return nextLocalWallClockDate(
            after: date,
            minutesOfDay: preferences.quietHoursEndMinutes,
            calendar: calendar
        )
    }

    /// Summarises the current suppression state for UI indicators and VoiceOver.
    static func suppressionState(
        preferences: AlertPreferences,
        at date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> AlertSuppressionState {
        guard preferences.masterEnabled else {
            return .masterDisabled
        }
        if let mutedUntil = preferences.mutedUntil, mutedUntil > date {
            return .temporaryMute(until: mutedUntil)
        }
        if let quietEnd = quietHoursEndDate(for: preferences, at: date, calendar: calendar) {
            return .quietHours(until: quietEnd)
        }
        return .active
    }

    /// Returns the next timestamp after `date` where `suppressionState(preferences:at:calendar:)`
    /// can change, or `nil` when no time-based transition is pending.
    static func nextTransitionDate(
        for preferences: AlertPreferences,
        after date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date? {
        guard preferences.masterEnabled else { return nil }
        if let mutedUntil = preferences.mutedUntil, mutedUntil > date {
            return mutedUntil
        }
        guard preferences.quietHoursEnabled else { return nil }
        let start = AlertPreferences.normalizedMinutesOfDay(preferences.quietHoursStartMinutes)
        let end = AlertPreferences.normalizedMinutesOfDay(preferences.quietHoursEndMinutes)
        guard start != end else { return nil }

        let currentlyInQuietHours = isInQuietHours(preferences, at: date, calendar: calendar)
        let boundaryCandidate: Date?
        if currentlyInQuietHours {
            boundaryCandidate = quietHoursEndDate(for: preferences, at: date, calendar: calendar)
        } else {
            boundaryCandidate = nextLocalWallClockDate(
                after: date,
                minutesOfDay: start,
                calendar: calendar
            )
        }

        // A DST transition (such as fall-back rolling 02:00 back to 01:00) can flip quiet-hours
        // membership before the next wall-clock start/end boundary.
        if let dstTransition = calendar.timeZone.nextDaylightSavingTimeTransition(after: date),
           dstTransition > date,
           boundaryCandidate.map({ dstTransition < $0 }) ?? true,
           isInQuietHours(preferences, at: dstTransition, calendar: calendar) != currentlyInQuietHours {
            return dstTransition
        }

        return boundaryCandidate
    }

    /// Returns `true` when `type` must not be delivered or scheduled at `date`.
    /// Turning off `masterEnabled` always suppresses all alerts, including critical types.
    static func shouldSuppress(
        _ type: NotificationType,
        preferences: AlertPreferences,
        at date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        guard preferences.masterEnabled else { return true }
        let muted = isTemporarilyMuted(preferences, at: date)
        let quiet = isInQuietHours(preferences, at: date, calendar: calendar)
        guard muted || quiet else { return false }
        if preferences.allowCriticalAlertsDuringQuietHours && isCritical(type) {
            return false
        }
        return true
    }

    /// Evaluates suppression for a notification identified by its
    /// `UNNotificationContent.categoryIdentifier`. Unknown categories are treated as
    /// non-critical so they still obey active mutes, quiet hours, and `masterEnabled`.
    static func shouldSuppress(
        categoryIdentifier: String,
        preferences: AlertPreferences,
        at date: Date,
        calendar: Calendar = .autoupdatingCurrent
    ) -> Bool {
        if let type = NotificationType(rawValue: categoryIdentifier) {
            return shouldSuppress(type, preferences: preferences, at: date, calendar: calendar)
        }
        guard preferences.masterEnabled else { return true }
        return isTemporarilyMuted(preferences, at: date)
            || isInQuietHours(preferences, at: date, calendar: calendar)
    }

    /// Converts minutes-of-day (`0...1439`) into a local `Date` on the same calendar day as
    /// `referenceDate` for driving SwiftUI `DatePicker` bindings.
    static func localDate(
        forMinutesOfDay minutes: Int,
        on referenceDate: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent
    ) -> Date {
        let normalized = AlertPreferences.normalizedMinutesOfDay(minutes)
        var components = calendar.dateComponents([.year, .month, .day], from: referenceDate)
        components.hour = normalized / 60
        components.minute = normalized % 60
        components.second = 0
        return calendar.date(from: components) ?? referenceDate
    }

    /// Extracts local minutes-of-day (`0...1439`) from a `Date` selected in a `DatePicker`.
    static func minutesOfDay(for date: Date, calendar: Calendar = .autoupdatingCurrent) -> Int {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        let hour = components.hour ?? 0
        let minute = components.minute ?? 0
        return AlertPreferences.normalizedMinutesOfDay(hour * 60 + minute)
    }
}
