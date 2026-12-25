import XCTest
import SwiftUI
import AppKit
import os.log
@testable import MacTorn

/// Exercise the reported API values through parsing, model calculations and native
/// view evaluation. Ordinary controls retain their values; invalid results are nil.
final class HostileNumericTests: XCTestCase {
    private let logger = Logger(subsystem: "com.mactorn.tests", category: "HostileNumeric")

    func testBattleStatsOverflowThroughSnapshotParser() async throws {
        let service = UserSnapshotService(session: MockNetworkSession())
        for values in [[Int.max, 1], [Int.min, -1], [40, 2]] {
            let data = try JSONSerialization.data(withJSONObject: [
                "name": "Numeric fixture", "strength": values[0], "defense": values[1]
            ])
            let result = await service.parseSnapshot(data: data, requestedSelections: ["basic"], grantedSelections: nil)
            guard case .success(let payload, _) = result else { return XCTFail("Expected snapshot") }
            XCTAssertEqual(payload.battleStats.total, values[0] == 40 ? 42 : nil)
        }
    }

    func testBattleStatsTotalIsNilWhenTheSumOverflows() {
        XCTAssertNil(BattleStats(strength: Int.max, defense: 1).total)
        XCTAssertEqual(BattleStats(strength: 40, defense: 2).total, 42)
    }

    func testBattleStatsEffectiveModifiersClampAndGuardOverflow() {
        let clamped = BattleStats(
            strength: 1_000,
            defense: 2_000,
            speed: 3_000,
            dexterity: 4_000,
            strengthModifier: -100,
            defenseModifier: -150,
            speedModifier: Int.min,
            dexterityModifier: 25
        )
        XCTAssertEqual(clamped.effectiveStrength, 0)
        XCTAssertEqual(clamped.effectiveDefense, 0)
        XCTAssertEqual(clamped.effectiveSpeed, 0)
        XCTAssertEqual(clamped.effectiveDexterity, 5_000)
        XCTAssertEqual(clamped.effectiveTotal, 5_000)
        XCTAssertEqual(clamped.effectiveTotalModifierPercent, -50)

        // Absent modifiers never invent zero modifiers.
        let withoutModifiers = BattleStats(strength: 1_000, defense: 1_000, speed: 1_000, dexterity: 1_000)
        XCTAssertFalse(withoutModifiers.hasModifiers)
        XCTAssertNil(withoutModifiers.effectiveStrength)
        XCTAssertNil(withoutModifiers.effectiveTotal)
        XCTAssertNil(withoutModifiers.effectiveTotalModifierPercent)

        // Overflow in an individual effective stat or their sum returns nil.
        let individualOverflow = BattleStats(
            strength: Int.max / 2,
            defense: 100,
            speed: 100,
            dexterity: 100,
            strengthModifier: 200,
            defenseModifier: 0,
            speedModifier: 0,
            dexterityModifier: 0
        )
        XCTAssertNil(individualOverflow.effectiveStrength)
        XCTAssertNil(individualOverflow.effectiveTotal)

        let sumOverflow = BattleStats(
            strength: Int.max / 4,
            defense: Int.max / 4,
            speed: Int.max / 4,
            dexterity: 100,
            strengthModifier: 50,
            defenseModifier: 50,
            speedModifier: 50,
            dexterityModifier: 0
        )
        XCTAssertNotNil(sumOverflow.total)
        XCTAssertNotNil(sumOverflow.effectiveStrength)
        XCTAssertNil(sumOverflow.effectiveTotal)

        // Negative raw stat is rejected even with a clamping modifier.
        let negativeRaw = BattleStats(strength: -10, strengthModifier: -100)
        XCTAssertNil(negativeRaw.effectiveStrength)
    }

    func testBattleStatsZeroTotalSkipsShareAndGymTargetDivision() {
        let zeroStats = BattleStats(strength: 0, defense: 0, speed: 0, dexterity: 0)
        XCTAssertNil(zeroStats.statShare(for: zeroStats.strength))
        for gym in SpecialtyGym.allCases {
            XCTAssertNil(zeroStats.specialtyGymTarget(for: gym))
        }

        let normalStats = BattleStats(strength: 100, defense: 200, speed: 300, dexterity: 400)
        XCTAssertEqual(normalStats.statShare(for: normalStats.strength) ?? -1, 10.0, accuracy: 0.001)
        XCTAssertEqual(normalStats.statShare(for: normalStats.dexterity) ?? -1, 40.0, accuracy: 0.001)
    }

    func testBattleStatsSpecialtyGymTargetsCoverAllSixGyms() {
        // Balboas Gym: Def + Dex >= 1.25 * (Str + Spd)
        let balboasNeeded = BattleStats(strength: 100, defense: 60, speed: 100, dexterity: 60)
        XCTAssertEqual(
            balboasNeeded.specialtyGymTarget(for: .balboas),
            SpecialtyGymTarget(gym: .balboas, isReady: false, delta: 130)
        )
        let balboasExact = BattleStats(strength: 100, defense: 125, speed: 100, dexterity: 125)
        XCTAssertEqual(
            balboasExact.specialtyGymTarget(for: .balboas),
            SpecialtyGymTarget(gym: .balboas, isReady: true, delta: 0)
        )
        let balboasReady = BattleStats(strength: 100, defense: 150, speed: 100, dexterity: 150)
        XCTAssertEqual(
            balboasReady.specialtyGymTarget(for: .balboas),
            SpecialtyGymTarget(gym: .balboas, isReady: true, delta: 40)
        )

        // Frontline Fitness: Str + Spd >= 1.25 * (Def + Dex)
        let frontlineNeeded = BattleStats(strength: 100, defense: 100, speed: 100, dexterity: 100)
        XCTAssertEqual(
            frontlineNeeded.specialtyGymTarget(for: .frontlineFitness),
            SpecialtyGymTarget(gym: .frontlineFitness, isReady: false, delta: 50)
        )
        let frontlineReady = BattleStats(strength: 200, defense: 100, speed: 175, dexterity: 100)
        XCTAssertEqual(
            frontlineReady.specialtyGymTarget(for: .frontlineFitness),
            SpecialtyGymTarget(gym: .frontlineFitness, isReady: true, delta: 100)
        )

        // Gym 3000: Str >= 1.25 * max(Def, Spd, Dex)
        let gym3000Needed = BattleStats(strength: 124, defense: 100, speed: 80, dexterity: 50)
        XCTAssertEqual(
            gym3000Needed.specialtyGymTarget(for: .gym3000),
            SpecialtyGymTarget(gym: .gym3000, isReady: false, delta: 1)
        )
        let gym3000Ready = BattleStats(strength: 150, defense: 100, speed: 80, dexterity: 50)
        XCTAssertEqual(
            gym3000Ready.specialtyGymTarget(for: .gym3000),
            SpecialtyGymTarget(gym: .gym3000, isReady: true, delta: 20)
        )

        // Mr. Isoyamas: Def >= 1.25 * max(Str, Spd, Dex)
        let isoyamasNeeded = BattleStats(strength: 101, defense: 126, speed: 50, dexterity: 50)
        XCTAssertEqual(
            isoyamasNeeded.specialtyGymTarget(for: .mrIsoyamas),
            SpecialtyGymTarget(gym: .mrIsoyamas, isReady: false, delta: 1)
        )
        let isoyamasReady = BattleStats(strength: 101, defense: 127, speed: 50, dexterity: 50)
        XCTAssertEqual(
            isoyamasReady.specialtyGymTarget(for: .mrIsoyamas),
            SpecialtyGymTarget(gym: .mrIsoyamas, isReady: true, delta: 0)
        )

        // Total Rebound: Spd >= 1.25 * max(Str, Def, Dex)
        let reboundNeeded = BattleStats(strength: 100, defense: 200, speed: 200, dexterity: 100)
        XCTAssertEqual(
            reboundNeeded.specialtyGymTarget(for: .totalRebound),
            SpecialtyGymTarget(gym: .totalRebound, isReady: false, delta: 50)
        )
        let reboundReady = BattleStats(strength: 100, defense: 200, speed: 300, dexterity: 100)
        XCTAssertEqual(
            reboundReady.specialtyGymTarget(for: .totalRebound),
            SpecialtyGymTarget(gym: .totalRebound, isReady: true, delta: 40)
        )

        // Elites: Dex >= 1.25 * max(Str, Def, Spd)
        let elitesNeeded = BattleStats(strength: 400, defense: 100, speed: 100, dexterity: 450)
        XCTAssertEqual(
            elitesNeeded.specialtyGymTarget(for: .elites),
            SpecialtyGymTarget(gym: .elites, isReady: false, delta: 50)
        )
        let elitesReady = BattleStats(strength: 400, defense: 100, speed: 100, dexterity: 550)
        XCTAssertEqual(
            elitesReady.specialtyGymTarget(for: .elites),
            SpecialtyGymTarget(gym: .elites, isReady: true, delta: 40)
        )

        // Overflowing stats return nil cleanly.
        let overflowStats = BattleStats(strength: Int.max, defense: 1, speed: 0, dexterity: 0)
        XCTAssertNil(overflowStats.specialtyGymTarget(for: .balboas))
        XCTAssertNil(overflowStats.specialtyGymTarget(for: .gym3000))
    }

    func testOverflowingDurationsAndOrdinaryDeadline() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let clock = ServerClock.synchronized
        XCTAssertNil(clock.serverTimestamp(fetchedAt: now, plus: Int.max))
        XCTAssertNil(clock.serverTimestamp(fetchedAt: now, plus: Int.min))
        XCTAssertEqual(clock.serverTimestamp(fetchedAt: now, plus: 300), 1_700_000_300)
        let data = try JSONSerialization.data(withJSONObject: ["current": 1, "timeout": Int.max])
        let chain = try JSONDecoder().decode(FactionChain.self, from: data)
        XCTAssertEqual(chain.resolvingExpiry(fetchedAt: now, clock: clock).timeout, 0)
        XCTAssertEqual(FactionChain(current: 1, timeout: 300).resolvingExpiry(fetchedAt: now, clock: clock).timeout, 1_700_000_300)
    }

    func testStockPriceRepresentationsAreRejected() throws {
        for price: Any in ["NaN", "inf", "-inf", "1e300", 1e300, -1, Double(Int.max)] {
            let data = try JSONSerialization.data(withJSONObject: ["stocks": ["1": ["current_price": price]]])
            XCTAssertTrue(AppState.parseStocksMetadata(json: jsonObject(data), logger: logger).isEmpty)
        }
        for price: Any in ["123.5", 123.5, 123] {
            let data = try JSONSerialization.data(withJSONObject: ["stocks": ["1": ["current_price": price]]])
            XCTAssertNotNil(AppState.parseStocksMetadata(json: jsonObject(data), logger: logger)[1])
        }
    }

    func testStockProductsAndAggregateCannotOverflow() {
        let stock = StockHolding(stockId: 1, totalShares: 2, transactions: nil)
        for price in [Double.nan, .infinity, 1e300, Double(Int.max).nextDown] {
            let metadata = [1: StockMetadata(id: 1, name: "Fixture", acronym: "F", currentPrice: price)]
            XCTAssertNil(stock.marketValue(using: metadata))
        }
        let valid = [1: StockMetadata(id: 1, name: "Fixture", acronym: "F", currentPrice: 12.75)]
        XCTAssertEqual(stock.marketValue(using: valid), 25)
        XCTAssertNil(NumericSafety.optionalTotal([Int.max, 1]))
        XCTAssertNil(NumericSafety.optionalTotal([10, nil]))
        XCTAssertEqual(NumericSafety.optionalTotal([10, 20]), 30)
        let tx = StockTransaction(shares: Int.max, boughtPrice: 2, timeBought: 1)
        XCTAssertNil(StockHolding(stockId: 1, totalShares: 1, transactions: [tx]).totalCostBasis)
    }

    @MainActor
    func testInvalidStockCacheIsRemovedAndCanRefresh() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let bad = [1: StockMetadata(id: 1, name: "Fixture", acronym: "F", currentPrice: 1e300)]
        defaults.set(try JSONEncoder().encode(bad), forKey: "stocksMetadataCache")
        let session = MockNetworkSession()
        let state = AppState(session: session, defaults: defaults)
        defer { state.stopPolling() }
        await state.waitForHydration()
        XCTAssertTrue(state.stocksMetadata.isEmpty)
        XCTAssertNil(defaults.data(forKey: "stocksMetadataCache"))
        state.apiKey = "numeric-fixture"
        try session.setSuccessResponse(json: ["stocks": ["1": ["current_price": "12.75"]]])
        await state.fetchStocksMetadata()
        XCTAssertEqual(state.stocksMetadata[1]?.currentPrice, 12.75)
    }

    @MainActor
    func testBarClampAndAllDurationCallers() {
        XCTAssertEqual(NumericSafety.progress(current: Int.min, maximum: 1), 0)
        XCTAssertEqual(NumericSafety.progress(current: Int.max, maximum: 1), 1)
        XCTAssertEqual(NumericSafety.progress(current: 1, maximum: 4), 0.25)
        // This evaluates the accessibility percentage even with VoiceOver disabled.
        _ = MeterGrid(meters: [MeterReading(name: "Energy", current: Int.min, maximum: 1, color: .green)]).body
        let state = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { state.stopPolling() }
        let json: [String: Any] = ["energy": ["current": 0, "maximum": 1, "fulltime": Int.max],
            "nerve": ["current": 0, "maximum": 1], "life": ["current": 0, "maximum": 1],
            "happy": ["current": 0, "maximum": 1],
            "travel": ["destination": "Mexico", "time_left": Int.max]]
        state.player.data = try! JSONDecoder().decode(TornResponse.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(state.makeNextActionSnapshot().energyFullAt)
        XCTAssertNil(state.makeNextActionSnapshot().travelArrivalAt)
    }

    func testDecodedBountyAndPropertyTotals() throws {
        let bounties = try JSONDecoder().decode([Bounty].self, from: JSONSerialization.data(withJSONObject: [
            ["target_id": 1, "reward": Int.max], ["target_id": 1, "reward": 1]]))
        XCTAssertNil(NumericSafety.total(bounties.map(\.reward)))
        let properties = [PropertyInfo(marketprice: Int.max), PropertyInfo(marketprice: 1)]
        XCTAssertNil(NumericSafety.total(properties.map(\.marketprice)))
        XCTAssertEqual(NumericSafety.total([40, 2]), 42)
        XCTAssertNil(NumericSafety.total([Int.min]))
    }

    func testWarDifferenceAndMagnitudeDomain() {
        XCTAssertNil(NumericSafety.scoreLead(mine: 0, opponent: Int.min))
        XCTAssertNil(NumericSafety.scoreLead(mine: Int.min, opponent: 0))
        XCTAssertEqual(NumericSafety.scoreLead(mine: 0, opponent: Int.max), -Int.max)
        XCTAssertEqual(NumericSafety.scoreLead(mine: 50, opponent: 20), 30)
        XCTAssertEqual(NumericSafety.scoreLead(mine: 20, opponent: 50), -30)
    }

    func testOCAndActivityTimesRejectInvalidDomains() throws {
        let now = 1_700_000_000
        let oc = try JSONDecoder().decode(OrganizedCrime2.self, from: JSONSerialization.data(withJSONObject: [
            "id": 1, "name": "Fixture", "ready_at": Int.min]))
        XCTAssertNil(NumericSafety.remaining(until: oc.readyAt, now: now))
        XCTAssertNil(NumericSafety.elapsed(since: Int.min, now: now))
        XCTAssertEqual(NumericSafety.remaining(until: now + 300, now: now), 300)
        XCTAssertEqual(NumericSafety.remaining(until: now - 1, now: now), 0)
        XCTAssertEqual(NumericSafety.elapsed(since: now - 60, now: now), 60)
        XCTAssertEqual(NumericSafety.elapsed(since: now + 60, now: now), 0)
        let attack = try XCTUnwrap(UserSnapshotService.parseAttacks(
            ["attacks": ["1": ["code": "fixture", "timestamp_ended": Int.min]]])?.first)
        XCTAssertEqual(attack.timeAgo(at: Date(timeIntervalSince1970: Double(now))), "")
    }

    @MainActor
    func testHostileValuesRenderWithoutTrapping() throws {
        let state = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { state.stopPolling() }
        state.player.moneyData = MoneyData(cash: Int.max, vault: 1)
        state.player.propertiesData = [PropertyInfo(id: 1, marketprice: Int.max), PropertyInfo(id: 2, marketprice: 1)]
        state.player.bountiesOnMe = try JSONDecoder().decode([Bounty].self, from: JSONSerialization.data(withJSONObject: [
            ["target_id": 1, "reward": Int.max], ["target_id": 1, "reward": 1]]))
        state.player.stocksData = [StockHolding(stockId: 1, totalShares: 2, transactions: nil)]
        state.stocksMetadata = [1: StockMetadata(id: 1, name: "Fixture", acronym: "F", currentPrice: 1e300)]
        render(MoneyView().environment(state))
        render(PropertiesView().environment(state))
        render(StocksView().environment(state))
        render(StatusView().environment(state))
        let oc = OrganizedCrime2(id: 1, name: "Fixture", readyAt: Int.min)
        render(OC2StatusView(oc: oc, playerId: 1))
        let war = try JSONDecoder().decode(RankedWar.self, from: JSONSerialization.data(withJSONObject: [
            "id": 1, "start": 1, "end": 0, "target": 1, "factions": [
                ["id": 1, "name": "A", "score": 0], ["id": 2, "name": "B", "score": Int.min]]]))
        render(RankedWarView(war: war, myFactionId: 1))
        let event = try JSONDecoder().decode(TornEvent.self, from: JSONSerialization.data(withJSONObject: [
            "timestamp": Int.min, "event": "fixture"]))
        render(EventsView(events: [event]))
    }


    @MainActor
    func testNegativeChainDurationIsDiscardedAndSafeToRender() throws {
        let state = AppState(session: MockNetworkSession(), defaults: .createMockDefaults())
        defer { state.stopPolling() }
        let data = try JSONSerialization.data(withJSONObject: ["name": "Fixture", "chain": ["current": 1, "timeout": Int.min]])
        let faction = try JSONDecoder().decode(FactionData.self, from: data)
        let resolved = faction.resolvingChainExpiry(fetchedAt: Date(), clock: .synchronized)
        XCTAssertEqual(resolved.chain.timeout, 0)
        XCTAssertNil(resolved.chain.end)
        state.faction.basic = (faction)
        render(FactionView().environment(state))
        state.faction.basic = (resolved)
        render(FactionView().environment(state))
    }

    @MainActor
    private func render<V: View>(_ view: V) {
        let host = NSHostingView(rootView: view)
        host.frame = NSRect(x: 0, y: 0, width: 360, height: 640)
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(host.fittingSize.width.isFinite)
    }
}
