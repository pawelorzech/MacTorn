import XCTest
@testable import MacTorn

final class AwardsProgressEvaluatorTests: XCTestCase {

    // MARK: - Wire Decoders

    func testHonorsCatalogDecodesV2ArrayAndV1Dictionary() throws {
        let v2JSON = #"""
        {
          "honors": [
            {"id": 1, "name": "Smooth Criminal", "description": "Commit 5,000 crimes", "type": "Crimes", "circulation": 14000, "rarity": "Common"},
            {"id": 2, "name": "Frequent Flyer", "description": "Travel 50 times", "type": "Travel", "circulation": 18000, "rarity": "Common"}
          ]
        }
        """#
        let v2 = try decode(TornHonorsCatalogResponse.self, from: v2JSON)
        XCTAssertEqual(v2.honors.count, 2)
        XCTAssertEqual(v2.honors[1]?.name, "Smooth Criminal")
        XCTAssertEqual(v2.honors[1]?.category, .crimes)
        XCTAssertEqual(v2.honors[2]?.category, .travel)

        let v1JSON = #"""
        {
          "honors": {
            "10": {"name": "Brawler", "description": "Reach 100k strength", "type": 7, "circulation": 22000}
          }
        }
        """#
        let v1 = try decode(TornHonorsCatalogResponse.self, from: v1JSON)
        XCTAssertEqual(v1.honors[10]?.name, "Brawler")
        XCTAssertEqual(v1.honors[10]?.category, .gym)
    }

    func testMedalsCatalogDecodesV2Array() throws {
        let json = #"""
        {
          "medals": [
            {"id": 5, "name": "Hardcore", "description": "Commit 1,000 crimes", "type": "Crimes", "circulation": 50000}
          ]
        }
        """#
        let response = try decode(TornMedalsCatalogResponse.self, from: json)
        XCTAssertEqual(response.medals[5]?.name, "Hardcore")
        XCTAssertEqual(response.medals[5]?.category, .crimes)
    }

    func testUserAwardsAndMeritsDecodeV2Shapes() throws {
        let honors = try decode(UserHonorsResponse.self, from: #"{"honors":[{"id":1,"timestamp":1700000000},{"id":2,"timestamp":1700000100}]}"#)
        XCTAssertEqual(honors.honors.map(\.id), [1, 2])

        let medals = try decode(UserMedalsResponse.self, from: #"{"medals":[5, 6]}"#)
        XCTAssertEqual(medals.medals.map(\.id), [5, 6])

        let merits = try decode(UserMeritsResponse.self, from: #"{"merits":{"available":4,"used":120,"reset_price":250}}"#)
        XCTAssertEqual(merits.merits.available, 4)
        XCTAssertEqual(merits.merits.used, 120)
        XCTAssertEqual(merits.merits.resetPrice, 250)
    }

    func testPersonalStatsFlattensNestedV2Objects() throws {
        let json = #"""
        {
          "personalstats": {
            "crimes": { "total": 4820 },
            "travel": { "total": 48 },
            "battle_stats": { "strength": 89000 },
            "drugs": { "xanax": 75 }
          }
        }
        """#
        let response = try decode(UserPersonalStatsResponse.self, from: json)
        XCTAssertEqual(response.personalstats.value(for: ["crimes.total"]), 4820)
        XCTAssertEqual(response.personalstats.value(for: ["travel.total"]), 48)
        XCTAssertEqual(response.personalstats.value(for: ["battle_stats.strength"]), 89000)
        XCTAssertEqual(response.personalstats.value(for: ["drugs.xanax"]), 75)
    }

    // MARK: - Progress Evaluation, Sorting & Filtering

    func testEvaluateComputesProgressRemainingRarityAndPinnedOrder() {
        let honors: [Int: TornHonorDefinition] = [
            1: TornHonorDefinition(id: 1, name: "Already Earned", description: "Commit 100 crimes", type: "Crimes", circulation: 100_000),
            2: TornHonorDefinition(id: 2, name: "Smooth Criminal", description: "Commit 5,000 crimes", type: "Crimes", circulation: 14_000),
            3: TornHonorDefinition(id: 3, name: "Frequent Flyer", description: "Travel 50 times", type: "Travel", circulation: 18_000),
            4: TornHonorDefinition(id: 4, name: "Brawler", description: "Reach 100k strength", type: "Gym", circulation: 22_000),
            5: TornHonorDefinition(id: 5, name: "Secret Honor", description: "Mystery requirement", type: "Default", circulation: 500),
        ]
        let medals: [Int: TornMedalDefinition] = [
            10: TornMedalDefinition(id: 10, name: "Earned Medal", description: "Commit 50 crimes", type: "Crimes", circulation: 90_000),
            11: TornMedalDefinition(id: 11, name: "Globetrotter", description: "Travel 100 times", type: "Travel", circulation: 18_000),
        ]
        let stats = UserPersonalStatsSnapshot(counters: [
            "crimes.total": 4820,
            "travel.total": 48,
            "battle_stats.strength": 89_000,
        ])
        let pin1 = AwardID(kind: .honor, numericID: 3)
        let pin2 = AwardID(kind: .honor, numericID: 2)

        let summary = AwardsProgressEvaluator.evaluate(
            honorsCatalog: honors,
            medalsCatalog: medals,
            achievedHonors: [UserAwardRecord(id: 1)],
            achievedMedals: [UserAwardRecord(id: 10)],
            merits: UserMeritsSnapshot(available: 4),
            personalStats: stats,
            pinnedIDs: [pin1, pin2]
        )

        XCTAssertEqual(summary.achievedHonors, 1)
        XCTAssertEqual(summary.totalHonors, 5)
        XCTAssertEqual(summary.achievedMedals, 1)
        XCTAssertEqual(summary.totalMedals, 2)
        XCTAssertEqual(summary.unspentMerits, 4)
        XCTAssertTrue(summary.hasPersonalStats)

        // Achieved awards (1, 10) and secret awards without numeric target (5) are excluded.
        XCTAssertEqual(summary.upcoming.count, 4)
        // Closest to unlock: Smooth Criminal (96.4%), Frequent Flyer (96.0%), Brawler (89.0%), Globetrotter (48.0%)
        XCTAssertEqual(summary.upcoming.map(\.name), ["Smooth Criminal", "Frequent Flyer", "Brawler", "Globetrotter"])
        XCTAssertEqual(summary.upcoming[0].remaining, 180)
        XCTAssertEqual(summary.upcoming[0].percentComplete, 96)
        XCTAssertEqual(summary.upcoming[0].rarityPercent ?? -1, 14.0, accuracy: 0.01)

        // Pinned goals preserve user pin order (pin1 then pin2).
        XCTAssertEqual(summary.pinned.map(\.awardID), [pin1, pin2])

        // Filter by category and exclude pinned items.
        let unpinnedGym = AwardsProgressEvaluator.filter(
            summary.upcoming,
            category: .gym,
            excluding: Set([pin1, pin2]),
            sortOrder: .closest
        )
        XCTAssertEqual(unpinnedGym.map(\.name), ["Brawler"])

        // Sort by rarity puts highest rarity percentage first (Brawler 22% before Globetrotter 20%).
        let byRarity = AwardsProgressEvaluator.filter(
            summary.upcoming,
            category: .all,
            excluding: Set([pin1, pin2]),
            sortOrder: .rarity
        )
        XCTAssertEqual(byRarity.map(\.name), ["Brawler", "Globetrotter"])
    }

    func testExtractTargetSupportsCommasAndShorthandSuffixes() {
        XCTAssertEqual(AwardsProgressEvaluator.extractTarget(from: "Commit 5,000 crimes"), 5_000)
        XCTAssertEqual(AwardsProgressEvaluator.extractTarget(from: "Reach 100k strength"), 100_000)
        XCTAssertEqual(AwardsProgressEvaluator.extractTarget(from: "Achieve $10m networth"), 10_000_000)
        XCTAssertNil(AwardsProgressEvaluator.extractTarget(from: "Complete a hidden secret"))
    }
}
