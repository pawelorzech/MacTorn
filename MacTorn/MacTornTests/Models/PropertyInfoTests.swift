import XCTest
@testable import MacTorn

final class PropertyInfoTests: XCTestCase {
    private func decodeFirstProperty(
        _ json: [String: Any],
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws -> PropertyInfo {
        let service = UserSnapshotService(session: MockNetworkSession())
        let data = try TornAPIFixtures.toData(["properties": ["1": json]])
        let result = await service.parseSnapshot(
            data: data,
            requestedSelections: ["properties"],
            grantedSelections: nil
        )
        let payload: UserSnapshotPayload?
        if case .success(let decoded, _) = result {
            payload = decoded
        } else {
            payload = nil
        }
        let unwrapped = try XCTUnwrap(payload, "Expected snapshot payload, got \(result)", file: file, line: line)
        return try XCTUnwrap(unwrapped.properties?.first, file: file, line: line)
    }

    // Real Torn API shape for user/?selections=properties (verified 2026-04-18 against
    // bombel's Private Island). `status` indicates residency, `cost`/`marketprice` are
    // unconditional, `rented` is null OR an object with days_left when rented OUT to
    // another player. We deliberately ignore `upkeep`/`staff_cost` because they're
    // per-day rates only paid when residing — too easy to mistake for current debt.
    func testPropertyInfo_decodesStatusCostMarketpriceHappy() async throws {
        let json: [String: Any] = [
            "property_id": 5678137,
            "property": "Private Island",
            "status": "Owned by them",
            "cost": 500_000_000,
            "marketprice": 1_057_788_000,
            "happy": 4525,
            "upkeep": 100_000,        // present in API; we deliberately don't surface it
            "staff_cost": 252_500,
            "rented": NSNull()
        ]

        let property = try await decodeFirstProperty(json)

        XCTAssertEqual(property.id, 5678137)
        XCTAssertEqual(property.propertyType, "Private Island")
        XCTAssertEqual(property.status, "Owned by them")
        XCTAssertEqual(property.cost, 500_000_000)
        XCTAssertEqual(property.marketprice, 1_057_788_000)
        XCTAssertEqual(property.happy, 4525)
        XCTAssertFalse(property.rented)
        XCTAssertNil(property.rentDaysLeft)
    }

    func testPropertyInfo_decodesRentedObjectWithDaysLeft() async throws {
        let json: [String: Any] = [
            "property_id": 67890,
            "property": "Mansion",
            "cost": 50_000_000,
            "marketprice": 75_000_000,
            "upkeep": 500_000,
            "rented": [
                "user_id": 999,
                "days_left": 14,
                "cost_per_day": 1_000_000
            ]
        ]

        let property = try await decodeFirstProperty(json)

        XCTAssertTrue(property.rented)
        XCTAssertEqual(property.rentDaysLeft, 14)
    }

    func testPropertyInfo_missingFieldsDefaultToZero() async throws {
        let json: [String: Any] = [
            "property_id": 1,
            "property": "House"
        ]

        let property = try await decodeFirstProperty(json)

        XCTAssertEqual(property.cost, 0)
        XCTAssertEqual(property.marketprice, 0)
        XCTAssertEqual(property.happy, 0)
        XCTAssertEqual(property.status, "")
        XCTAssertFalse(property.rented)
    }

    func testPropertyInfo_leaseRoleClassificationDistinguishesOwnAndTenantLeases() {
        let ownRented = PropertyInfo(
            id: 1,
            propertyType: "Private Island",
            status: "Rented from Landlord",
            rented: true,
            rentDaysLeft: 3
        )
        XCTAssertEqual(ownRented.leaseRole, .rentedByPlayer)

        let ownRentedCaseInsensitive = PropertyInfo(
            id: 2,
            propertyType: "Private Island",
            status: "  rented from Someone  ",
            rented: false,
            rentDaysLeft: 2
        )
        XCTAssertEqual(ownRentedCaseInsensitive.leaseRole, .rentedByPlayer)

        let tenantByStatus = PropertyInfo(
            id: 3,
            propertyType: "Mansion",
            status: "Owned by you and rented to Tenant",
            rented: true,
            rentDaysLeft: 2
        )
        XCTAssertEqual(tenantByStatus.leaseRole, .rentedToTenant)

        let tenantByRentedFlag = PropertyInfo(
            id: 4,
            propertyType: "Palace",
            status: "",
            rented: true,
            rentDaysLeft: 1
        )
        XCTAssertEqual(tenantByRentedFlag.leaseRole, .rentedToTenant)

        let ownedNoLease = PropertyInfo(
            id: 5,
            propertyType: "Private Island",
            status: "Owned by them",
            rented: false,
            rentDaysLeft: nil
        )
        XCTAssertEqual(ownedNoLease.leaseRole, .none)

        let defaultProperty = PropertyInfo(id: 6, propertyType: "   ")
        XCTAssertEqual(defaultProperty.leaseRole, .none)
        XCTAssertEqual(defaultProperty.displayPropertyType, "Property")
    }

    func testPropertyInfo_isEligibleForRentAlertRespectsThresholdAndTenantToggle() {
        let ownUrgent = PropertyInfo(
            id: 10,
            propertyType: "Private Island",
            status: "Rented from Alice",
            rented: true,
            rentDaysLeft: 3
        )
        XCTAssertTrue(ownUrgent.isEligibleForRentAlert(leadDays: 3, includeTenants: false))
        XCTAssertFalse(ownUrgent.isEligibleForRentAlert(leadDays: 1, includeTenants: false))
        XCTAssertTrue(ownUrgent.isEligibleForRentAlert(leadDays: 7, includeTenants: false))

        let ownZeroDays = PropertyInfo(
            id: 11,
            propertyType: "Private Island",
            status: "Rented from Alice",
            rented: true,
            rentDaysLeft: 0
        )
        XCTAssertFalse(ownZeroDays.isEligibleForRentAlert(leadDays: 7, includeTenants: true))

        let tenantUrgent = PropertyInfo(
            id: 12,
            propertyType: "Mansion",
            status: "Owned by you and rented to Bob",
            rented: true,
            rentDaysLeft: 2
        )
        XCTAssertFalse(tenantUrgent.isEligibleForRentAlert(leadDays: 3, includeTenants: false))
        XCTAssertTrue(tenantUrgent.isEligibleForRentAlert(leadDays: 3, includeTenants: true))

        let noLeaseWithDays = PropertyInfo(
            id: 13,
            propertyType: "Villa",
            status: "Owned by them",
            rented: false,
            rentDaysLeft: 1
        )
        XCTAssertFalse(noLeaseWithDays.isEligibleForRentAlert(leadDays: 3, includeTenants: true))
    }
}
