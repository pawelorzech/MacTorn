import Foundation

enum SpecialtyGym: String, CaseIterable, Identifiable, Equatable {
    case balboas
    case frontlineFitness
    case gym3000
    case mrIsoyamas
    case totalRebound
    case elites

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .balboas: return "Balboas Gym (Def + Dex)"
        case .frontlineFitness: return "Frontline Fitness (Str + Spd)"
        case .gym3000: return "Gym 3000 (Str)"
        case .mrIsoyamas: return "Mr. Isoyamas (Def)"
        case .totalRebound: return "Total Rebound (Spd)"
        case .elites: return "Elites (Dex)"
        }
    }

    var ruleSummary: String {
        switch self {
        case .balboas: return "Def + Dex must lead Str + Spd by 25%"
        case .frontlineFitness: return "Str + Spd must lead Def + Dex by 25%"
        case .gym3000: return "Strength must lead next highest stat by 25%"
        case .mrIsoyamas: return "Defense must lead next highest stat by 25%"
        case .totalRebound: return "Speed must lead next highest stat by 25%"
        case .elites: return "Dexterity must lead next highest stat by 25%"
        }
    }
}

struct SpecialtyGymTarget: Equatable {
    let gym: SpecialtyGym
    let isReady: Bool
    /// When `isReady` is false, raw stat amount needed in the gym's primary stat(s) to unlock.
    /// When `isReady` is true, raw stat headroom available in the competing stat(s) before losing access.
    let delta: Int
}

struct BattleStats: Equatable {
    let strength: Int
    let defense: Int
    let speed: Int
    let dexterity: Int
    let strengthModifier: Int?
    let defenseModifier: Int?
    let speedModifier: Int?
    let dexterityModifier: Int?
    let strengthInfo: [String]
    let defenseInfo: [String]
    let speedInfo: [String]
    let dexterityInfo: [String]
    let total: Int?

    init(
        strength: Int = 0,
        defense: Int = 0,
        speed: Int = 0,
        dexterity: Int = 0,
        strengthModifier: Int? = nil,
        defenseModifier: Int? = nil,
        speedModifier: Int? = nil,
        dexterityModifier: Int? = nil,
        strengthInfo: [String] = [],
        defenseInfo: [String] = [],
        speedInfo: [String] = [],
        dexterityInfo: [String] = []
    ) {
        self.strength = strength
        self.defense = defense
        self.speed = speed
        self.dexterity = dexterity
        self.strengthModifier = strengthModifier
        self.defenseModifier = defenseModifier
        self.speedModifier = speedModifier
        self.dexterityModifier = dexterityModifier
        self.strengthInfo = strengthInfo
        self.defenseInfo = defenseInfo
        self.speedInfo = speedInfo
        self.dexterityInfo = dexterityInfo
        self.total = NumericSafety.total([strength, defense, speed, dexterity])
    }

    var hasModifiers: Bool {
        strengthModifier != nil
            || defenseModifier != nil
            || speedModifier != nil
            || dexterityModifier != nil
    }

    var effectiveStrength: Int? {
        Self.effectiveValue(raw: strength, modifier: strengthModifier)
    }

    var effectiveDefense: Int? {
        Self.effectiveValue(raw: defense, modifier: defenseModifier)
    }

    var effectiveSpeed: Int? {
        Self.effectiveValue(raw: speed, modifier: speedModifier)
    }

    var effectiveDexterity: Int? {
        Self.effectiveValue(raw: dexterity, modifier: dexterityModifier)
    }

    var effectiveTotal: Int? {
        NumericSafety.optionalTotal([
            effectiveStrength,
            effectiveDefense,
            effectiveSpeed,
            effectiveDexterity,
        ])
    }

    var effectiveTotalModifierPercent: Int? {
        guard let total, total > 0, let effectiveTotal else { return nil }
        let percent = ((Double(effectiveTotal) - Double(total)) / Double(total)) * 100
        let rounded = percent.rounded()
        guard rounded.isFinite, rounded >= Double(Int.min), rounded < Double(Int.max) else {
            return nil
        }
        return Int(rounded)
    }

    static func effectiveValue(raw: Int, modifier: Int?) -> Int? {
        guard raw >= 0, let modifier else { return nil }
        let clampedPercent = max(0, Double(modifier) + 100)
        return NumericSafety.integerAmount((Double(raw) * clampedPercent) / 100)
    }

    func statShare(for rawValue: Int) -> Double? {
        guard rawValue >= 0, let total, total > 0 else { return nil }
        return (Double(rawValue) / Double(total)) * 100
    }

    func specialtyGymTarget(for gym: SpecialtyGym) -> SpecialtyGymTarget? {
        guard let total, total > 0 else { return nil }

        let primary: Int
        let comparison: Int

        switch gym {
        case .balboas:
            guard let p = NumericSafety.total([defense, dexterity]),
                  let c = NumericSafety.total([strength, speed]) else {
                return nil
            }
            primary = p
            comparison = c
        case .frontlineFitness:
            guard let p = NumericSafety.total([strength, speed]),
                  let c = NumericSafety.total([defense, dexterity]) else {
                return nil
            }
            primary = p
            comparison = c
        case .gym3000:
            primary = strength
            comparison = max(defense, max(speed, dexterity))
        case .mrIsoyamas:
            primary = defense
            comparison = max(strength, max(speed, dexterity))
        case .totalRebound:
            primary = speed
            comparison = max(strength, max(defense, dexterity))
        case .elites:
            primary = dexterity
            comparison = max(strength, max(defense, speed))
        }

        guard let required = NumericSafety.integerAmount(ceil(Double(comparison) * 1.25)) else {
            return nil
        }

        if primary < required {
            return SpecialtyGymTarget(gym: gym, isReady: false, delta: required - primary)
        }

        guard let maxComparison = NumericSafety.integerAmount(floor(Double(primary) / 1.25)) else {
            return nil
        }
        let headroom = maxComparison > comparison ? maxComparison - comparison : 0
        return SpecialtyGymTarget(gym: gym, isReady: true, delta: headroom)
    }
}

struct AttackResult: Identifiable, Equatable {
    let code: String?
    let timestampStarted: Int?
    let timestampEnded: Int?
    let attackerId: Int?
    let attackerName: String?
    let defenderId: Int?
    let defenderName: String?
    let result: String?
    let respect: Double?

    let id: String

    init(code: String?, timestampStarted: Int?, timestampEnded: Int?, attackerId: Int?, attackerName: String?, defenderId: Int?, defenderName: String?, result: String?, respect: Double?) {
        self.code = code
        self.timestampStarted = timestampStarted
        self.timestampEnded = timestampEnded
        self.attackerId = attackerId
        self.attackerName = attackerName
        self.defenderId = defenderId
        self.defenderName = defenderName
        self.result = result
        self.respect = respect
        self.id = code ?? UUID().uuidString
    }

    static func == (lhs: AttackResult, rhs: AttackResult) -> Bool {
        lhs.code == rhs.code
            && lhs.timestampStarted == rhs.timestampStarted
            && lhs.timestampEnded == rhs.timestampEnded
            && lhs.attackerId == rhs.attackerId
            && lhs.attackerName == rhs.attackerName
            && lhs.defenderId == rhs.defenderId
            && lhs.defenderName == rhs.defenderName
            && lhs.result == rhs.result
            && lhs.respect == rhs.respect
    }

    func opponentName(forUserId userId: Int) -> String {
        let name: String?
        if attackerId == userId {
            name = defenderName
        } else {
            name = attackerName
        }

        if let name = name, !name.isEmpty {
            return name
        }
        return "Someone"
    }

    func opponentId(forUserId userId: Int) -> Int? {
        if attackerId == userId {
            return defenderId
        } else {
            return attackerId
        }
    }

    func wasAttacker(userId: Int) -> Bool {
        return attackerId == userId
    }
    
    /// `timestampEnded` is Torn's clock, so `now` should be too (`AppState.serverNow`).
    func timeAgo(at now: Date) -> String {
        guard let ts = timestampEnded else { return "" }
        return TornFormatter.timeAgo(since: ts, now: Int(now.timeIntervalSince1970)) ?? ""
    }
}
