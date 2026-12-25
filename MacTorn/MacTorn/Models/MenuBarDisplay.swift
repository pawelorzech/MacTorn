import Foundation

/// Which player bar a `.liveBar` menu bar item represents.
enum MenuBarLiveBarKind: String, CaseIterable, Codable, Equatable, Sendable {
    case energy
    case nerve
    case happy
    case life

    var displayName: String {
        switch self {
        case .energy: return "Energy"
        case .nerve: return "Nerve"
        case .happy: return "Happy"
        case .life: return "Life"
        }
    }

    var systemImage: String {
        switch self {
        case .energy: return "bolt.fill"
        case .nerve: return "brain.head.profile"
        case .happy: return "face.smiling"
        case .life: return "heart.fill"
        }
    }

    func bar(from bars: Bars) -> Bar {
        switch self {
        case .energy: return bars.energy
        case .nerve: return bars.nerve
        case .happy: return bars.happy
        case .life: return bars.life
        }
    }
}

/// What the menu bar label should render at any given moment.
/// Priority: pinned live bar (opt-in) > traveling > hospital > jail > active chain (opt-out) > soonest cooldown > next event (opt-in) > idle live bar (opt-in) > fallback icon.
///
/// The cases carry meaning (destination name, cooldown kind, bar kind), not presentation; the flag/emoji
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
    /// A single user-selected bar (Energy, Nerve, Happy, or Life) shown either when idle or pinned.
    case liveBar(kind: MenuBarLiveBarKind, current: Int, maximum: Int, fulltimeSeconds: Int?)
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
        case .liveBar(let kind, let current, let maximum, let fulltimeSeconds):
            let base = "\(kind.displayName) \(current) of \(maximum)"
            if let fulltimeSeconds, fulltimeSeconds > 0 {
                return "\(base), full in \(Self.spokenDuration(fulltimeSeconds))"
            }
            if maximum > 0 && current >= maximum {
                return "\(base), full"
            }
            return base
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

    /// Quantizes live-bar full-time estimates to whole-minute buckets (collapsing any
    /// positive sub-minute remainder into a single `< 1m` bucket) so live bars never
    /// churn at 1 Hz.
    static func quantizedLiveBarFulltimeSeconds(_ seconds: Int?) -> Int? {
        guard let seconds, seconds > 0 else { return nil }
        if seconds < 60 { return 1 }
        return (seconds / 60) * 60
    }

    /// Quantized spoken duration routed through `TornFormatter.spokenDuration` so the
    /// always-visible menu-bar label does not churn VoiceOver speech at 1 Hz.
    static func spokenDuration(_ seconds: Int) -> String {
        TornFormatter.spokenDuration(seconds)
    }
}
