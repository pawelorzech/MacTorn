import Foundation
import os.log

private let userSnapshotLogger = Logger(
    subsystem: TornConstants.logSubsystem,
    category: "UserSnapshotService"
)

struct UserHTTPResponse {
    let data: Data
    let statusCode: Int
}



struct UserSnapshotPayload {
    let snapshot: TornResponse
    let money: MoneyData
    let networth: NetworthData?
    let battleStats: BattleStats
    let recentAttacks: [AttackResult]?
    let properties: [PropertyInfo]?
    let stocks: [StockHolding]

    init(
        snapshot: TornResponse,
        money: MoneyData,
        networth: NetworthData? = nil,
        battleStats: BattleStats,
        recentAttacks: [AttackResult]?,
        properties: [PropertyInfo]?,
        stocks: [StockHolding]
    ) {
        self.snapshot = snapshot
        self.money = money
        self.networth = networth
        self.battleStats = battleStats
        self.recentAttacks = recentAttacks
        self.properties = properties
        self.stocks = stocks
    }
}

struct UserActivityPayload {
    let events: [TornEvent]?
    let recentAttacks: [AttackResult]?
}

/// A section update from the combined v2 user response. `unchanged` is deliberately
/// distinct from a valid empty/null value: a partial or malformed sibling section must
/// not erase data successfully decoded on the previous poll.
enum UserV2Section<Value> {
    case unchanged
    case replace(Value)
}

enum OrganizedCrimeSection {
    case unchanged
    case replace(OrganizedCrime2?)
    case unavailable(message: String)
}

struct UserV2Payload {
    let organizedCrime: OrganizedCrimeSection
    let refills: UserV2Section<Refills>
    let education: UserV2Section<EducationStatus>
    let bounties: UserV2Section<[Bounty]>
    let bountiesTimestamp: Int?
    let bountiesDelay: Int?
    let notifications: UserV2Section<TornNotifications>
    /// Requested sections whose key was absent, null where null is not valid, or failed
    /// strict decoding. Valid sibling updates remain publishable.
    let malformedSelections: [String]
}

protocol UserSnapshotServicing: Sendable {
    func load(_ url: URL) async throws -> UserHTTPResponse
    func parseSnapshot(
        data: Data,
        requestedSelections: [String],
        grantedSelections: [String]?
    ) async -> TornServiceResult<UserSnapshotPayload>
}

/// Transport and decoding boundary for user-owned Torn endpoints. It does not know
/// `AppState`, budgets, endpoint health, notifications or account publication rules.
final class UserSnapshotService: UserSnapshotServicing, @unchecked Sendable {
    private let session: NetworkSession

    init(session: NetworkSession) {
        self.session = session
    }

    func load(_ url: URL) async throws -> UserHTTPResponse {
        let request = TornAPIClient.request(for: url)
        let (data, response) = try await session.data(for: request)
        return UserHTTPResponse(data: data, statusCode: (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func parseSnapshot(
        data: Data,
        requestedSelections: [String],
        grantedSelections: [String]?
    ) async -> TornServiceResult<UserSnapshotPayload> {
        await Task.detached(priority: .userInitiated) {
            let decoder = JSONDecoder()
            decoder.userInfo[snapshotContractSelectionsKey] = SnapshotContractRequest(
                requested: requestedSelections,
                granted: grantedSelections
            )
            do {
                let envelope = try decoder.decode(RawUserSnapshotEnvelope.self, from: data)
                switch envelope.outcome {
                case .apiError(let apiError):
                    return .apiError(apiError, responseBytes: data.count)
                case .contractUnsatisfied:
                    return .malformed(responseBytes: data.count)
                case .payload(let payload):
                    return .success(payload, responseBytes: data.count)
                }
            } catch let DecodingError.keyNotFound(key, context) {
                userSnapshotLogger.error(
                    "TornResponse decode: missing key '\(key.stringValue)' at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
                )
                return .malformed(responseBytes: data.count)
            } catch let DecodingError.typeMismatch(_, context) {
                userSnapshotLogger.error(
                    "TornResponse decode: type mismatch at \(context.codingPath.map(\.stringValue).joined(separator: "."))"
                )
                return .malformed(responseBytes: data.count)
            } catch {
                userSnapshotLogger.error(
                    "TornResponse decode failed: \(String(describing: type(of: error)))"
                )
                return .malformed(responseBytes: data.count)
            }
        }.value
    }

    /// `requested` is the selection set the request actually carried; a selection that was
    /// narrowed away is "unchanged", not "missing".
    static func makeUserV2Decoder(requested: Set<String>) -> @Sendable () -> JSONDecoder {
        {
            let decoder = JSONDecoder()
            decoder.userInfo[requestedUserSelectionsKey] = requested
            return decoder
        }
    }

    /// Decodes `/v2/user/virus`. An explicit `null` is the normal "not programming"
    /// answer. Missing or malformed data is a contract failure and must preserve the
    /// previous value rather than falsely announcing that a virus finished.
    static func decodeVirus(_ data: Data, _ json: [String: Any]) -> VirusProgramming?? {
        guard json.keys.contains("virus") else { return nil }
        if json["virus"] is NSNull { return .some(nil) }
        guard let dict = json["virus"] as? [String: Any],
              let until = dict["until"] as? Int,
              let item = dict["item"] as? [String: Any],
              let itemID = item["id"] as? Int,
              let name = item["name"] as? String else { return nil }
        return .some(VirusProgramming(itemID: itemID, name: name, until: until))
    }

    /// Decodes `/v2/user/races`. Returns `RacingStatus(activeRace: nil)` when the player has
    /// no active race (`in_progress` or `open`), and `nil` on a missing/malformed contract so
    /// the previous value is preserved rather than falsely marking the player idle.
    static func decodeRacingStatus(_ data: Data, _ json: [String: Any]) -> RacingStatus? {
        guard let races = json["races"] as? [[String: Any]] else { return nil }
        var bestInProgress: ActiveRace?
        var firstOpen: ActiveRace?

        for race in races {
            guard let id = race["id"] as? Int,
                  let rawStatus = race["status"] as? String else {
                return nil
            }
            let status = rawStatus.lowercased()
            let title = race["title"] as? String
            let schedule = race["schedule"] as? [String: Any]
            let endRaw = schedule?["end"] as? Int
            let finishesAt = (endRaw ?? 0) > 0 ? endRaw : nil

            if status == "in_progress" {
                let candidate = ActiveRace(id: id, title: title, finishesAt: finishesAt)
                if let current = bestInProgress {
                    let currentEnd = current.finishesAt ?? Int.max
                    let candidateEnd = candidate.finishesAt ?? Int.max
                    if candidateEnd < currentEnd {
                        bestInProgress = candidate
                    }
                } else {
                    bestInProgress = candidate
                }
            } else if status == "open", firstOpen == nil {
                firstOpen = ActiveRace(id: id, title: title, finishesAt: finishesAt)
            }
        }

        return RacingStatus(activeRace: bestInProgress ?? firstOpen)
    }

    /// Decodes `/v2/user/missions` (`UserMissionsResponse`). Returns `nil` on a missing or
    /// malformed contract so the previous value is preserved rather than wiping active timers.
    static func decodeMissions(_ data: Data, _ json: [String: Any]) -> UserMissions? {
        guard let missionsDict = json["missions"] as? [String: Any] else { return nil }
        let credits = missionsDict["credits"] as? Int ?? 0

        var givers: [MissionGiver] = []
        if let rawGivers = missionsDict["givers"] {
            if !(rawGivers is NSNull) {
                guard let giverList = rawGivers as? [[String: Any]] else { return nil }
                for giverDict in giverList {
                    guard let id = giverDict["id"] as? Int,
                          let name = giverDict["name"] as? String else {
                        return nil
                    }
                    var contracts: [MissionContract] = []
                    if let rawContracts = giverDict["contracts"], !(rawContracts is NSNull) {
                        guard let contractList = rawContracts as? [[String: Any]] else { return nil }
                        for contractDict in contractList {
                            guard let title = contractDict["title"] as? String,
                                  let status = contractDict["status"] as? String else {
                                return nil
                            }
                            let expiresRaw = contractDict["expires_at"] as? Int
                            contracts.append(MissionContract(
                                title: title,
                                difficulty: contractDict["difficulty"] as? String,
                                status: status,
                                createdAt: contractDict["created_at"] as? Int,
                                startedAt: contractDict["started_at"] as? Int,
                                expiresAt: (expiresRaw ?? 0) > 0 ? expiresRaw : nil,
                                completedAt: contractDict["completed_at"] as? Int
                            ))
                        }
                    }
                    givers.append(MissionGiver(id: id, name: name, contracts: contracts))
                }
            }
        }

        var rewards: [MissionReward] = []
        if let rawRewards = missionsDict["rewards"], !(rawRewards is NSNull) {
            guard let rewardList = rawRewards as? [[String: Any]] else { return nil }
            for rewardDict in rewardList {
                let details: MissionRewardDetails?
                if let detailsDict = rewardDict["details"] as? [String: Any] {
                    details = MissionRewardDetails(
                        id: detailsDict["id"] as? Int,
                        name: detailsDict["name"] as? String,
                        amount: detailsDict["amount"] as? Int
                    )
                } else {
                    details = nil
                }
                let expiresRaw = rewardDict["expires_at"] as? Int
                rewards.append(MissionReward(
                    type: rewardDict["type"] as? String,
                    details: details,
                    cost: rewardDict["cost"] as? Int,
                    expiresAt: (expiresRaw ?? 0) > 0 ? expiresRaw : nil
                ))
            }
        }

        return UserMissions(credits: credits, givers: givers, rewards: rewards)
    }

    /// Decodes `/v2/user/personalstats?cat=drugs`. Returns `nil` on a missing or malformed
    /// contract so the previous value is preserved rather than wiping cumulative rehab history.
    static func decodePersonalDrugStats(_ data: Data, _ json: [String: Any]) -> PersonalDrugStats? {
        guard let personalStats = json["personalstats"] as? [String: Any],
              let drugs = personalStats["drugs"] as? [String: Any],
              let rehabs = drugs["rehabilitations"] as? [String: Any],
              let amount = rehabs["amount"] as? Int else {
            return nil
        }
        let fees = rehabs["fees"] as? Int ?? 0
        let xanax = drugs["xanax"] as? Int ?? 0
        let overdoses = drugs["overdoses"] as? Int ?? 0
        return PersonalDrugStats(
            rehabilitations: amount,
            rehabilitationFees: fees,
            xanax: xanax,
            overdoses: overdoses
        )
    }

    static func parseAttacks(_ json: [String: Any]) -> [AttackResult]? {
        guard let attacks = json["attacks"] as? [String: [String: Any]] else { return nil }
        return attacks.values.compactMap { attack in
            guard let code = attack["code"] as? String else { return nil }
            return AttackResult(
                code: code,
                timestampStarted: attack["timestamp_started"] as? Int,
                timestampEnded: attack["timestamp_ended"] as? Int,
                attackerId: attack["attacker_id"] as? Int,
                attackerName: attack["attacker_name"] as? String,
                defenderId: attack["defender_id"] as? Int,
                defenderName: attack["defender_name"] as? String,
                result: attack["result"] as? String,
                respect: attack["respect"] as? Double
            )
        }.sorted { lhs, rhs in
            let lhsEnd = lhs.timestampEnded ?? 0
            let rhsEnd = rhs.timestampEnded ?? 0
            if lhsEnd != rhsEnd { return lhsEnd > rhsEnd }
            return (lhs.code ?? "") < (rhs.code ?? "")
        }
    }
}

private let snapshotContractSelectionsKey = CodingUserInfoKey(rawValue: "snapshotContractSelections")!

private struct SnapshotContractRequest {
    let requested: [String]
    let granted: [String]?
}

private struct AnyCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int?
    init?(stringValue: String) { self.stringValue = stringValue; self.intValue = Int(stringValue) }
    init?(intValue: Int) { self.stringValue = String(intValue); self.intValue = intValue }
    init(_ raw: String) { self.stringValue = raw; self.intValue = Int(raw) }
}

private enum AttackKeys: String, CodingKey {
    case code, result, respect
    case timestampStarted = "timestamp_started"
    case timestampEnded = "timestamp_ended"
    case attackerId = "attacker_id"
    case attackerName = "attacker_name"
    case defenderId = "defender_id"
    case defenderName = "defender_name"
}

private func decodeAttacks<K: CodingKey>(
    from container: KeyedDecodingContainer<K>,
    forKey key: K
) -> [AttackResult]? {
    guard let map = try? container.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key) else {
        return nil
    }
    var results: [AttackResult] = []
    results.reserveCapacity(map.allKeys.count)
    for attackKey in map.allKeys {
        guard let attack = try? map.nestedContainer(keyedBy: AttackKeys.self, forKey: attackKey) else {
            return nil
        }
        guard let code = try? attack.decode(String.self, forKey: .code) else { continue }
        results.append(
            AttackResult(
                code: code,
                timestampStarted: try? attack.decode(Int.self, forKey: .timestampStarted),
                timestampEnded: try? attack.decode(Int.self, forKey: .timestampEnded),
                attackerId: try? attack.decode(Int.self, forKey: .attackerId),
                attackerName: try? attack.decode(String.self, forKey: .attackerName),
                defenderId: try? attack.decode(Int.self, forKey: .defenderId),
                defenderName: try? attack.decode(String.self, forKey: .defenderName),
                result: try? attack.decode(String.self, forKey: .result),
                respect: try? attack.decode(Double.self, forKey: .respect)
            )
        )
    }
    return results.sorted { lhs, rhs in
        let lhsEnd = lhs.timestampEnded ?? 0
        let rhsEnd = rhs.timestampEnded ?? 0
        if lhsEnd != rhsEnd { return lhsEnd > rhsEnd }
        return (lhs.code ?? "") < (rhs.code ?? "")
    }
}

/// Single-pass decoder for the v1 fast-user payload. Checks the Torn error envelope and
/// semantic contract before decoding `TornResponse`, `MoneyData`, `BattleStats`, attacks,
/// properties and stocks from the same JSON parse tree — eliminating the double parse and
/// per-stock `JSONSerialization.data` round-trip.
private struct RawUserSnapshotEnvelope: Decodable {
    enum Outcome {
        case apiError(TornAPIError)
        case contractUnsatisfied
        case payload(UserSnapshotPayload)
    }

    let outcome: Outcome

    private enum Keys: String, CodingKey {
        case name, playerId = "player_id"
        case energy, nerve, life, happy
        case cooldowns, travel, properties, stocks, attacks, icons
        case money, moneyOnhand = "money_onhand", vaultAmount = "vault_amount"
        case propertyVault = "property_vault", points, donator, caymanBank = "cayman_bank", cityBank = "city_bank", networth
        case strength, defense, speed, dexterity
    }

    private enum MoneyNestedKeys: String, CodingKey { case vault }
    private enum CityBankKeys: String, CodingKey { case amount, timeLeft = "time_left" }
    private enum NetworthKeys: String, CodingKey {
        case total, pending, wallet, bank, points, cayman, vault, piggybank, items
        case displaycase, bazaar, itemmarket, properties, stockmarket, auctionhouse
        case company, bookie, enlistedcars, loan, unpaidfees, trade
    }
    private enum PropertyKeys: String, CodingKey {
        case propertyId = "property_id", property, status, cost, marketprice, happy, rented
    }
    private enum RentedKeys: String, CodingKey { case daysLeft = "days_left" }

    init(from decoder: Decoder) throws {
        // 1. Torn API error envelope (v1 nested or v2 top-level).
        if let error = try tornAPIError(in: decoder) {
            outcome = .apiError(error)
            return
        }

        let container = try decoder.container(keyedBy: Keys.self)

        // 2. Semantic contract evidence check on the already-parsed JSON tree.
        if let req = decoder.userInfo[snapshotContractSelectionsKey] as? SnapshotContractRequest {
            let requested = Set(req.requested)
            let available = req.granted.map { requested.intersection(Set($0)) } ?? requested
            guard !available.isEmpty, available.contains(where: { Self.hasEvidence(for: $0, in: container) }) else {
                outcome = .contractUnsatisfied
                return
            }
        }

        // 3. Decode core `TornResponse` from the same decoder (no re-tokenization).
        let snapshot = try TornResponse(from: decoder)

        // 4. Decode companion sections from the same container with identical lenient rules.
        let money = Self.decodeMoney(from: container)
        let networth = Self.decodeNetworth(from: container)
        let battleStats = Self.decodeBattleStats(from: container)
        let attacks = decodeAttacks(from: container, forKey: .attacks)
        let properties = Self.decodeProperties(from: container)
        let stocks = Self.decodeStocks(from: container)

        outcome = .payload(
            UserSnapshotPayload(
                snapshot: snapshot,
                money: money,
                networth: networth,
                battleStats: battleStats,
                recentAttacks: attacks,
                properties: properties,
                stocks: stocks
            )
        )
    }

    private static func isJSONObject(_ container: KeyedDecodingContainer<Keys>, key: Keys) -> Bool {
        (try? container.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key)) != nil
    }

    private static func isJSONNumberOrBool(_ container: KeyedDecodingContainer<Keys>, key: Keys) -> Bool {
        (try? container.decode(Int.self, forKey: key)) != nil
            || (try? container.decode(Double.self, forKey: key)) != nil
            || (try? container.decode(Bool.self, forKey: key)) != nil
    }

    private static func hasEvidence(for selection: String, in c: KeyedDecodingContainer<Keys>) -> Bool {
        switch selection {
        case "basic", "profile":
            return (try? c.decode(String.self, forKey: .name)) != nil || isJSONNumberOrBool(c, key: .playerId)
        case "bars":
            return isJSONObject(c, key: .energy) && isJSONObject(c, key: .nerve)
                && isJSONObject(c, key: .life) && isJSONObject(c, key: .happy)
        case "cooldowns":
            return isJSONObject(c, key: .cooldowns)
        case "travel":
            return isJSONObject(c, key: .travel)
        case "properties":
            return isJSONObject(c, key: .properties)
        case "stocks":
            return isJSONObject(c, key: .stocks)
        case "icons":
            return isJSONObject(c, key: .icons)
        case "money":
            return c.contains(.moneyOnhand) || c.contains(.points) || c.contains(.caymanBank)
                || c.contains(.cityBank) || c.contains(.vaultAmount) || c.contains(.propertyVault)
                || c.contains(.networth)
        case "networth":
            return isJSONObject(c, key: .networth)
        case "battlestats":
            return isJSONNumberOrBool(c, key: .strength) || isJSONNumberOrBool(c, key: .defense)
                || isJSONNumberOrBool(c, key: .speed) || isJSONNumberOrBool(c, key: .dexterity)
        default:
            return false
        }
    }

    private static func decodeMoney(from c: KeyedDecodingContainer<Keys>) -> MoneyData {
        let cash = (try? c.decode(Int.self, forKey: .moneyOnhand)) ?? 0
        let vault: Int
        if let value = try? c.decode(Int.self, forKey: .vaultAmount) {
            vault = value
        } else if let value = try? c.decode(Int.self, forKey: .propertyVault) {
            vault = value
        } else if let money = try? c.nestedContainer(keyedBy: MoneyNestedKeys.self, forKey: .money) {
            vault = (try? money.decode(Int.self, forKey: .vault)) ?? 0
        } else {
            vault = 0
        }
        let cityBankAmount: Int
        let cityBankTimeLeft: Int?
        if let cityBank = try? c.nestedContainer(keyedBy: CityBankKeys.self, forKey: .cityBank) {
            cityBankAmount = (try? cityBank.decode(Int.self, forKey: .amount)) ?? 0
            cityBankTimeLeft = (try? cityBank.decode(Int.self, forKey: .timeLeft)).map { max(0, $0) }
        } else {
            cityBankAmount = 0
            cityBankTimeLeft = nil
        }
        return MoneyData(
            cash: cash,
            vault: vault,
            points: (try? c.decode(Int.self, forKey: .points)) ?? 0,
            tokens: (try? c.decode(Int.self, forKey: .donator)) ?? 0,
            cayman: (try? c.decode(Int.self, forKey: .caymanBank)) ?? 0,
            cityBankAmount: cityBankAmount,
            cityBankTimeLeft: cityBankTimeLeft
        )
    }

    private static func decodeNetworth(from c: KeyedDecodingContainer<Keys>) -> NetworthData? {
        guard let nw = try? c.nestedContainer(keyedBy: NetworthKeys.self, forKey: .networth),
              let total = try? nw.decode(Int.self, forKey: .total) else {
            return nil
        }
        return NetworthData(
            total: total,
            pending: (try? nw.decode(Int.self, forKey: .pending)) ?? 0,
            wallet: (try? nw.decode(Int.self, forKey: .wallet)) ?? 0,
            bank: (try? nw.decode(Int.self, forKey: .bank)) ?? 0,
            points: (try? nw.decode(Int.self, forKey: .points)) ?? 0,
            cayman: (try? nw.decode(Int.self, forKey: .cayman)) ?? 0,
            vault: (try? nw.decode(Int.self, forKey: .vault)) ?? 0,
            piggybank: (try? nw.decode(Int.self, forKey: .piggybank)) ?? 0,
            items: (try? nw.decode(Int.self, forKey: .items)) ?? 0,
            displaycase: (try? nw.decode(Int.self, forKey: .displaycase)) ?? 0,
            bazaar: (try? nw.decode(Int.self, forKey: .bazaar)) ?? 0,
            itemmarket: (try? nw.decode(Int.self, forKey: .itemmarket)) ?? 0,
            properties: (try? nw.decode(Int.self, forKey: .properties)) ?? 0,
            stockmarket: (try? nw.decode(Int.self, forKey: .stockmarket)) ?? 0,
            auctionhouse: (try? nw.decode(Int.self, forKey: .auctionhouse)) ?? 0,
            company: (try? nw.decode(Int.self, forKey: .company)) ?? 0,
            bookie: (try? nw.decode(Int.self, forKey: .bookie)) ?? 0,
            enlistedcars: (try? nw.decode(Int.self, forKey: .enlistedcars)) ?? 0,
            loan: (try? nw.decode(Int.self, forKey: .loan)) ?? 0,
            unpaidfees: (try? nw.decode(Int.self, forKey: .unpaidfees)) ?? 0,
            trade: (try? nw.decode(Int.self, forKey: .trade)) ?? 0
        )
    }

    private static func decodeBattleStats(from c: KeyedDecodingContainer<Keys>) -> BattleStats {
        BattleStats(
            strength: (try? c.decode(Int.self, forKey: .strength)) ?? 0,
            defense: (try? c.decode(Int.self, forKey: .defense)) ?? 0,
            speed: (try? c.decode(Int.self, forKey: .speed)) ?? 0,
            dexterity: (try? c.decode(Int.self, forKey: .dexterity)) ?? 0
        )
    }

    private static func decodeProperties(from c: KeyedDecodingContainer<Keys>) -> [PropertyInfo]? {
        guard let map = try? c.nestedContainer(keyedBy: AnyCodingKey.self, forKey: .properties) else {
            return nil
        }
        var results: [PropertyInfo] = []
        results.reserveCapacity(map.allKeys.count)
        for key in map.allKeys {
            guard let prop = try? map.nestedContainer(keyedBy: PropertyKeys.self, forKey: key) else {
                return nil
            }
            let rented = try? prop.nestedContainer(keyedBy: RentedKeys.self, forKey: .rented)
            results.append(
                PropertyInfo(
                    id: (try? prop.decode(Int.self, forKey: .propertyId)) ?? Int(key.stringValue) ?? 0,
                    propertyType: (try? prop.decode(String.self, forKey: .property)) ?? "",
                    status: (try? prop.decode(String.self, forKey: .status)) ?? "",
                    cost: (try? prop.decode(Int.self, forKey: .cost)) ?? 0,
                    marketprice: (try? prop.decode(Int.self, forKey: .marketprice)) ?? 0,
                    happy: (try? prop.decode(Int.self, forKey: .happy)) ?? 0,
                    rented: rented != nil,
                    rentDaysLeft: rented.flatMap { try? $0.decode(Int.self, forKey: .daysLeft) }
                )
            )
        }
        return results.sorted { $0.id < $1.id }
    }

    private static func decodeStocks(from c: KeyedDecodingContainer<Keys>) -> [StockHolding] {
        guard let map = try? c.nestedContainer(keyedBy: AnyCodingKey.self, forKey: .stocks) else {
            return []
        }
        var results: [StockHolding] = []
        results.reserveCapacity(map.allKeys.count)
        for key in map.allKeys {
            if let holding = try? map.decode(StockHolding.self, forKey: key) {
                results.append(holding)
            } else if (try? map.nestedContainer(keyedBy: AnyCodingKey.self, forKey: key)) == nil {
                // Mirror `json["stocks"] as? [String: [String: Any]]`: a non-object entry rejects the map.
                return []
            }
        }
        return results.sorted { $0.stockId < $1.stockId }
    }
}

extension UserActivityPayload: Decodable {
    private enum CodingKeys: String, CodingKey {
        case events, attacks
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        // Keep absent or explicit `null` `events` distinct from an empty object `{}` so a
        // partial 200 response never wipes the user's existing event list.
        if container.contains(.events), (try? container.decodeNil(forKey: .events)) != true,
           let rawEvents = try? container.decode([String: TornEvent].self, forKey: .events) {
            events = rawEvents
                .map { apiID, event in event.identified(by: apiID) }
                .sorted { lhs, rhs in
                    if lhs.timestamp != rhs.timestamp { return lhs.timestamp > rhs.timestamp }
                    return lhs.id < rhs.id
                }
        } else {
            events = nil
        }

        recentAttacks = decodeAttacks(from: container, forKey: .attacks)
    }
}

private let requestedUserSelectionsKey = CodingUserInfoKey(rawValue: "requestedUserSelections")!

extension UserV2Payload: Decodable {
    private enum CodingKeys: String, CodingKey {
        case organizedCrime, refills, education, bounties, bountiesTimestamp = "bounties_timestamp",
             bountiesDelay = "bounties_delay", notifications
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let requested = decoder.userInfo[requestedUserSelectionsKey] as? Set<String> ?? []
        var malformed: [String] = []

        func section<Value: Decodable>(_ type: Value.Type, key: CodingKeys) -> UserV2Section<Value> {
            let selection = key.rawValue.lowercased()
            guard requested.contains(selection) else { return .unchanged }
            guard let value = try? container.decode(type, forKey: key) else {
                malformed.append(selection)
                return .unchanged
            }
            return .replace(value)
        }

        if !requested.contains("organizedcrime") {
            organizedCrime = .unchanged
        } else if container.contains(.organizedCrime),
                  (try? container.decodeNil(forKey: .organizedCrime)) == true {
            organizedCrime = .replace(nil)
        } else {
            if let error = try? container.decode(OrganizedCrimeAPIError.self, forKey: .organizedCrime),
               error.code == 27 {
                organizedCrime = .unavailable(message: error.error)
            } else {
                switch section(OrganizedCrime2.self, key: .organizedCrime) {
                case .unchanged: organizedCrime = .unchanged
                case .replace(let value): organizedCrime = .replace(value)
                }
            }
        }
        refills = section(Refills.self, key: .refills)
        education = section(EducationStatus.self, key: .education)
        bounties = section([Bounty].self, key: .bounties)
        bountiesTimestamp = try? container.decodeIfPresent(Int.self, forKey: .bountiesTimestamp)
        bountiesDelay = try? container.decodeIfPresent(Int.self, forKey: .bountiesDelay)
        notifications = section(TornNotifications.self, key: .notifications)
        malformedSelections = malformed
    }
}

private struct OrganizedCrimeAPIError: Decodable {
    let code: Int
    let error: String
}
