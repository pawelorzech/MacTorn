import Foundation

// MARK: - Domain Types

enum AwardKind: String, Codable, Hashable, Sendable {
    case honor
    case medal
}

struct AwardID: Hashable, Codable, Sendable, Identifiable {
    let kind: AwardKind
    let numericID: Int

    var id: String { "\(kind.rawValue):\(numericID)" }
}

enum AwardCategory: String, CaseIterable, Identifiable, Hashable, Sendable {
    case all
    case crimes
    case gym
    case travel
    case attacking
    case drugs
    case hospital
    case items
    case money
    case faction
    case work
    case commitment
    case competitions
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .crimes: return "Crimes"
        case .gym: return "Gym"
        case .travel: return "Travel"
        case .attacking: return "Attacking"
        case .drugs: return "Drugs"
        case .hospital: return "Hospital"
        case .items: return "Items"
        case .money: return "Money"
        case .faction: return "Faction"
        case .work: return "Work"
        case .commitment: return "Commitment"
        case .competitions: return "Competitions"
        case .other: return "Other"
        }
    }

    /// Maps Torn's honor/medal type label or numeric type code (and description keywords
    /// when Torn returns a generic "Default" type) into a normalized display category.
    nonisolated static func resolve(rawType: String?, numericType: Int?, description: String = "") -> AwardCategory {
        if let rawType = rawType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !rawType.isEmpty, rawType != "default" {
            if rawType.contains("crime") || rawType.contains("offense") || rawType.contains("theft") || rawType.contains("fraud") {
                return .crimes
            }
            if rawType.contains("gym") || rawType.contains("train") || rawType.contains("stat") {
                return .gym
            }
            if rawType.contains("travel") || rawType.contains("flight") {
                return .travel
            }
            if rawType.contains("attack") || rawType.contains("combat") || rawType.contains("kill") || rawType.contains("war") || rawType.contains("weapon") {
                return .attacking
            }
            if rawType.contains("drug") || rawType.contains("addict") || rawType.contains("overdose") {
                return .drugs
            }
            if rawType.contains("hospital") || rawType.contains("medical") || rawType.contains("revive") || rawType.contains("jail") {
                return .hospital
            }
            if rawType.contains("item") || rawType.contains("candy") || rawType.contains("alcohol") || rawType.contains("energy drink") {
                return .items
            }
            if rawType.contains("money") || rawType.contains("networth") || rawType.contains("casino") || rawType.contains("stock") || rawType.contains("trade") {
                return .money
            }
            if rawType.contains("faction") || rawType.contains("chain") {
                return .faction
            }
            if rawType.contains("work") || rawType.contains("job") || rawType.contains("company") || rawType.contains("education") {
                return .work
            }
            if rawType.contains("commit") || rawType.contains("age") || rawType.contains("day") || rawType.contains("rank") || rawType.contains("level") {
                return .commitment
            }
            if rawType.contains("compet") || rawType.contains("race") || rawType.contains("racing") || rawType.contains("mission") || rawType.contains("event") {
                return .competitions
            }
        }

        if let numericType {
            switch numericType {
            case 2: return .attacking
            case 3: return .drugs
            case 4: return .items
            case 5: return .travel
            case 6: return .work
            case 7: return .gym
            case 8: return .money
            case 9: return .competitions
            case 10: return .commitment
            case 12: return .crimes
            case 15: return .faction
            case 16: return .hospital
            default: break
            }
        }

        let lowerDesc = description.lowercased()
        if lowerDesc.contains("crime") || lowerDesc.contains("offense") || lowerDesc.contains("theft") || lowerDesc.contains("pickpocket") {
            return .crimes
        }
        if lowerDesc.contains("gym") || lowerDesc.contains("strength") || lowerDesc.contains("defense") || lowerDesc.contains("speed") || lowerDesc.contains("dexterity") || lowerDesc.contains("battle stat") {
            return .gym
        }
        if lowerDesc.contains("travel") || lowerDesc.contains("flight") || lowerDesc.contains("abroad") {
            return .travel
        }
        if lowerDesc.contains("attack") || lowerDesc.contains("defend") || lowerDesc.contains("critical hit") || lowerDesc.contains("finishing hit") || lowerDesc.contains("bounty") || lowerDesc.contains("bounties") {
            return .attacking
        }
        if lowerDesc.contains("xanax") || lowerDesc.contains("ecstasy") || lowerDesc.contains("cannabis") || lowerDesc.contains("drug") || lowerDesc.contains("overdose") {
            return .drugs
        }
        if lowerDesc.contains("revive") || lowerDesc.contains("medical") || lowerDesc.contains("hospital") || lowerDesc.contains("bust") {
            return .hospital
        }
        if lowerDesc.contains("candy") || lowerDesc.contains("alcohol") || lowerDesc.contains("energy drink") || lowerDesc.contains("booster") || lowerDesc.contains("item") {
            return .items
        }
        if lowerDesc.contains("networth") || lowerDesc.contains("money") || lowerDesc.contains("casino") || lowerDesc.contains("bazaar") || lowerDesc.contains("trade") {
            return .money
        }
        if lowerDesc.contains("faction") || lowerDesc.contains("chain") || lowerDesc.contains("organized crime") {
            return .faction
        }
        if lowerDesc.contains("job") || lowerDesc.contains("company") || lowerDesc.contains("work") || lowerDesc.contains("education") || lowerDesc.contains("course") {
            return .work
        }
        if lowerDesc.contains("day") || lowerDesc.contains("level") || lowerDesc.contains("refill") || lowerDesc.contains("merit") {
            return .commitment
        }
        if lowerDesc.contains("race") || lowerDesc.contains("racing") || lowerDesc.contains("mission") || lowerDesc.contains("competition") {
            return .competitions
        }
        return .other
    }

    /// Official Torn API v2 `UserHonorsCategory` query values corresponding to this display category.
    nonisolated var tornHonorCategories: [String] {
        switch self {
        case .all: return []
        case .crimes: return ["crimes"]
        case .gym: return ["gym"]
        case .travel: return ["travel"]
        case .attacking: return ["attacking", "weapons"]
        case .drugs: return ["drugs"]
        case .hospital: return ["hospital", "jail"]
        case .items: return ["items"]
        case .money: return ["money", "casino"]
        case .faction: return ["misc"]
        case .work: return ["education"]
        case .commitment: return ["commitment", "level"]
        case .competitions: return ["competitions", "missions"]
        case .other: return ["misc", "camo"]
        }
    }

    /// Official Torn API v2 `UserMedalsCategory` query values corresponding to this display category.
    nonisolated var tornMedalCategories: [String] {
        switch self {
        case .all: return []
        case .crimes: return ["crimes"]
        case .attacking: return ["attacking"]
        case .money: return ["networth"]
        case .commitment: return ["commitment", "level", "rank"]
        case .faction, .work, .competitions, .other: return ["general"]
        case .gym, .travel, .drugs, .hospital, .items: return []
        }
    }
}

enum AwardSortOrder: String, CaseIterable, Identifiable, Sendable {
    case closest
    case rarity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .closest: return "Closest"
        case .rarity: return "Rarity"
        }
    }

    var toggled: AwardSortOrder {
        self == .closest ? .rarity : .closest
    }
}

// MARK: - Catalog Definitions (Weekly Cached)

struct TornHonorDefinition: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let description: String
    let type: String?
    let numericType: Int?
    let circulation: Int?
    let rarity: String?

    var category: AwardCategory {
        AwardCategory.resolve(rawType: type, numericType: numericType, description: description)
    }

    init(
        id: Int,
        name: String,
        description: String,
        type: String? = nil,
        numericType: Int? = nil,
        circulation: Int? = nil,
        rarity: String? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.type = type
        self.numericType = numericType
        self.circulation = circulation
        self.rarity = rarity
    }
}

struct TornMedalDefinition: Codable, Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let description: String
    let type: String?
    let numericType: Int?
    let circulation: Int?
    let rarity: String?

    var category: AwardCategory {
        AwardCategory.resolve(rawType: type, numericType: numericType, description: description)
    }

    init(
        id: Int,
        name: String,
        description: String,
        type: String? = nil,
        numericType: Int? = nil,
        circulation: Int? = nil,
        rarity: String? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.type = type
        self.numericType = numericType
        self.circulation = circulation
        self.rarity = rarity
    }
}

// MARK: - User Snapshots

struct UserAwardRecord: Codable, Equatable, Sendable {
    let id: Int
    let timestamp: Int?

    init(id: Int, timestamp: Int? = nil) {
        self.id = id
        self.timestamp = timestamp
    }
}

struct UserAwardProgress: Codable, Equatable, Sendable {
    let current: Int
    let target: Int

    init(current: Int, target: Int) {
        self.current = max(0, current)
        self.target = max(0, target)
    }
}

/// Authoritative per-award status returned by Torn API v2 `/user/honors?cat=<category>`
/// and `/user/medals?cat=<category>` (`UserHonorsDetailedResponse` / `UserMedalsDetailedResponse`).
struct UserAwardDetail: Codable, Equatable, Sendable {
    let id: Int
    let name: String
    let description: String
    let isUnlocked: Bool
    let isTracked: Bool?
    let timestamp: Int?
    let progress: UserAwardProgress?

    enum CodingKeys: String, CodingKey {
        case id, name, description, timestamp, progress
        case isUnlocked = "is_unlocked"
        case isTracked = "is_tracked"
    }

    init(
        id: Int,
        name: String,
        description: String,
        isUnlocked: Bool,
        isTracked: Bool? = nil,
        timestamp: Int? = nil,
        progress: UserAwardProgress? = nil
    ) {
        self.id = id
        self.name = name
        self.description = description
        self.isUnlocked = isUnlocked
        self.isTracked = isTracked
        self.timestamp = timestamp
        self.progress = progress
    }
}

struct UserMeritsSnapshot: Codable, Equatable, Sendable {
    let available: Int
    let used: Int?
    let resetPrice: Int?

    init(available: Int, used: Int? = nil, resetPrice: Int? = nil) {
        self.available = max(0, available)
        self.used = used.map { max(0, $0) }
        self.resetPrice = resetPrice.map { max(0, $0) }
    }
}

struct UserPersonalStatsSnapshot: Equatable, Sendable {
    let counters: [String: Double]

    init(counters: [String: Double]) {
        self.counters = counters
    }

    /// Looks up the first matching counter across candidate Torn v2 dotted paths and v1 flat names.
    func value(for keys: [String]) -> Double? {
        for key in keys {
            if let value = counters[key], value.isFinite, value >= 0 {
                return value
            }
        }
        return nil
    }
}

// MARK: - Evaluated Progress Models

struct AwardProgressItem: Identifiable, Equatable, Sendable {
    let awardID: AwardID
    let name: String
    let description: String
    let category: AwardCategory
    let current: Int
    let target: Int
    let unitLabel: String
    let progress: Double
    let percentComplete: Int
    let remaining: Int
    let rarityPercent: Double?

    var id: String { awardID.id }

    var formattedProgressDetail: String {
        "\(TornFormatter.formatNumber(current)) / \(TornFormatter.formatNumber(target)) \(unitLabel)"
    }

    var formattedRarity: String? {
        guard let rarityPercent, rarityPercent.isFinite else { return nil }
        let clamped = min(max(rarityPercent, 0), 100)
        if clamped < 1 && clamped > 0 {
            return String(format: "%.1f%% rarity", clamped)
        }
        return "\(Int(clamped.rounded()))% rarity"
    }
}

enum PinnedAwardState: Equatable, Sendable {
    case tracking(AwardProgressItem)
    case completed(name: String)
    case unavailable(name: String?, reason: String)
}

struct PinnedAwardItem: Identifiable, Equatable, Sendable {
    let awardID: AwardID
    let state: PinnedAwardState

    var id: String { awardID.id }

    var displayName: String {
        switch state {
        case .tracking(let item):
            return item.name
        case .completed(let name):
            return name
        case .unavailable(let name, _):
            if let name, !name.isEmpty { return name }
            let label = awardID.kind == .honor ? "Honor" : "Medal"
            return "\(label) #\(awardID.numericID)"
        }
    }

    var progressItem: AwardProgressItem? {
        if case .tracking(let item) = state { return item }
        return nil
    }
}

struct AwardsSummary: Equatable, Sendable {
    let achievedHonors: Int?
    let totalHonors: Int
    let achievedMedals: Int?
    let totalMedals: Int
    let unspentMerits: Int?
    let hasPersonalStats: Bool
    let hasAuthoritativeProgress: Bool
    let upcoming: [AwardProgressItem]
    let pinned: [PinnedAwardItem]

    var hasHonorsStatus: Bool { achievedHonors != nil }
    var hasMedalsStatus: Bool { achievedMedals != nil }
    var hasProgressCounters: Bool { hasPersonalStats || hasAuthoritativeProgress }

    var availableCategories: [AwardCategory] {
        let present = Set(upcoming.map(\.category))
        let ordered = AwardCategory.allCases.filter { $0 != .all && present.contains($0) }
        return [.all] + ordered
    }
}

// MARK: - Wire Response Decoders

private struct RawAwardType: Decodable {
    let idInt: Int?
    let idString: String?
    let title: String?

    enum CodingKeys: String, CodingKey { case id, title }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let num = try? container.decodeIfPresent(Int.self, forKey: .id) {
            idInt = num
            idString = String(num)
        } else if let str = try? container.decodeIfPresent(String.self, forKey: .id) {
            idString = str
            idInt = Int(str)
        } else {
            idInt = nil
            idString = nil
        }
        title = try? container.decodeIfPresent(String.self, forKey: .title)
    }
}

private struct RawCatalogAward: Decodable {
    let id: Int?
    let name: String
    let description: String
    let typeString: String?
    let typeInt: Int?
    let circulation: Int?
    let rarity: String?

    enum CodingKeys: String, CodingKey {
        case id, name, description, type, circulation, rarity
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try? container.decodeIfPresent(Int.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        description = (try? container.decodeIfPresent(String.self, forKey: .description)) ?? ""
        if let nested = try? container.decodeIfPresent(RawAwardType.self, forKey: .type) {
            typeString = nested.title ?? nested.idString
            typeInt = nested.idInt
        } else if let str = try? container.decodeIfPresent(String.self, forKey: .type) {
            typeString = str
            typeInt = Int(str)
        } else if let num = try? container.decodeIfPresent(Int.self, forKey: .type) {
            typeInt = num
            typeString = nil
        } else {
            typeString = nil
            typeInt = nil
        }
        circulation = try? container.decodeIfPresent(Int.self, forKey: .circulation)
        rarity = try? container.decodeIfPresent(String.self, forKey: .rarity)
    }
}

private struct DynamicStringCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?

    init?(stringValue: String) {
        self.stringValue = stringValue
        self.intValue = Int(stringValue)
    }

    init?(intValue: Int) {
        self.stringValue = String(intValue)
        self.intValue = intValue
    }
}

struct TornHonorsCatalogResponse: Decodable, Sendable {
    let honors: [Int: TornHonorDefinition]
    /// Number of raw catalog rows returned in this page (used for bounded pagination).
    let rawCount: Int

    enum CodingKeys: String, CodingKey { case honors }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var parsed: [Int: TornHonorDefinition] = [:]
        if let array = try? container.decode([RawCatalogAward].self, forKey: .honors) {
            for item in array {
                guard let id = item.id, id > 0 else { continue }
                parsed[id] = TornHonorDefinition(
                    id: id,
                    name: item.name,
                    description: item.description,
                    type: item.typeString,
                    numericType: item.typeInt,
                    circulation: item.circulation,
                    rarity: item.rarity
                )
            }
            self.rawCount = array.count
        } else if let dict = try? container.decode([String: RawCatalogAward].self, forKey: .honors) {
            for (key, item) in dict {
                guard let id = item.id ?? Int(key), id > 0 else { continue }
                parsed[id] = TornHonorDefinition(
                    id: id,
                    name: item.name,
                    description: item.description,
                    type: item.typeString,
                    numericType: item.typeInt,
                    circulation: item.circulation,
                    rarity: item.rarity
                )
            }
            self.rawCount = dict.count
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .honors,
                in: container,
                debugDescription: "Expected 'honors' array or dictionary in TornHonorsCatalogResponse"
            )
        }
        self.honors = parsed
    }
}

struct TornMedalsCatalogResponse: Decodable, Sendable {
    let medals: [Int: TornMedalDefinition]

    enum CodingKeys: String, CodingKey { case medals }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var parsed: [Int: TornMedalDefinition] = [:]
        if let array = try? container.decode([RawCatalogAward].self, forKey: .medals) {
            for item in array {
                guard let id = item.id, id > 0 else { continue }
                parsed[id] = TornMedalDefinition(
                    id: id,
                    name: item.name,
                    description: item.description,
                    type: item.typeString,
                    numericType: item.typeInt,
                    circulation: item.circulation,
                    rarity: item.rarity
                )
            }
        } else if let dict = try? container.decode([String: RawCatalogAward].self, forKey: .medals) {
            for (key, item) in dict {
                guard let id = item.id ?? Int(key), id > 0 else { continue }
                parsed[id] = TornMedalDefinition(
                    id: id,
                    name: item.name,
                    description: item.description,
                    type: item.typeString,
                    numericType: item.typeInt,
                    circulation: item.circulation,
                    rarity: item.rarity
                )
            }
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .medals,
                in: container,
                debugDescription: "Expected 'medals' array or dictionary in TornMedalsCatalogResponse"
            )
        }
        self.medals = parsed
    }
}

struct UserHonorsResponse: Decodable, Sendable {
    let honors: [UserAwardRecord]
    let detailed: [UserAwardDetail]

    enum CodingKeys: String, CodingKey {
        case honors
        case honorsAwarded = "honors_awarded"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let detailedRecords = try? container.decode([UserAwardDetail].self, forKey: .honors) {
            let valid = detailedRecords.filter { $0.id > 0 }
            self.detailed = valid
            self.honors = valid.filter(\.isUnlocked).map { UserAwardRecord(id: $0.id, timestamp: $0.timestamp) }
        } else if let records = try? container.decode([UserAwardRecord].self, forKey: .honors) {
            self.detailed = []
            self.honors = records.filter { $0.id > 0 }
        } else if let ids = try? container.decode([Int].self, forKey: .honors) {
            self.detailed = []
            self.honors = ids.filter { $0 > 0 }.map { UserAwardRecord(id: $0) }
        } else if let ids = try? container.decode([Int].self, forKey: .honorsAwarded) {
            self.detailed = []
            self.honors = ids.filter { $0 > 0 }.map { UserAwardRecord(id: $0) }
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .honors,
                in: container,
                debugDescription: "Expected 'honors' or 'honors_awarded' array in UserHonorsResponse"
            )
        }
    }
}

struct UserMedalsResponse: Decodable, Sendable {
    let medals: [UserAwardRecord]
    let detailed: [UserAwardDetail]

    enum CodingKeys: String, CodingKey {
        case medals
        case medalsAwarded = "medals_awarded"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let detailedRecords = try? container.decode([UserAwardDetail].self, forKey: .medals) {
            let valid = detailedRecords.filter { $0.id > 0 }
            self.detailed = valid
            self.medals = valid.filter(\.isUnlocked).map { UserAwardRecord(id: $0.id, timestamp: $0.timestamp) }
        } else if let records = try? container.decode([UserAwardRecord].self, forKey: .medals) {
            self.detailed = []
            self.medals = records.filter { $0.id > 0 }
        } else if let ids = try? container.decode([Int].self, forKey: .medals) {
            self.detailed = []
            self.medals = ids.filter { $0 > 0 }.map { UserAwardRecord(id: $0) }
        } else if let ids = try? container.decode([Int].self, forKey: .medalsAwarded) {
            self.detailed = []
            self.medals = ids.filter { $0 > 0 }.map { UserAwardRecord(id: $0) }
        } else {
            throw DecodingError.dataCorruptedError(
                forKey: .medals,
                in: container,
                debugDescription: "Expected 'medals' or 'medals_awarded' array in UserMedalsResponse"
            )
        }
    }
}

struct UserHonorsDetailedResponse: Decodable, Sendable {
    let honors: [UserAwardDetail]

    enum CodingKeys: String, CodingKey { case honors }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = try container.decode([UserAwardDetail].self, forKey: .honors)
        self.honors = decoded.filter { $0.id > 0 }
    }
}

struct UserMedalsDetailedResponse: Decodable, Sendable {
    let medals: [UserAwardDetail]

    enum CodingKeys: String, CodingKey { case medals }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decoded = try container.decode([UserAwardDetail].self, forKey: .medals)
        self.medals = decoded.filter { $0.id > 0 }
    }
}

struct UserMeritsResponse: Decodable, Sendable {
    let merits: UserMeritsSnapshot

    enum CodingKeys: String, CodingKey { case merits }

    private struct RawMerits: Decodable {
        let available: Int?
        let unspent: Int?
        let used: Int?
        let resetPrice: Int?

        enum CodingKeys: String, CodingKey {
            case available, unspent, used
            case resetPrice = "reset_price"
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(RawMerits.self, forKey: .merits)
        guard let available = raw.available ?? raw.unspent else {
            throw DecodingError.dataCorruptedError(
                forKey: .merits,
                in: container,
                debugDescription: "Expected 'available' or 'unspent' merit count in UserMeritsResponse"
            )
        }
        self.merits = UserMeritsSnapshot(
            available: available,
            used: raw.used,
            resetPrice: raw.resetPrice
        )
    }
}

/// Decodes Torn API v2 `/v2/user/personalstats` (both nested `cat=all` objects and flat
/// key-value dictionaries) into normalized lowercase dotted paths and leaf keys.
struct UserPersonalStatsResponse: Decodable, Sendable {
    let personalstats: UserPersonalStatsSnapshot

    enum CodingKeys: String, CodingKey { case personalstats }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let statsContainer = try container.nestedContainer(keyedBy: DynamicStringCodingKey.self, forKey: .personalstats)
        var counters: [String: Double] = [:]
        Self.flatten(statsContainer, prefix: nil, into: &counters)
        self.personalstats = UserPersonalStatsSnapshot(counters: counters)
    }

    private static func flatten(
        _ container: KeyedDecodingContainer<DynamicStringCodingKey>,
        prefix: String?,
        into counters: inout [String: Double]
    ) {
        for key in container.allKeys {
            let segment = key.stringValue.lowercased()
            let fullPath = prefix.map { "\($0).\(segment)" } ?? segment
            if let intValue = try? container.decode(Int.self, forKey: key) {
                let doubleValue = Double(intValue)
                if doubleValue.isFinite, doubleValue >= 0 {
                    counters[fullPath] = doubleValue
                    if counters[segment] == nil {
                        counters[segment] = doubleValue
                    }
                }
            } else if let doubleValue = try? container.decode(Double.self, forKey: key) {
                if doubleValue.isFinite, doubleValue >= 0 {
                    counters[fullPath] = doubleValue
                    if counters[segment] == nil {
                        counters[segment] = doubleValue
                    }
                }
            } else if let nested = try? container.nestedContainer(keyedBy: DynamicStringCodingKey.self, forKey: key) {
                flatten(nested, prefix: fullPath, into: &counters)
            }
        }
    }
}
