import Foundation

// One unified timeline of "what happens next" in Torn: bars filling, cooldowns ending, travel
// landing, hospital/jail release, education finishing, OC becoming ready, the chain timing out and
// refills waiting to be claimed. The engine is pure and reads a decoupled snapshot of absolute Unix
// timestamps, so it is testable with the shared clock and independent of AppState's models.

enum NextActionCategory: String, CaseIterable, Codable, Sendable {
    case energy, nerve, happy, life
    case drug, medical, booster
    case travel, hospital, jail, education, organizedCrime, chain, refills, virus, stockBonus, cityBank, racing, npcLoot, propertyRent

    var label: String {
        switch self {
        case .energy: return "Energy full"
        case .nerve: return "Nerve full"
        case .happy: return "Happy full"
        case .life: return "Life full"
        case .drug: return "Drug ready"
        case .medical: return "Medical ready"
        case .booster: return "Booster ready"
        case .travel: return "Landing"
        case .hospital: return "Out of hospital"
        case .jail: return "Out of jail"
        case .education: return "Course complete"
        case .organizedCrime: return "OC ready"
        case .chain: return "Chain timeout"
        case .refills: return "Refills available"
        case .stockBonus: return "Stock bonus ready"
        case .virus: return "Virus ready"
        case .cityBank: return "City Bank matures"
        case .racing: return "Race finishes"
        case .npcLoot: return "NPC loot"
        case .propertyRent: return "Property rent"
        }
    }

    var systemImage: String {
        switch self {
        case .energy: return "bolt.fill"
        case .nerve: return "brain.head.profile"
        case .happy: return "face.smiling"
        case .life: return "heart.fill"
        case .drug: return "pills.fill"
        case .medical: return "cross.case.fill"
        case .booster: return "testtube.2"
        case .travel: return "airplane.arrival"
        case .hospital: return "cross.fill"
        case .jail: return "lock.fill"
        case .education: return "graduationcap.fill"
        case .organizedCrime: return "person.3.sequence.fill"
        case .chain: return "link"
        case .refills: return "arrow.clockwise.circle.fill"
        case .stockBonus: return "gift.fill"
        case .virus: return "externaldrive.badge.checkmark"
        case .cityBank: return "building.columns.fill"
        case .racing: return "flag.checkered"
        case .npcLoot: return "target"
        case .propertyRent: return "house.fill"
        }
    }

    /// Canonical Torn destination URL for this timer category.
    /// `.booster` follows the user's `BoosterCooldownTarget` preference to match `readyActions`.
    /// `.npcLoot` opens the same attack page as its notification, so without an NPC ID
    /// there is nowhere to go.
    func destinationURL(boosterTarget: BoosterCooldownTarget = .boosters, npcID: Int? = nil) -> URL? {
        switch self {
        case .energy: return TornLink.gym
        case .nerve: return TornLink.crimes
        case .happy: return TornLink.gym
        case .life: return TornLink.hospital
        case .drug: return TornLink.drugItems
        case .medical: return TornLink.medicalItems
        case .booster: return boosterTarget.itemsURL
        case .travel: return TornLink.travelAgency
        case .hospital: return TornLink.hospital
        case .jail: return TornLink.jail
        case .education: return TornLink.education
        case .organizedCrime: return TornLink.factionCrimes
        case .chain: return TornLink.factionWars
        case .refills: return TornLink.points
        case .virus: return TornLink.computer
        case .stockBonus: return TornLink.stocks
        case .cityBank: return TornLink.bank
        case .racing: return TornLink.racing
        case .npcLoot: return npcID.map(TornLink.attack)
        case .propertyRent: return TornLink.properties
        }
    }

    /// Short destination label used in the Command Palette (e.g. "Open Gym", "Open Items").
    var destinationLabel: String {
        switch self {
        case .energy, .happy: return "Open Gym"
        case .nerve: return "Open Crimes"
        case .virus: return "Open Computer"
        case .life, .hospital: return "Open Hospital"
        case .npcLoot: return "Open Attack"
        case .drug, .medical, .booster: return "Open Items"
        case .travel: return "Open Travel"
        case .jail: return "Open Jail"
        case .education: return "Open Education"
        case .organizedCrime: return "Open Faction Crimes"
        case .chain: return "Open Faction Wars"
        case .refills: return "Open Points"
        case .stockBonus: return "Open Stocks"
        case .cityBank: return "Open City Bank"
        case .racing: return "Open Racing"
        case .propertyRent: return "Open Properties"
        }
    }

    /// Category-specific VoiceOver hint describing where activating the row navigates.
    func accessibilityActionHint(boosterTarget: BoosterCooldownTarget = .boosters) -> String {
        switch self {
        case .energy, .happy: return "Opens Torn Gym in your browser"
        case .nerve: return "Opens Torn Crimes in your browser"
        case .virus: return "Opens Torn Computer in your browser"
        case .life, .hospital: return "Opens Torn Hospital in your browser"
        case .npcLoot: return "Opens Torn Attack in your browser"
        case .drug: return "Opens Torn Drugs in your browser"
        case .medical: return "Opens Torn Medical Items in your browser"
        case .booster:
            return boosterTarget == .alcohol
                ? "Opens Torn Alcohol Items in your browser"
                : "Opens Torn Boosters in your browser"
        case .travel: return "Opens Torn Travel Agency in your browser"
        case .jail: return "Opens Torn Jail in your browser"
        case .education: return "Opens Torn Education in your browser"
        case .organizedCrime: return "Opens Torn Faction Crimes in your browser"
        case .chain: return "Opens Torn Faction Wars in your browser"
        case .refills: return "Opens Torn Points Building in your browser"
        case .stockBonus: return "Opens Torn Stock Market in your browser"
        case .cityBank: return "Opens Torn City Bank in your browser"
        case .racing: return "Opens Torn Racing in your browser"
        case .propertyRent: return "Opens Torn Properties in your browser"
        }
    }

    /// Stable ordering for tie-breaks when two events share a fire time.
    var order: Int { Self.orderIndex[self] ?? 0 }

    private static let orderIndex: [NextActionCategory: Int] = Dictionary(
        uniqueKeysWithValues: allCases.enumerated().map { ($0.element, $0.offset) }
    )
}

/// A single upcoming event. `fireAt` is absolute Unix seconds; `eta` is seconds from the
/// snapshot's `now` (never negative).
struct NextEvent: Identifiable, Equatable, Sendable {
    let category: NextActionCategory
    let title: String
    let fireAt: Int
    let eta: Int
    /// The NPC an `.npcLoot` event is about, when the feed names one.
    var targetNPCID: Int? = nil

    var id: String { category.rawValue }
    var systemImage: String { category.systemImage }
    var isReady: Bool { eta <= 0 }

    /// Where activating this event leads, or `nil` when there is nowhere to go.
    func destinationURL(boosterTarget: BoosterCooldownTarget = .boosters) -> URL? {
        category.destinationURL(boosterTarget: boosterTarget, npcID: targetNPCID)
    }
}

/// Decoupled input the engine turns into a timeline. Absolute Unix timestamps; `nil`
/// means "not applicable / not active".
struct NextActionSnapshot: Equatable {
    var now: Int
    var energyFullAt: Int?
    var nerveFullAt: Int?
    var happyFullAt: Int?
    var lifeFullAt: Int?
    var drugReadyAt: Int?
    var medicalReadyAt: Int?
    var boosterReadyAt: Int?
    var travelArrivalAt: Int?
    var hospitalReleaseAt: Int?
    var jailReleaseAt: Int?
    var educationEndsAt: Int?
    var ocReadyAt: Int?
    var chainTimeoutAt: Int?
    var virusFinishesAt: Int?
    var cityBankMaturesAt: Int?
    var cityBankReady = false
    var raceFinishesAt: Int?
    var racingReady = false
    var npcLootAt: Int?
    var npcLootTitle: String?
    var npcLootTargetID: Int?
    var propertyRentEndsAt: Int?
    var propertyRentTitle: String?
    var stockBonusReady = false
    var refillsAvailable: Bool

    init(now: Int) {
        self.now = now
        self.refillsAvailable = false
    }
}

struct NextActionEngine {
    /// Upcoming events, soonest first, excluding hidden categories. Timed events only
    /// appear while still in the future; `refills` appears as a ready (eta 0) state.
    func events(from s: NextActionSnapshot, hidden: Set<NextActionCategory> = []) -> [NextEvent] {
        var out: [NextEvent] = []

        func addFuture(_ category: NextActionCategory, _ at: Int?) {
            guard let at, at > s.now, !hidden.contains(category) else { return }
            out.append(NextEvent(category: category, title: category.label, fireAt: at, eta: at - s.now))
        }

        addFuture(.energy, s.energyFullAt)
        addFuture(.nerve, s.nerveFullAt)
        addFuture(.happy, s.happyFullAt)
        addFuture(.life, s.lifeFullAt)
        addFuture(.drug, s.drugReadyAt)
        addFuture(.medical, s.medicalReadyAt)
        addFuture(.booster, s.boosterReadyAt)
        addFuture(.travel, s.travelArrivalAt)
        addFuture(.hospital, s.hospitalReleaseAt)
        addFuture(.jail, s.jailReleaseAt)
        addFuture(.education, s.educationEndsAt)
        addFuture(.organizedCrime, s.ocReadyAt)
        addFuture(.chain, s.chainTimeoutAt)
        addFuture(.virus, s.virusFinishesAt)
        addFuture(.cityBank, s.cityBankMaturesAt)
        addFuture(.racing, s.raceFinishesAt)
        if let at = s.npcLootAt, at > s.now, !hidden.contains(.npcLoot) {
            out.append(NextEvent(
                category: .npcLoot,
                title: s.npcLootTitle ?? NextActionCategory.npcLoot.label,
                fireAt: at,
                eta: at - s.now,
                targetNPCID: s.npcLootTargetID
            ))
        }
        if let at = s.propertyRentEndsAt, at > s.now, !hidden.contains(.propertyRent) {
            out.append(NextEvent(
                category: .propertyRent,
                title: s.propertyRentTitle ?? NextActionCategory.propertyRent.label,
                fireAt: at,
                eta: at - s.now
            ))
        }

        if s.refillsAvailable && !hidden.contains(.refills) {
            out.append(NextEvent(category: .refills, title: NextActionCategory.refills.label, fireAt: s.now, eta: 0))
        }

        if s.stockBonusReady && !hidden.contains(.stockBonus) {
            out.append(NextEvent(category: .stockBonus, title: NextActionCategory.stockBonus.label, fireAt: s.now, eta: 0))
        }

        if s.cityBankReady && !hidden.contains(.cityBank) && !out.contains(where: { $0.category == .cityBank }) {
            out.append(NextEvent(category: .cityBank, title: NextActionCategory.cityBank.label, fireAt: s.now, eta: 0))
        }

        if s.racingReady && !hidden.contains(.racing) && !out.contains(where: { $0.category == .racing }) {
            out.append(NextEvent(category: .racing, title: NextActionCategory.racing.label, fireAt: s.now, eta: 0))
        }

        return out.sorted {
            $0.fireAt != $1.fireAt ? $0.fireAt < $1.fireAt : $0.category.order < $1.category.order
        }
    }
}
