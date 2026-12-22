import Foundation

/// What the menu bar label should render at any given moment.
/// Priority: traveling > hospital > jail > active chain (opt-out) > soonest cooldown > next event (opt-in) > fallback icon.
///
/// The cases carry meaning (destination name, cooldown kind), not presentation; the flag/emoji
/// glyphs are derived at render time so VoiceOver can speak the name instead of the glyphs.
enum MenuBarDisplay: Equatable {
    case traveling(destination: String?, seconds: Int)
    case hospitalAbroad(destination: String?, seconds: Int)
    case hospitalAtHome(seconds: Int)
    case jail(seconds: Int)
    case activeChain(current: Int, maximum: Int, seconds: Int)
    case cooldown(kind: CooldownKind, seconds: Int)
    /// The soonest Next Action event, shown only when nothing above is active and the user turned it on.
    case nextEvent(category: NextActionCategory, seconds: Int)
    case fallbackIcon

    /// Spoken description for the menu-bar label — the app's only always-visible surface.
    var accessibilityDescription: String {
        switch self {
        case .traveling(let destination, let seconds):
            let place = destination.map { " to \($0)" } ?? ""
            return "Traveling\(place), arriving in \(Self.spokenDuration(seconds))"
        case .hospitalAbroad(let destination, let seconds):
            let place = destination.map { " in \($0)" } ?? " abroad"
            return "In hospital\(place), \(Self.spokenDuration(seconds)) remaining"
        case .hospitalAtHome(let seconds):
            return "In hospital, \(Self.spokenDuration(seconds)) remaining"
        case .jail(let seconds):
            return "In jail, \(Self.spokenDuration(seconds)) remaining"
        case .activeChain(let current, let maximum, let seconds):
            let urgency = ChainUrgency(remaining: seconds)
            let hits = maximum > 0 ? "\(current)/\(maximum)" : "\(current)"
            return "Chain \(hits), \(urgency.spokenDescription), \(TornFormatter.spokenDuration(seconds, cadence: .urgent)) remaining"
        case .cooldown(let kind, let seconds):
            return "\(kind.displayName) cooldown, \(Self.spokenDuration(seconds)) remaining"
        case .nextEvent(let category, let seconds):
            return "\(category.label) in \(Self.spokenDuration(seconds))"
        case .fallbackIcon:
            return "MacTorn — no active timer"
        }
    }

    /// Events at or beyond this threshold (1 hour) are quantized to whole minutes in
    /// `MenuBarDisplay.nextEvent` so `player.menuBarDisplay` stays equal across seconds
    /// and avoids 1 Hz menu-bar invalidation.
    static let coarseNextEventThreshold = 3_600

    /// Quantizes distant next-event durations (>= 1 hour) to whole-minute buckets while
    /// preserving exact seconds under 1 hour.
    static func quantizedNextEventSeconds(_ seconds: Int) -> Int {
        let clamped = max(0, seconds)
        guard clamped >= coarseNextEventThreshold else { return clamped }
        return (clamped / 60) * 60
    }

    /// Quantized spoken duration routed through `TornFormatter.spokenDuration` so the
    /// always-visible menu-bar label does not churn VoiceOver speech at 1 Hz.
    static func spokenDuration(_ seconds: Int) -> String {
        TornFormatter.spokenDuration(seconds)
    }
}
