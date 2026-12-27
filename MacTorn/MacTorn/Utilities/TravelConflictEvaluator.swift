import Foundation

/// A single active player timer that expires or caps before a round-trip flight finishes.
struct TravelTimerConflict: Identifiable, Equatable, Sendable {
    enum Severity: Equatable, Sendable {
        /// Bar cap (Energy, Nerve).
        case bar
        /// Expiring cooldown or Organized Crime readiness (Drug, Medical, Booster, OC).
        case urgent
    }

    let category: NextActionCategory
    let fireAt: Int
    let eta: Int

    var id: String { category.rawValue }

    var severity: Severity {
        switch category {
        case .drug, .medical, .booster, .organizedCrime, .rankedWarStart:
            return .urgent
        default:
            return .bar
        }
    }

    var shortLabel: String {
        switch category {
        case .energy: return "Energy"
        case .nerve: return "Nerve"
        case .drug: return "Drug"
        case .medical: return "Medical"
        case .booster: return "Booster"
        case .organizedCrime: return "OC"
        case .rankedWarStart: return "Ranked War"
        default: return category.label
        }
    }

    var spokenLabel: String {
        switch category {
        case .energy: return "Energy full"
        case .nerve: return "Nerve full"
        case .drug: return "Drug ready"
        case .medical: return "Medical ready"
        case .booster: return "Booster ready"
        case .organizedCrime: return "Organized crime ready"
        case .rankedWarStart: return "Ranked war starts"
        default: return category.label
        }
    }
}

/// Aggregated timer conflicts for a single destination, ordered soonest-first.
struct TravelConflictSummary: Equatable, Sendable {
    let soonest: TravelTimerConflict
    let conflicts: [TravelTimerConflict]

    init?(conflicts: [TravelTimerConflict]) {
        guard let first = conflicts.first else { return nil }
        self.soonest = first
        self.conflicts = conflicts
    }

    var additionalCount: Int {
        max(0, conflicts.count - 1)
    }

    /// Escalates to `.urgent` whenever any conflicting timer is a cooldown or Organized Crime.
    var severity: TravelTimerConflict.Severity {
        conflicts.contains(where: { $0.severity == .urgent }) ? .urgent : .bar
    }

    /// Soonest urgent conflict (cooldown or Organized Crime) when any overlaps, otherwise the soonest bar conflict.
    var headline: TravelTimerConflict {
        conflicts.first(where: { $0.severity == .urgent }) ?? soonest
    }

    /// Compact single-line caption, e.g. `"Energy in 2h 10m"` or `"Drug in 30m · +1 more"`.
    var inlineLabel: String {
        let primary = "\(headline.shortLabel) in \(TravelConflictEvaluator.compactDuration(headline.eta))"
        guard additionalCount > 0 else { return primary }
        return "\(primary) · +\(additionalCount) more"
    }

    /// Plain-text tooltip listing every overlapping timer and its remaining duration in soonest-first order.
    var tooltipSummary: String {
        let lines = conflicts.map { conflict in
            "\(conflict.spokenLabel) in \(TravelConflictEvaluator.compactDuration(conflict.eta))"
        }
        if lines.count == 1, let only = lines.first {
            return "Overlaps round trip: \(only)"
        }
        return "Overlaps round trip:\n" + lines.joined(separator: "\n")
    }

    /// Natural-language summary for VoiceOver naming every overlapping timer in soonest-first order.
    var spokenSummary: String {
        let clauses = conflicts.map { conflict in
            "\(conflict.spokenLabel) in \(TornFormatter.spokenDuration(conflict.eta))"
        }
        if clauses.count == 1 {
            return "Conflicts with \(clauses[0])"
        }
        if clauses.count == 2 {
            return "Conflicts with \(clauses[0]) and \(clauses[1])"
        }
        let leading = clauses.dropLast().joined(separator: ", ")
        return "Conflicts with \(leading), and \(clauses[clauses.count - 1])"
    }
}

/// Evaluates whether round-trip flights overlap upcoming player bar, cooldown, or Organized Crime
/// deadlines using the local `NextActionSnapshot` without making any network requests.
enum TravelConflictEvaluator {
    /// Future, non-hidden tracked deadlines (`energyFullAt`, `nerveFullAt`, `drugReadyAt`,
    /// `medicalReadyAt`, `boosterReadyAt`, `ocReadyAt`), sorted soonest-first with stable
    /// `NextActionCategory.order` tie-breaking.
    static func activeDeadlines(
        in snapshot: NextActionSnapshot,
        hidden: Set<NextActionCategory> = []
    ) -> [TravelTimerConflict] {
        var result: [TravelTimerConflict] = []
        result.reserveCapacity(7)

        func appendIfActive(_ category: NextActionCategory, _ fireAt: Int?) {
            guard !hidden.contains(category),
                  let fireAt,
                  fireAt > snapshot.now,
                  let eta = NumericSafety.remaining(until: fireAt, now: snapshot.now),
                  eta > 0 else {
                return
            }
            result.append(TravelTimerConflict(category: category, fireAt: fireAt, eta: eta))
        }

        appendIfActive(.energy, snapshot.energyFullAt)
        appendIfActive(.nerve, snapshot.nerveFullAt)
        appendIfActive(.drug, snapshot.drugReadyAt)
        appendIfActive(.medical, snapshot.medicalReadyAt)
        appendIfActive(.booster, snapshot.boosterReadyAt)
        appendIfActive(.organizedCrime, snapshot.ocReadyAt)
        appendIfActive(.rankedWarStart, snapshot.rankedWarStartAt)

        return result.sorted {
            $0.fireAt != $1.fireAt ? $0.fireAt < $1.fireAt : $0.category.order < $1.category.order
        }
    }

    /// Round-trip duration in seconds for `destination` under `method`, optionally padded by
    /// `TornDestination.estimateVariancePercent` (+3%) as a conservative safety margin.
    static func roundTripSeconds(
        for destination: TornDestination,
        method: TornDestination.FlightMethod,
        includeVarianceMargin: Bool = false
    ) -> Int {
        let baseSeconds = destination.flightTimeMinutes(method: method) * 2 * 60
        guard includeVarianceMargin else { return baseSeconds }
        let factor = 1.0 + (Double(TornDestination.estimateVariancePercent) / 100.0)
        return Int((Double(baseSeconds) * factor).rounded(.up))
    }

    /// All active tracked timers that fire on or before the round-trip return for `destination`.
    static func conflicts(
        for destination: TornDestination,
        method: TornDestination.FlightMethod,
        snapshot: NextActionSnapshot,
        hidden: Set<NextActionCategory> = [],
        includeVarianceMargin: Bool = false
    ) -> [TravelTimerConflict] {
        let windowSeconds = roundTripSeconds(
            for: destination,
            method: method,
            includeVarianceMargin: includeVarianceMargin
        )
        return activeDeadlines(in: snapshot, hidden: hidden).filter { $0.eta <= windowSeconds }
    }

    static func summary(
        for destination: TornDestination,
        method: TornDestination.FlightMethod,
        snapshot: NextActionSnapshot,
        hidden: Set<NextActionCategory> = [],
        includeVarianceMargin: Bool = false
    ) -> TravelConflictSummary? {
        TravelConflictSummary(
            conflicts: conflicts(
                for: destination,
                method: method,
                snapshot: snapshot,
                hidden: hidden,
                includeVarianceMargin: includeVarianceMargin
            )
        )
    }

    /// Evaluates conflicts across all 11 destinations in a single pass over precomputed
    /// `activeDeadlines` (expected sorted soonest-first). Conflict-free destinations are omitted.
    static func summariesByDestination(
        method: TornDestination.FlightMethod,
        activeDeadlines deadlines: [TravelTimerConflict],
        includeVarianceMargin: Bool = false
    ) -> [TornDestination: TravelConflictSummary] {
        guard !deadlines.isEmpty else { return [:] }

        var summaries: [TornDestination: TravelConflictSummary] = [:]
        for destination in TornDestination.allCases {
            let windowSeconds = roundTripSeconds(
                for: destination,
                method: method,
                includeVarianceMargin: includeVarianceMargin
            )
            let overlapping = deadlines.filter { $0.eta <= windowSeconds }
            if let summary = TravelConflictSummary(conflicts: overlapping) {
                summaries[destination] = summary
            }
        }
        return summaries
    }

    /// Evaluates conflicts across all 11 destinations in a single pass over `snapshot`.
    /// Conflict-free destinations are omitted from the returned dictionary.
    static func summariesByDestination(
        method: TornDestination.FlightMethod,
        snapshot: NextActionSnapshot,
        hidden: Set<NextActionCategory> = [],
        includeVarianceMargin: Bool = false
    ) -> [TornDestination: TravelConflictSummary] {
        let deadlines = activeDeadlines(in: snapshot, hidden: hidden)
        return summariesByDestination(
            method: method,
            activeDeadlines: deadlines,
            includeVarianceMargin: includeVarianceMargin
        )
    }

    /// Set of destinations whose round-trip flight overlaps at least one active deadline.
    static func conflictingDestinations(
        method: TornDestination.FlightMethod,
        snapshot: NextActionSnapshot,
        hidden: Set<NextActionCategory> = [],
        includeVarianceMargin: Bool = false
    ) -> Set<TornDestination> {
        guard let earliestETA = activeDeadlines(in: snapshot, hidden: hidden).first?.eta else {
            return []
        }
        var conflicting = Set<TornDestination>()
        for destination in TornDestination.allCases {
            let windowSeconds = roundTripSeconds(
                for: destination,
                method: method,
                includeVarianceMargin: includeVarianceMargin
            )
            if earliestETA <= windowSeconds {
                conflicting.insert(destination)
            }
        }
        return conflicting
    }

    /// Compact duration for inline conflict labels: `"<1m"`, `"48m"`, `"2h"`, `"2h 10m"`, `"1d 2h"`.
    static func compactDuration(_ seconds: Int) -> String {
        guard seconds >= 60 else { return "<1m" }
        let days = seconds / 86_400
        let hours = (seconds % 86_400) / 3600
        let minutes = (seconds % 3600) / 60
        if days > 0 {
            return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
        }
        if hours > 0 {
            return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }
}
