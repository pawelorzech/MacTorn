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
}
