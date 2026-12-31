import Foundation

/// Pure, local Torn award progress evaluator. Maps `user/personalstats` counters against
/// cached `torn/honors` and `torn/medals` catalog definitions to compute completion
/// percentage, remaining count, and Torn rarity percentage without third-party calls.
enum AwardsProgressEvaluator {
    struct StatRule: Sendable {
        let statKeys: [String]
        let unitLabel: String
        let keywords: [String]
        let category: AwardCategory?
    }

    /// Ordered from most specific phrases to broader counters so description matching
    /// resolves the most accurate Torn personal stat first.
    private static let rules: [StatRule] = [
        // Crimes
        StatRule(
            statKeys: ["crimes.total", "crimes.offenses.total", "criminaloffenses"],
            unitLabel: "crimes",
            keywords: ["crimes", "crime", "criminal offenses", "offenses"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.theft", "theft"],
            unitLabel: "thefts",
            keywords: ["theft", "thefts", "steal"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.auto_theft", "auto_theft"],
            unitLabel: "auto thefts",
            keywords: ["auto theft", "car", "vehicle"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.drug_deals", "drug_deals"],
            unitLabel: "drug deals",
            keywords: ["drug deal"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.computer_crimes", "computer_crimes"],
            unitLabel: "computer crimes",
            keywords: ["computer crime", "hack"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.murder", "murder"],
            unitLabel: "murders",
            keywords: ["murder"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.fraud", "fraud"],
            unitLabel: "frauds",
            keywords: ["fraud"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.illicit_services", "illicit_services"],
            unitLabel: "illicit services",
            keywords: ["illicit"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.vandalism", "vandalism"],
            unitLabel: "vandalism",
            keywords: ["vandalism"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.counterfeiting", "counterfeiting"],
            unitLabel: "counterfeits",
            keywords: ["counterfeit"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.cybercrime", "cybercrime"],
            unitLabel: "cybercrimes",
            keywords: ["cybercrime"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.extortion", "extortion"],
            unitLabel: "extortions",
            keywords: ["extortion"],
            category: .crimes
        ),
        StatRule(
            statKeys: ["crimes.offenses.illegal_production", "illegal_production"],
            unitLabel: "illegal production",
            keywords: ["illegal production"],
            category: .crimes
        ),

        // Travel
        StatRule(
            statKeys: ["travel.total", "traveltimes"],
            unitLabel: "flights",
            keywords: ["travel", "flight", "flights", "times abroad"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.mexico", "mextravel"],
            unitLabel: "Mexico flights",
            keywords: ["mexico"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.cayman_islands", "caytravel"],
            unitLabel: "Cayman flights",
            keywords: ["cayman"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.canada", "cantravel"],
            unitLabel: "Canada flights",
            keywords: ["canada"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.hawaii", "hawtravel"],
            unitLabel: "Hawaii flights",
            keywords: ["hawaii"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.united_kingdom", "lontravel"],
            unitLabel: "UK flights",
            keywords: ["united kingdom", "london"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.argentina", "argtravel"],
            unitLabel: "Argentina flights",
            keywords: ["argentina"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.switzerland", "switravel"],
            unitLabel: "Switzerland flights",
            keywords: ["switzerland"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.japan", "japtravel"],
            unitLabel: "Japan flights",
            keywords: ["japan"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.china", "chitravel"],
            unitLabel: "China flights",
            keywords: ["china"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.united_arab_emirates", "dubtravel"],
            unitLabel: "UAE flights",
            keywords: ["united arab emirates", "dubai", "uae"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.south_africa", "soutravel"],
            unitLabel: "South Africa flights",
            keywords: ["south africa"],
            category: .travel
        ),
        StatRule(
            statKeys: ["travel.hunting.skill", "hunting"],
            unitLabel: "hunting",
            keywords: ["hunting"],
            category: .travel
        ),

        // Gym & Battle Stats
        StatRule(
            statKeys: ["battle_stats.total", "totalstats"],
            unitLabel: "battle stats",
            keywords: ["total battle stats", "battle stats"],
            category: .gym
        ),
        StatRule(
            statKeys: ["battle_stats.strength", "strength"],
            unitLabel: "strength",
            keywords: ["strength"],
            category: .gym
        ),
        StatRule(
            statKeys: ["battle_stats.defense", "defense"],
            unitLabel: "defense",
            keywords: ["defense"],
            category: .gym
        ),
        StatRule(
            statKeys: ["battle_stats.speed", "speed"],
            unitLabel: "speed",
            keywords: ["speed"],
            category: .gym
        ),
        StatRule(
            statKeys: ["battle_stats.dexterity", "dexterity"],
            unitLabel: "dexterity",
            keywords: ["dexterity"],
            category: .gym
        ),
        StatRule(
            statKeys: ["other.activity.time", "gym.trains", "trains"],
            unitLabel: "trains",
            keywords: ["train in the gym", "gym trains", "times in the gym"],
            category: .gym
        ),

        // Attacking & Combat
        StatRule(
            statKeys: ["attacking.attacks.won", "attackswon"],
            unitLabel: "attacks won",
            keywords: ["win", "attacks won", "defeat", "attack"],
            category: .attacking
        ),
        StatRule(
            statKeys: ["attacking.defends.won", "defendswon"],
            unitLabel: "defends won",
            keywords: ["defend", "defends"],
            category: .attacking
        ),
        StatRule(
            statKeys: ["attacking.hits.critical", "attackcriticalhits"],
            unitLabel: "critical hits",
            keywords: ["critical hit", "critical hits"],
            category: .attacking
        ),
        StatRule(
            statKeys: ["attacking.hits.one_hit_kills", "onehitkills"],
            unitLabel: "one-hit kills",
            keywords: ["one hit", "single hit"],
            category: .attacking
        ),
        StatRule(
            statKeys: ["attacking.attacks.assist", "attacksassisted"],
            unitLabel: "assists",
            keywords: ["assist"],
            category: .attacking
        ),
        StatRule(
            statKeys: ["attacking.attacks.stealth", "attacksstealthed"],
            unitLabel: "stealth attacks",
            keywords: ["stealth"],
            category: .attacking
        ),
        StatRule(
            statKeys: ["bounties.collected.amount", "bountiescollected"],
            unitLabel: "bounties",
            keywords: ["bounties collected", "collect", "bounty", "bounties"],
            category: .attacking
        ),

        // Drugs
        StatRule(
            statKeys: ["drugs.xanax", "xantaken"],
            unitLabel: "Xanax",
            keywords: ["xanax"],
            category: .drugs
        ),
        StatRule(
            statKeys: ["drugs.ecstasy", "exttaken"],
            unitLabel: "Ecstasy",
            keywords: ["ecstasy"],
            category: .drugs
        ),
        StatRule(
            statKeys: ["drugs.cannabis", "cantaken"],
            unitLabel: "Cannabis",
            keywords: ["cannabis"],
            category: .drugs
        ),
        StatRule(
            statKeys: ["drugs.vicodin", "victaken"],
            unitLabel: "Vicodin",
            keywords: ["vicodin"],
            category: .drugs
        ),
        StatRule(
            statKeys: ["drugs.lsd", "lsdtaken"],
            unitLabel: "LSD",
            keywords: ["lsd"],
            category: .drugs
        ),
        StatRule(
            statKeys: ["drugs.overdoses", "overdosed"],
            unitLabel: "overdoses",
            keywords: ["overdose"],
            category: .drugs
        ),
        StatRule(
            statKeys: ["drugs.total", "drugsused"],
            unitLabel: "drugs",
            keywords: ["drugs", "drug"],
            category: .drugs
        ),

        // Hospital & Jail
        StatRule(
            statKeys: ["hospital.reviving.revives", "revives"],
            unitLabel: "revives",
            keywords: ["revive"],
            category: .hospital
        ),
        StatRule(
            statKeys: ["hospital.medical_items_used", "medicalitemsused"],
            unitLabel: "medical items",
            keywords: ["medical item", "medical items", "blood bag"],
            category: .hospital
        ),
        StatRule(
            statKeys: ["jail.busts.success", "peoplebusted"],
            unitLabel: "busts",
            keywords: ["bust"],
            category: .hospital
        ),
        StatRule(
            statKeys: ["jail.bails.amount", "peoplebought"],
            unitLabel: "bails",
            keywords: ["bail"],
            category: .hospital
        ),

        // Items
        StatRule(
            statKeys: ["items.used.candy", "candyused"],
            unitLabel: "candy",
            keywords: ["candy", "candies"],
            category: .items
        ),
        StatRule(
            statKeys: ["items.used.alcohol", "alcoholused"],
            unitLabel: "alcohol",
            keywords: ["alcohol", "drink"],
            category: .items
        ),
        StatRule(
            statKeys: ["items.used.energy_drinks", "energydrinkused"],
            unitLabel: "energy drinks",
            keywords: ["energy drink"],
            category: .items
        ),
        StatRule(
            statKeys: ["items.used.boosters", "boostersused"],
            unitLabel: "boosters",
            keywords: ["booster"],
            category: .items
        ),
        StatRule(
            statKeys: ["items.found.city", "cityitemsbought"],
            unitLabel: "items",
            keywords: ["city", "find", "items"],
            category: .items
        ),

        // Money & Networth
        StatRule(
            statKeys: ["networth.total", "networth"],
            unitLabel: "networth",
            keywords: ["networth", "net worth"],
            category: .money
        ),
        StatRule(
            statKeys: ["trading.trades", "trades"],
            unitLabel: "trades",
            keywords: ["trade", "trades"],
            category: .money
        ),

        // Work & Commitment
        StatRule(
            statKeys: ["other.refills.energy", "refills"],
            unitLabel: "refills",
            keywords: ["refill"],
            category: .commitment
        ),
        StatRule(
            statKeys: ["other.activity.streak.best", "daysbeendonator", "useractivity"],
            unitLabel: "days",
            keywords: ["days", "day streak", "active"],
            category: .commitment
        ),
        StatRule(
            statKeys: ["missions.contracts.total", "contractscompleted"],
            unitLabel: "contracts",
            keywords: ["mission", "contract"],
            category: .competitions
        ),
        StatRule(
            statKeys: ["racing.races.won", "raceswon"],
            unitLabel: "races won",
            keywords: ["win", "race", "races"],
            category: .competitions
        ),
        StatRule(
            statKeys: ["racing.races.entered", "racesentered"],
            unitLabel: "races",
            keywords: ["enter", "race", "races"],
            category: .competitions
        ),
    ]

    /// Evaluates achieved counts, unspent merits, pinned goals, and upcoming award progress
    /// from cached catalogs, authoritative user award details, and personal stats.
    ///
    /// `achievedHonors` / `achievedMedals` are tri-state: `nil` means the user selection has
    /// not been loaded (or was denied/failed) and must never be presented as confirmed empty.
    nonisolated static func evaluate(
        honorsCatalog: [Int: TornHonorDefinition],
        medalsCatalog: [Int: TornMedalDefinition],
        achievedHonors: [UserAwardRecord]?,
        achievedMedals: [UserAwardRecord]?,
        honorDetails: [Int: UserAwardDetail] = [:],
        medalDetails: [Int: UserAwardDetail] = [:],
        merits: UserMeritsSnapshot?,
        personalStats: UserPersonalStatsSnapshot?,
        pinnedIDs: [AwardID]
    ) -> AwardsSummary {
        let achievedHonorIDs: Set<Int>? = achievedHonors.map { Set($0.map(\.id)) }
        let achievedMedalIDs: Set<Int>? = achievedMedals.map { Set($0.map(\.id)) }

        let maxHonorCirculation = honorsCatalog.values.compactMap(\.circulation).filter { $0 > 0 }.max()
        let maxMedalCirculation = medalsCatalog.values.compactMap(\.circulation).filter { $0 > 0 }.max()

        var upcoming: [AwardProgressItem] = []
        var emittedAwardIDs = Set<AwardID>()

        let hasStats = personalStats != nil && !(personalStats?.counters.isEmpty ?? true)
        let hasAuthoritativeProgress =
            honorDetails.values.contains { !$0.isUnlocked && ($0.progress?.target ?? 0) > 0 }
            || medalDetails.values.contains { !$0.isUnlocked && ($0.progress?.target ?? 0) > 0 }

        // Evaluate honors from catalog (combining authoritative details when available, or
        // personalStats only when user/honors has been confirmed loaded).
        for honor in honorsCatalog.values {
            let detail = honorDetails[honor.id]
            if detail?.isUnlocked == true || achievedHonorIDs?.contains(honor.id) == true {
                continue
            }
            let awardID = AwardID(kind: .honor, numericID: honor.id)
            if let detail, !detail.isUnlocked, let progress = detail.progress, progress.target > 0 {
                upcoming.append(makeAuthoritativeItem(
                    awardID: awardID,
                    name: detail.name.isEmpty ? honor.name : detail.name,
                    description: detail.description.isEmpty ? honor.description : detail.description,
                    category: honor.category,
                    progress: progress,
                    circulation: honor.circulation,
                    maxCirculation: maxHonorCirculation
                ))
                emittedAwardIDs.insert(awardID)
            } else if detail?.isTracked != false,
                      (achievedHonorIDs != nil || detail?.isUnlocked == false),
                      let personalStats, !personalStats.counters.isEmpty,
                      let item = evaluateAward(
                        awardID: awardID,
                        name: honor.name,
                        description: honor.description,
                        category: honor.category,
                        circulation: honor.circulation,
                        maxCirculation: maxHonorCirculation,
                        stats: personalStats
                      ) {
                upcoming.append(item)
                emittedAwardIDs.insert(awardID)
            }
        }

        // Include authoritative detailed honors even when the catalog is missing/partial.
        for detail in honorDetails.values where !detail.isUnlocked {
            let awardID = AwardID(kind: .honor, numericID: detail.id)
            guard !emittedAwardIDs.contains(awardID),
                  achievedHonorIDs?.contains(detail.id) != true,
                  let progress = detail.progress, progress.target > 0 else { continue }
            let catalogEntry = honorsCatalog[detail.id]
            let category = catalogEntry?.category
                ?? AwardCategory.resolve(rawType: nil, numericType: nil, description: detail.description)
            upcoming.append(makeAuthoritativeItem(
                awardID: awardID,
                name: detail.name,
                description: detail.description,
                category: category,
                progress: progress,
                circulation: catalogEntry?.circulation,
                maxCirculation: maxHonorCirculation
            ))
            emittedAwardIDs.insert(awardID)
        }

        // Evaluate medals from catalog.
        for medal in medalsCatalog.values {
            let detail = medalDetails[medal.id]
            if detail?.isUnlocked == true || achievedMedalIDs?.contains(medal.id) == true {
                continue
            }
            let awardID = AwardID(kind: .medal, numericID: medal.id)
            if let detail, !detail.isUnlocked, let progress = detail.progress, progress.target > 0 {
                upcoming.append(makeAuthoritativeItem(
                    awardID: awardID,
                    name: detail.name.isEmpty ? medal.name : detail.name,
                    description: detail.description.isEmpty ? medal.description : detail.description,
                    category: medal.category,
                    progress: progress,
                    circulation: medal.circulation,
                    maxCirculation: maxMedalCirculation
                ))
                emittedAwardIDs.insert(awardID)
            } else if detail?.isTracked != false,
                      (achievedMedalIDs != nil || detail?.isUnlocked == false),
                      let personalStats, !personalStats.counters.isEmpty,
                      let item = evaluateAward(
                        awardID: awardID,
                        name: medal.name,
                        description: medal.description,
                        category: medal.category,
                        circulation: medal.circulation,
                        maxCirculation: maxMedalCirculation,
                        stats: personalStats
                      ) {
                upcoming.append(item)
                emittedAwardIDs.insert(awardID)
            }
        }

        // Include authoritative detailed medals even when the catalog is missing/partial.
        for detail in medalDetails.values where !detail.isUnlocked {
            let awardID = AwardID(kind: .medal, numericID: detail.id)
            guard !emittedAwardIDs.contains(awardID),
                  achievedMedalIDs?.contains(detail.id) != true,
                  let progress = detail.progress, progress.target > 0 else { continue }
            let catalogEntry = medalsCatalog[detail.id]
            let category = catalogEntry?.category
                ?? AwardCategory.resolve(rawType: nil, numericType: nil, description: detail.description)
            upcoming.append(makeAuthoritativeItem(
                awardID: awardID,
                name: detail.name,
                description: detail.description,
                category: category,
                progress: progress,
                circulation: catalogEntry?.circulation,
                maxCirculation: maxMedalCirculation
            ))
            emittedAwardIDs.insert(awardID)
        }

        let sortedUpcoming = sort(upcoming, by: .closest)
        let upcomingByID = Dictionary(sortedUpcoming.map { ($0.awardID, $0) }, uniquingKeysWith: { first, _ in first })

        // Every stored pin is represented so completed or unavailable pins remain visible
        // with an unpin action rather than silently blocking the 5-pin cap.
        let pinned: [PinnedAwardItem] = pinnedIDs.map { pinID in
            if let item = upcomingByID[pinID] {
                return PinnedAwardItem(awardID: pinID, state: .tracking(item))
            }
            switch pinID.kind {
            case .honor:
                let detail = honorDetails[pinID.numericID]
                let catalogEntry = honorsCatalog[pinID.numericID]
                let resolvedName = catalogEntry?.name ?? detail?.name
                if achievedHonorIDs?.contains(pinID.numericID) == true || detail?.isUnlocked == true {
                    return PinnedAwardItem(
                        awardID: pinID,
                        state: .completed(name: resolvedName ?? "Honor #\(pinID.numericID)")
                    )
                }
                let reason: String
                if catalogEntry == nil && detail == nil {
                    reason = "Catalog unavailable"
                } else if achievedHonorIDs == nil && detail == nil {
                    reason = "Unlock status unavailable"
                } else {
                    reason = "Progress unavailable"
                }
                return PinnedAwardItem(awardID: pinID, state: .unavailable(name: resolvedName, reason: reason))
            case .medal:
                let detail = medalDetails[pinID.numericID]
                let catalogEntry = medalsCatalog[pinID.numericID]
                let resolvedName = catalogEntry?.name ?? detail?.name
                if achievedMedalIDs?.contains(pinID.numericID) == true || detail?.isUnlocked == true {
                    return PinnedAwardItem(
                        awardID: pinID,
                        state: .completed(name: resolvedName ?? "Medal #\(pinID.numericID)")
                    )
                }
                let reason: String
                if catalogEntry == nil && detail == nil {
                    reason = "Catalog unavailable"
                } else if achievedMedalIDs == nil && detail == nil {
                    reason = "Unlock status unavailable"
                } else {
                    reason = "Progress unavailable"
                }
                return PinnedAwardItem(awardID: pinID, state: .unavailable(name: resolvedName, reason: reason))
            }
        }

        let achievedHonorCount = achievedHonorIDs?.count
        let achievedMedalCount = achievedMedalIDs?.count

        return AwardsSummary(
            achievedHonors: achievedHonorCount,
            totalHonors: max(honorsCatalog.count, achievedHonorCount ?? 0),
            achievedMedals: achievedMedalCount,
            totalMedals: max(medalsCatalog.count, achievedMedalCount ?? 0),
            unspentMerits: merits?.available,
            hasPersonalStats: hasStats,
            hasAuthoritativeProgress: hasAuthoritativeProgress,
            upcoming: sortedUpcoming,
            pinned: pinned
        )
    }

    nonisolated static func sort(_ items: [AwardProgressItem], by order: AwardSortOrder) -> [AwardProgressItem] {
        items.sorted { lhs, rhs in
            switch order {
            case .closest:
                if lhs.progress != rhs.progress {
                    return lhs.progress > rhs.progress
                }
                if lhs.remaining != rhs.remaining {
                    return lhs.remaining < rhs.remaining
                }
                let lhsRarity = lhs.rarityPercent ?? -1
                let rhsRarity = rhs.rarityPercent ?? -1
                if lhsRarity != rhsRarity {
                    return lhsRarity > rhsRarity
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            case .rarity:
                let lhsRarity = lhs.rarityPercent ?? -1
                let rhsRarity = rhs.rarityPercent ?? -1
                if lhsRarity != rhsRarity {
                    return lhsRarity > rhsRarity
                }
                if lhs.progress != rhs.progress {
                    return lhs.progress > rhs.progress
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
        }
    }

    nonisolated static func filter(
        _ items: [AwardProgressItem],
        category: AwardCategory,
        excluding pinnedIDs: Set<AwardID> = [],
        sortOrder: AwardSortOrder = .closest
    ) -> [AwardProgressItem] {
        let filtered = items.filter { item in
            guard !pinnedIDs.contains(item.awardID) else { return false }
            return category == .all || item.category == category
        }
        return sort(filtered, by: sortOrder)
    }

    // MARK: - Safe Numeric Conversions

    /// Converts a finite positive `Double` to `Int` using `Int(exactly:)` on the rounded
    /// value, avoiding floating-point `Double(Int.max)` boundary traps (since `Double(Int.max)`
    /// rounds up to `2^63`). Returns `nil` for non-finite, `< 1`, or `> Int.max` inputs.
    nonisolated static func checkedPositiveInt(_ value: Double) -> Int? {
        guard value.isFinite, value >= 1 else { return nil }
        return Int(exactly: value.rounded())
    }

    /// Converts a finite non-negative `Double` to `Int` by flooring and saturating to `Int.max`
    /// without comparing against `Double(Int.max)`. Returns `nil` for `NaN`, `±Infinity`, or `< 0`.
    nonisolated static func saturatingNonNegativeInt(_ value: Double) -> Int? {
        guard value.isFinite, value >= 0 else { return nil }
        if value == 0 { return 0 }
        return Int(exactly: value.rounded(.down)) ?? Int.max
    }

    // MARK: - Per-Award Evaluation

    nonisolated static func rarityPercentage(circulation: Int?, maxCirculation: Int?) -> Double? {
        guard let circulation, circulation >= 0, let maxCirculation, maxCirculation > 0 else {
            return nil
        }
        if circulation == 0 { return 0 }
        let ratio = (Double(circulation) / Double(maxCirculation)) * 100.0
        return min(max(ratio, 0.1), 100.0)
    }

    /// Extracts the numeric threshold from a Torn award description, supporting comma-grouped
    /// integers (e.g. `"5,000"`) and shorthand suffixes (`"100k"`, `"10m"`, `"1b"`).
    nonisolated static func extractTarget(from description: String) -> Int? {
        let pattern = #"(?i)\$?\b(\d{1,3}(?:,\d{3})+|\d+(?:\.\d+)?)\s*([kmb])?\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let nsRange = NSRange(description.startIndex..<description.endIndex, in: description)
        let matches = regex.matches(in: description, range: nsRange)
        for match in matches {
            guard let numRange = Range(match.range(at: 1), in: description) else { continue }
            let rawNum = description[numRange].replacingOccurrences(of: ",", with: "")
            var multiplier = 1.0
            if match.range(at: 2).location != NSNotFound,
               let suffixRange = Range(match.range(at: 2), in: description) {
                switch description[suffixRange].lowercased() {
                case "k": multiplier = 1_000
                case "m": multiplier = 1_000_000
                case "b": multiplier = 1_000_000_000
                default: break
                }
            }
            if multiplier == 1.0 && !rawNum.contains(".") {
                if let exact = Int(rawNum), exact >= 1 {
                    return exact
                }
                continue
            }
            guard let base = Double(rawNum), base.isFinite, base > 0 else { continue }
            guard let target = checkedPositiveInt(base * multiplier) else { continue }
            return target
        }
        return nil
    }

    private nonisolated static func makeAuthoritativeItem(
        awardID: AwardID,
        name: String,
        description: String,
        category: AwardCategory,
        progress: UserAwardProgress,
        circulation: Int?,
        maxCirculation: Int?
    ) -> AwardProgressItem {
        let currentInt = max(0, progress.current)
        let target = max(1, progress.target)
        let ratio = NumericSafety.progress(current: currentInt, maximum: target)
        let percentComplete = min(100, max(0, Int((ratio * 100.0).rounded(.down))))
        let remaining = max(0, target - currentInt)
        let unitLabel = inferUnitLabel(description: description.lowercased(), category: category)
        return AwardProgressItem(
            awardID: awardID,
            name: name,
            description: description,
            category: category,
            current: currentInt,
            target: target,
            unitLabel: unitLabel,
            progress: ratio,
            percentComplete: percentComplete,
            remaining: remaining,
            rarityPercent: rarityPercentage(circulation: circulation, maxCirculation: maxCirculation)
        )
    }

    private nonisolated static func inferUnitLabel(description: String, category: AwardCategory) -> String {
        for rule in rules {
            if let ruleCategory = rule.category, ruleCategory != category && category != .other {
                continue
            }
            if rule.keywords.contains(where: { description.contains($0) }) {
                return rule.unitLabel
            }
        }
        return "progress"
    }

    private nonisolated static func evaluateAward(
        awardID: AwardID,
        name: String,
        description: String,
        category: AwardCategory,
        circulation: Int?,
        maxCirculation: Int?,
        stats: UserPersonalStatsSnapshot
    ) -> AwardProgressItem? {
        guard let target = extractTarget(from: description), target > 0 else {
            return nil
        }
        let lowerDesc = description.lowercased()
        guard let match = matchRule(description: lowerDesc, category: category, stats: stats) else {
            return nil
        }

        guard let currentInt = saturatingNonNegativeInt(match.current) else {
            return nil
        }
        let progress = NumericSafety.progress(current: currentInt, maximum: target)
        let percentComplete = min(100, max(0, Int((progress * 100.0).rounded(.down))))
        let remaining = max(0, target - currentInt)

        return AwardProgressItem(
            awardID: awardID,
            name: name,
            description: description,
            category: category,
            current: currentInt,
            target: target,
            unitLabel: match.unitLabel,
            progress: progress,
            percentComplete: percentComplete,
            remaining: remaining,
            rarityPercent: rarityPercentage(circulation: circulation, maxCirculation: maxCirculation)
        )
    }

    private nonisolated static func matchRule(
        description: String,
        category: AwardCategory,
        stats: UserPersonalStatsSnapshot
    ) -> (current: Double, unitLabel: String)? {
        // First pass: prefer rules whose category matches AND a keyword appears in the description.
        for rule in rules {
            if let ruleCategory = rule.category, ruleCategory != category && category != .other {
                continue
            }
            if rule.keywords.contains(where: { description.contains($0) }),
               let value = stats.value(for: rule.statKeys) {
                return (value, rule.unitLabel)
            }
        }
        // Second pass: allow keyword matches regardless of category (handles Torn's "Default" type).
        for rule in rules {
            if rule.keywords.contains(where: { description.contains($0) }),
               let value = stats.value(for: rule.statKeys) {
                return (value, rule.unitLabel)
            }
        }
        return nil
    }
}
