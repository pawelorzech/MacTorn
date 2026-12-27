import XCTest
@testable import MacTorn

/// Money as the user snapshot parser reads it from the v1 `money` selection.
final class MoneyDataTests: XCTestCase {
    private func decodeMoney(
        _ json: [String: Any],
        requestedSelections: [String] = ["money"],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> MoneyData {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData(json)
        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: requestedSelections,
            grantedSelections: nil
        )
        let payload: UserSnapshotPayload?
        if case .success(let decoded, _) = result {
            payload = decoded
        } else {
            payload = nil
        }
        return try XCTUnwrap(payload, "Expected snapshot payload, got \(result)", file: file, line: line).money
    }

    func testReadsEveryBalance() async throws {
        let money = try await decodeMoney(TornAPIFixtures.moneyData)
        XCTAssertEqual(money.cash, 1000000)
        XCTAssertEqual(money.vault, 50000000)
        XCTAssertEqual(money.points, 5000)
        XCTAssertEqual(money.tokens, 100)
        XCTAssertEqual(money.cayman, 100000000)
    }

    func testMissingBalancesReadAsZero() async throws {
        let money = try await decodeMoney(["money_onhand": 500000])
        XCTAssertEqual(money.cash, 500000)
        XCTAssertEqual(money.vault, 0)
        XCTAssertEqual(money.points, 0)
        XCTAssertEqual(money.tokens, 0)
        XCTAssertEqual(money.cayman, 0)
    }

    func testVaultFallsBackToPropertyVaultThenNestedMoneyVault() async throws {
        let propertyVault = try await decodeMoney(["property_vault": 7])
        XCTAssertEqual(propertyVault.vault, 7)

        let nestedVault = try await decodeMoney(
            ["name": "VaultFixture", "money": ["vault": 9]],
            requestedSelections: ["basic"]
        )
        XCTAssertEqual(nestedVault.vault, 9)

        let preferredVault = try await decodeMoney(["vault_amount": 3, "property_vault": 7])
        XCTAssertEqual(preferredVault.vault, 3)
    }

    func testLargeNumbers() async throws {
        let money = try await decodeMoney([
            "money_onhand": 999999999999,
            "vault_amount": 9999999999999,
            "points": 100000,
            "donator": 50000,
            "cayman_bank": 99999999999999,
        ])
        XCTAssertEqual(money.cash, 999999999999)
        XCTAssertEqual(money.vault, 9999999999999)
        XCTAssertEqual(money.points, 100000)
        XCTAssertEqual(money.tokens, 50000)
        XCTAssertEqual(money.cayman, 99999999999999)
    }

    func testDecodesCityBankInvestment() async throws {
        let active = try await decodeMoney([
            "money_onhand": 1_840_500,
            "city_bank": ["amount": 2_000_000_000, "time_left": 388_800],
        ])
        XCTAssertEqual(active.cityBankAmount, 2_000_000_000)
        XCTAssertEqual(active.cityBankTimeLeft, 388_800)

        let matured = try await decodeMoney([
            "city_bank": ["amount": 2_000_000_000, "time_left": 0],
        ])
        XCTAssertEqual(matured.cityBankAmount, 2_000_000_000)
        XCTAssertEqual(matured.cityBankTimeLeft, 0)
    }

    func testMissingOrMalformedCityBankLeavesTimeLeftUnconfirmed() async throws {
        let missing = try await decodeMoney(["money_onhand": 500_000])
        XCTAssertEqual(missing.cityBankAmount, 0)
        XCTAssertNil(missing.cityBankTimeLeft)

        let nullBank = try await decodeMoney(["money_onhand": 500_000, "city_bank": NSNull()])
        XCTAssertEqual(nullBank.cityBankAmount, 0)
        XCTAssertNil(nullBank.cityBankTimeLeft)

        let malformedFields = try await decodeMoney([
            "money_onhand": 500_000,
            "city_bank": ["amount": "not-a-number", "time_left": "bad"],
        ])
        XCTAssertEqual(malformedFields.cityBankAmount, 0)
        XCTAssertNil(malformedFields.cityBankTimeLeft)

        let negativeTimeLeft = try await decodeMoney([
            "city_bank": ["amount": 1_000_000, "time_left": -42],
        ])
        XCTAssertEqual(negativeTimeLeft.cityBankAmount, 1_000_000)
        XCTAssertEqual(negativeTimeLeft.cityBankTimeLeft, 0)
    }

    func testPositiveCityBankAmountWithMissingOrInvalidTimeLeftStaysUnconfirmed() async throws {
        let omittedTimeLeft = try await decodeMoney([
            "money_onhand": 500_000,
            "city_bank": ["amount": 2_000_000_000],
        ])
        XCTAssertEqual(omittedTimeLeft.cityBankAmount, 2_000_000_000)
        XCTAssertNil(omittedTimeLeft.cityBankTimeLeft)

        let nullTimeLeft = try await decodeMoney([
            "money_onhand": 500_000,
            "city_bank": ["amount": 2_000_000_000, "time_left": NSNull()],
        ])
        XCTAssertEqual(nullTimeLeft.cityBankAmount, 2_000_000_000)
        XCTAssertNil(nullTimeLeft.cityBankTimeLeft)

        let stringTimeLeft = try await decodeMoney([
            "money_onhand": 500_000,
            "city_bank": ["amount": 2_000_000_000, "time_left": "invalid"],
        ])
        XCTAssertEqual(stringTimeLeft.cityBankAmount, 2_000_000_000)
        XCTAssertNil(stringTimeLeft.cityBankTimeLeft)
    }

    // MARK: - Official Networth Decoding

    private func decodeSnapshot(
        _ json: [String: Any],
        requestedSelections: [String] = ["money", "networth"],
        grantedSelections: [String]? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> UserSnapshotPayload {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData(json)
        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: requestedSelections,
            grantedSelections: grantedSelections
        )
        let payload: UserSnapshotPayload?
        if case .success(let decoded, _) = result {
            payload = decoded
        } else {
            payload = nil
        }
        return try XCTUnwrap(payload, "Expected snapshot payload, got \(result)", file: file, line: line)
    }

    func testDecodesFullOfficialNetworthPayloadAndIgnoresUnknownFields() async throws {
        let payload = try await decodeSnapshot([
            "money_onhand": 12_450_000,
            "networth": [
                "pending": 100_000,
                "wallet": 12_450_000,
                "bank": 2_000_000_000,
                "points": 50_000_000,
                "cayman": 180_000_000,
                "vault": 350_000_000,
                "piggybank": 250_000,
                "items": 215_000_000,
                "displaycase": 32_000_000,
                "bazaar": 112_000_000,
                "itemmarket": 48_500_000,
                "properties": 480_000_000,
                "stockmarket": 1_420_000_000,
                "auctionhouse": 15_000_000,
                "company": 18_500_000,
                "bookie": 5_000_000,
                "enlistedcars": 7_500_000,
                "loan": -50_000_000,
                "unpaidfees": -6_000_000,
                "trade": 1_200_000,
                "total": 4_812_450_000,
                "parsetime": 0.0142,
                "future_unknown_field": 999,
            ] as [String: Any],
        ])

        let networth = try XCTUnwrap(payload.networth)
        XCTAssertEqual(networth.total, 4_812_450_000)
        XCTAssertEqual(networth.pending, 100_000)
        XCTAssertEqual(networth.wallet, 12_450_000)
        XCTAssertEqual(networth.bank, 2_000_000_000)
        XCTAssertEqual(networth.points, 50_000_000)
        XCTAssertEqual(networth.cayman, 180_000_000)
        XCTAssertEqual(networth.vault, 350_000_000)
        XCTAssertEqual(networth.piggybank, 250_000)
        XCTAssertEqual(networth.items, 215_000_000)
        XCTAssertEqual(networth.displaycase, 32_000_000)
        XCTAssertEqual(networth.bazaar, 112_000_000)
        XCTAssertEqual(networth.itemmarket, 48_500_000)
        XCTAssertEqual(networth.properties, 480_000_000)
        XCTAssertEqual(networth.stockmarket, 1_420_000_000)
        XCTAssertEqual(networth.auctionhouse, 15_000_000)
        XCTAssertEqual(networth.company, 18_500_000)
        XCTAssertEqual(networth.bookie, 5_000_000)
        XCTAssertEqual(networth.enlistedcars, 7_500_000)
        XCTAssertEqual(networth.loan, -50_000_000)
        XCTAssertEqual(networth.unpaidfees, -6_000_000)
        XCTAssertEqual(networth.trade, 1_200_000)
    }

    func testNetworthDecodingToleratesMissingAndMalformedFieldsWithoutFailingSnapshot() async throws {
        let partial = try await decodeSnapshot([
            "money_onhand": 500_000,
            "networth": [
                "total": 2_500_000,
                "wallet": 500_000,
                "bazaar": "not-a-number",
                "loan": NSNull(),
            ] as [String: Any],
        ])
        let networth = try XCTUnwrap(partial.networth)
        XCTAssertEqual(networth.total, 2_500_000)
        XCTAssertEqual(networth.wallet, 500_000)
        XCTAssertEqual(networth.bazaar, 0)
        XCTAssertEqual(networth.loan, 0)

        let missingNetworth = try await decodeSnapshot(
            ["money_onhand": 500_000],
            requestedSelections: ["money", "networth"],
            grantedSelections: ["money"]
        )
        XCTAssertNil(missingNetworth.networth)
        XCTAssertEqual(missingNetworth.money.cash, 500_000)

        let nullNetworth = try await decodeSnapshot([
            "money_onhand": 500_000,
            "networth": NSNull(),
        ])
        XCTAssertNil(nullNetworth.networth)

        let missingTotal = try await decodeSnapshot([
            "money_onhand": 500_000,
            "networth": ["wallet": 500_000],
        ])
        XCTAssertNil(missingTotal.networth)
    }

    func testBreakdownBucketsOmitZerosAndPlaceLiabilitiesLastAsNegativeDeductions() {
        let networth = NetworthData(
            total: 1_900_000_000,
            wallet: 0,
            items: 215_000_000,
            bazaar: 112_000_000,
            properties: 480_000_000,
            stockmarket: 1_420_000_000,
            loan: -50_000_000,
            unpaidfees: 6_000_000
        )

        let buckets = networth.breakdownBuckets
        XCTAssertEqual(buckets.map(\.id), ["stockmarket", "properties", "items", "bazaar", "loan", "unpaidfees"])
        XCTAssertEqual(buckets.filter(\.isLiability).map(\.id), ["loan", "unpaidfees"])
        XCTAssertEqual(buckets.first { $0.id == "loan" }?.amount, -50_000_000)
        XCTAssertEqual(buckets.first { $0.id == "unpaidfees" }?.amount, -6_000_000)
    }

    // MARK: - Daily Networth Baseline & TCT Rollover

    func testDailyBaselineDeltaHandlesGainLossZeroAndOverflow() {
        let baseline = DailyNetworthBaseline(
            playerID: 42,
            tctDay: "2026-12-25",
            baselineTotal: 1_000_000_000,
            recordedAt: Date(timeIntervalSince1970: 1_798_156_800)
        )

        let gain = baseline.delta(currentTotal: 1_050_000_000)
        XCTAssertEqual(gain?.amount, 50_000_000)
        XCTAssertEqual(gain?.percent ?? 0, 5.0, accuracy: 0.0001)

        let loss = baseline.delta(currentTotal: 975_000_000)
        XCTAssertEqual(loss?.amount, -25_000_000)
        XCTAssertEqual(loss?.percent ?? 0, -2.5, accuracy: 0.0001)

        let flat = baseline.delta(currentTotal: 1_000_000_000)
        XCTAssertEqual(flat?.amount, 0)
        XCTAssertEqual(flat?.percent, 0)

        let zeroBaseline = DailyNetworthBaseline(
            playerID: 42,
            tctDay: "2026-12-25",
            baselineTotal: 0,
            recordedAt: Date(timeIntervalSince1970: 1_798_156_800)
        )
        let fromZero = zeroBaseline.delta(currentTotal: 500_000)
        XCTAssertEqual(fromZero?.amount, 500_000)
        XCTAssertNil(fromZero?.percent)

        let extreme = DailyNetworthBaseline(
            playerID: 42,
            tctDay: "2026-12-25",
            baselineTotal: Int.min,
            recordedAt: Date(timeIntervalSince1970: 1_798_156_800)
        )
        XCTAssertNil(extreme.delta(currentTotal: Int.max))
    }

    func testNetworthBaselineStoreRollsOverAtTCTMidnightAndIsolatesAccounts() {
        let defaults = UserDefaults.createMockDefaults()

        // 2026-12-25 23:59:59 UTC/TCT and 2026-12-26 00:00:00 UTC/TCT
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let beforeMidnight = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 23, minute: 59, second: 59))!
        let earlierSameDay = cal.date(from: DateComponents(year: 2026, month: 12, day: 25, hour: 12, minute: 0, second: 0))!
        let afterMidnight = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 0, minute: 0, second: 0))!

        XCTAssertEqual(NetworthBaselineStore.tctDayKey(for: earlierSameDay), "2026-12-25")
        XCTAssertEqual(NetworthBaselineStore.tctDayKey(for: beforeMidnight), "2026-12-25")
        XCTAssertEqual(NetworthBaselineStore.tctDayKey(for: afterMidnight), "2026-12-26")

        // First observation on 2026-12-25 sets Player 101's baseline.
        let p1First = NetworthBaselineStore.resolveBaseline(
            playerID: 101,
            currentTotal: 1_000_000_000,
            at: earlierSameDay,
            defaults: defaults
        )
        XCTAssertEqual(p1First.baselineTotal, 1_000_000_000)
        XCTAssertEqual(p1First.tctDay, "2026-12-25")

        // Later poll on the same TCT day keeps the original baseline.
        let p1Later = NetworthBaselineStore.resolveBaseline(
            playerID: 101,
            currentTotal: 1_050_000_000,
            at: beforeMidnight,
            defaults: defaults
        )
        XCTAssertEqual(p1Later.baselineTotal, 1_000_000_000)

        // Player 202 gets an independent baseline on the same TCT day.
        let p2First = NetworthBaselineStore.resolveBaseline(
            playerID: 202,
            currentTotal: 250_000_000,
            at: beforeMidnight,
            defaults: defaults
        )
        XCTAssertEqual(p2First.baselineTotal, 250_000_000)
        XCTAssertEqual(NetworthBaselineStore.loadBaseline(playerID: 101, defaults: defaults)?.baselineTotal, 1_000_000_000)
        XCTAssertEqual(NetworthBaselineStore.loadBaseline(playerID: 202, defaults: defaults)?.baselineTotal, 250_000_000)

        // Crossing 00:00 TCT rolls over Player 101's baseline without disturbing Player 202.
        let p1NextDay = NetworthBaselineStore.resolveBaseline(
            playerID: 101,
            currentTotal: 1_080_000_000,
            at: afterMidnight,
            defaults: defaults
        )
        XCTAssertEqual(p1NextDay.tctDay, "2026-12-26")
        XCTAssertEqual(p1NextDay.baselineTotal, 1_080_000_000)
        XCTAssertEqual(NetworthBaselineStore.loadBaseline(playerID: 202, defaults: defaults)?.tctDay, "2026-12-25")
    }

    @MainActor
    func testAppStateResetsNetworthAndIsolatesDailyBaselineAcrossAccountSwitch() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let day1 = Date(timeIntervalSince1970: 1_798_200_000) // 2026-12-25 UTC
        let clock = MutableTimeSource(day1)
        let appState = AppState(session: MockNetworkSession(), defaults: defaults, time: clock)
        defer { appState.stopPolling() }

        let playerAPayload = try await decodeSnapshot([
            "player_id": 1001,
            "name": "PlayerA",
            "money_onhand": 5_000_000,
            "networth": ["total": 500_000_000, "wallet": 5_000_000, "stockmarket": 495_000_000],
        ])
        appState.publishSnapshot(playerAPayload, receivedAt: day1)
        XCTAssertEqual(appState.player.networthData?.total, 500_000_000)
        XCTAssertEqual(appState.player.dailyNetworthBaseline?.playerID, 1001)
        XCTAssertEqual(appState.player.dailyNetworthBaseline?.baselineTotal, 500_000_000)

        // Second snapshot for Player A shows positive delta against Player A's baseline.
        let playerAUpdated = try await decodeSnapshot([
            "player_id": 1001,
            "name": "PlayerA",
            "money_onhand": 15_000_000,
            "networth": ["total": 510_000_000, "wallet": 15_000_000, "stockmarket": 495_000_000],
        ])
        appState.publishSnapshot(playerAUpdated, receivedAt: day1.addingTimeInterval(60))
        XCTAssertEqual(appState.player.dailyNetworthBaseline?.delta(currentTotal: 510_000_000)?.amount, 10_000_000)

        // Account switch clears in-memory networth and baseline immediately.
        appState.resetAccountScopedState()
        XCTAssertNil(appState.player.networthData)
        XCTAssertNil(appState.player.dailyNetworthBaseline)

        // Player B without networth access falls back cleanly to nil networthData.
        let playerBRestricted = try await decodeSnapshot(
            [
                "player_id": 2002,
                "name": "PlayerB",
                "money_onhand": 2_000_000,
            ],
            requestedSelections: ["basic", "money"],
            grantedSelections: ["basic", "money"]
        )
        appState.publishSnapshot(playerBRestricted, receivedAt: day1.addingTimeInterval(120))
        XCTAssertNil(appState.player.networthData)
        XCTAssertNil(appState.player.dailyNetworthBaseline)

        // Player B with networth gets their own baseline, never Player A's.
        let playerBNetworth = try await decodeSnapshot([
            "player_id": 2002,
            "name": "PlayerB",
            "money_onhand": 2_000_000,
            "networth": ["total": 80_000_000, "wallet": 2_000_000],
        ])
        appState.publishSnapshot(playerBNetworth, receivedAt: day1.addingTimeInterval(180))
        XCTAssertEqual(appState.player.dailyNetworthBaseline?.playerID, 2002)
        XCTAssertEqual(appState.player.dailyNetworthBaseline?.baselineTotal, 80_000_000)
        XCTAssertEqual(appState.player.dailyNetworthBaseline?.delta(currentTotal: 80_000_000)?.amount, 0)
    }

    // MARK: - MoneyView Copy Formatting

    @MainActor
    func testMoneyViewDeltaLineIsConciseWhileDetailPreservesFullBaselineContext() {
        let gain = NetworthDelta(amount: 42_180_000, percent: 0.88)
        XCTAssertEqual(MoneyView.formatDeltaLine(gain), "+$42,180,000 (+0.88%) today (TCT)")
        XCTAssertEqual(
            MoneyView.formatDeltaDetail(gain),
            "+$42,180,000 (+0.88%) since the first reading today (TCT)"
        )

        let loss = NetworthDelta(amount: -5_000_000, percent: -1.25)
        XCTAssertEqual(MoneyView.formatDeltaLine(loss), "-$5,000,000 (-1.25%) today (TCT)")
        XCTAssertEqual(
            MoneyView.formatDeltaDetail(loss),
            "-$5,000,000 (-1.25%) since the first reading today (TCT)"
        )

        let zeroBaseline = NetworthDelta(amount: 500_000, percent: nil)
        XCTAssertEqual(MoneyView.formatDeltaLine(zeroBaseline), "+$500,000 today (TCT)")
        XCTAssertEqual(
            MoneyView.formatDeltaDetail(zeroBaseline),
            "+$500,000 since the first reading today (TCT)"
        )
    }

    @MainActor
    func testMoneyViewBreakdownSummaryUsesCategoryTerminology() {
        XCTAssertEqual(MoneyView.breakdownSummary(count: 1), "1 category")
        XCTAssertEqual(MoneyView.breakdownSummary(count: 6), "6 categories")
    }
}
