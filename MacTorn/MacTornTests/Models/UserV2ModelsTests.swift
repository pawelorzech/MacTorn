import XCTest
@testable import MacTorn

/// Models decoded from the combined v2 `/user` call: refills, education, bounties.
/// JSON shapes mirror live API responses captured 2026-07-03.
final class UserV2ModelsTests: XCTestCase {

    // MARK: - Refills

    func testRefills_decodesLiveShape() throws {
        let json: [String: Any] = ["energy": true, "nerve": false, "token": false, "special_count": 0]
        let data = try JSONSerialization.data(withJSONObject: json)
        let refills = try JSONDecoder().decode(Refills.self, from: data)

        XCTAssertTrue(refills.energy)
        XCTAssertFalse(refills.nerve)
        XCTAssertFalse(refills.token)
        XCTAssertEqual(refills.specialCount, 0)
    }

    func testRefills_unclaimed_listsOnlyUnusedRefills() {
        XCTAssertEqual(Refills(energy: true, nerve: false, token: false).unclaimed, ["Nerve", "Token"])
        XCTAssertEqual(Refills(energy: false, nerve: false, token: false).unclaimed, ["Energy", "Nerve", "Token"])
        XCTAssertTrue(Refills(energy: true, nerve: true, token: true).unclaimed.isEmpty,
                      "all claimed → nothing to nudge about")
    }

    // MARK: - Education

    func testEducation_notStudying_whenCurrentNull() throws {
        let json: [String: Any] = ["complete": [1, 2, 3], "current": NSNull()]
        let data = try JSONSerialization.data(withJSONObject: json)
        let edu = try JSONDecoder().decode(EducationStatus.self, from: data)

        XCTAssertEqual(edu.complete, [1, 2, 3])
        XCTAssertNil(edu.current)
    }

    func testEducation_studying_decodesCurrentCourse() throws {
        let until = 1_790_000_000
        let json: [String: Any] = ["complete": [1, 2], "current": ["id": 12, "until": until]]
        let data = try JSONSerialization.data(withJSONObject: json)
        let edu = try JSONDecoder().decode(EducationStatus.self, from: data)

        XCTAssertEqual(edu.complete, [1, 2])
        XCTAssertEqual(edu.current?.id, 12)
        XCTAssertEqual(edu.current?.until, until)
    }

    // MARK: - Bounty

    func testBounty_decodesAnonymousBounty_withNullLister() throws {
        let data = try JSONSerialization.data(withJSONObject: TornAPIFixtures.bountyOnMe(reward: 2_500_000))
        let bounty = try JSONDecoder().decode(Bounty.self, from: data)

        XCTAssertEqual(bounty.targetId, 2362436)
        XCTAssertEqual(bounty.reward, 2_500_000)
        XCTAssertEqual(bounty.isAnonymous, true)
        XCTAssertNil(bounty.listerName, "anonymous bounty → null lister must decode as nil, not crash")
        XCTAssertNil(bounty.listerId)
    }

    func testBounty_id_isStableCompositeKey() throws {
        let data = try JSONSerialization.data(withJSONObject: TornAPIFixtures.bountyOnMe(reward: 999))
        let bounty = try JSONDecoder().decode(Bounty.self, from: data)
        XCTAssertEqual(bounty.id, "2362436-999-0-1790000000")
    }

    // MARK: - Ranked War

    private func decodeRankedWars() throws -> [RankedWar] {
        let arr = TornAPIFixtures.rankedWarsResponse()["rankedwars"] as! [[String: Any]]
        let data = try JSONSerialization.data(withJSONObject: arr)
        return try JSONDecoder().decode([RankedWar].self, from: data)
    }

    func testRankedWar_activeWar_identifiesMyFactionAndOpponent() throws {
        let wars = try decodeRankedWars()
        let active = try XCTUnwrap(wars.first { $0.isActive })

        XCTAssertEqual(active.id, 44751)
        XCTAssertEqual(active.target, 13000)
        XCTAssertNil(active.winner, "an ongoing war has no winner")
        XCTAssertEqual(active.faction(id: 11559)?.score, 9890, "my faction's score")
        XCTAssertEqual(active.opponent(of: 11559)?.id, 37498, "the other faction is the opponent")
    }

    func testRankedWar_finishedWar_isNotActive() throws {
        let wars = try decodeRankedWars()
        let finished = try XCTUnwrap(wars.first { $0.id == 43781 })
        XCTAssertFalse(finished.isActive, "a war with an end timestamp is over")
        XCTAssertEqual(finished.winner, 36457)
    }

    // MARK: - Faction News

    func testFactionNews_plainText_stripsHTMLAndEntities() throws {
        let json: [String: Any] = [
            "id": "x",
            "text": "<a href='/profiles.php?XID=1'>Steven</a> attacked &amp; won",
            "timestamp": 1
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let news = try JSONDecoder().decode(FactionNews.self, from: data)
        XCTAssertEqual(news.plainText, "Steven attacked & won")
    }

    // MARK: - Organized Crime 2.0 Slot Item Requirement

    func testOCSlot_decodesItemRequirement() throws {
        let json: [String: Any] = [
            "id": 910,
            "name": "Blast from the Past",
            "difficulty": 6,
            "status": "Planning",
            "slots": [
                [
                    "position": "Picklock",
                    "checkpoint_pass_rate": 72,
                    "user": ["id": 101, "progress": 68.5, "joined_at": 1_780_000_000],
                    "item_requirement": [
                        "id": 206,
                        "is_reusable": false,
                        "is_available": false,
                    ],
                ],
                [
                    "position": "Driver",
                    "checkpoint_pass_rate": 90,
                    "user": ["id": 202, "progress": 100.0, "joined_at": 1_780_000_010],
                    "item_requirement": [
                        "id": 309,
                        "is_reusable": true,
                        "is_available": true,
                    ],
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let oc = try JSONDecoder().decode(OrganizedCrime2.self, from: data)

        let slot = try XCTUnwrap(oc.mySlot(playerId: 101))
        XCTAssertEqual(slot.position, "Picklock")
        XCTAssertEqual(slot.itemRequirement?.id, 206)
        XCTAssertEqual(slot.itemRequirement?.isReusable, false)
        XCTAssertEqual(slot.itemRequirement?.isAvailable, false)
        XCTAssertEqual(slot.itemRequirement?.usageLabel, "Consumed")

        let missing = try XCTUnwrap(oc.missingItemRequirement(playerId: 101))
        XCTAssertEqual(missing.id, 206)
        XCTAssertNil(oc.missingItemRequirement(playerId: 202), "available item must not be flagged missing")
        XCTAssertEqual(oc.mySlot(playerId: 202)?.itemRequirement?.usageLabel, "Reusable")
        XCTAssertNil(oc.missingItemRequirement(playerId: 999), "unassigned player has no missing item")
    }

    func testOCSlot_degradesCleanlyWhenItemRequirementAbsentNullOrMalformed() throws {
        let json: [String: Any] = [
            "id": 911,
            "name": "Stage Fright",
            "slots": [
                [
                    "position": "Scout",
                    "user": ["id": 1],
                ],
                [
                    "position": "Lookout",
                    "user": ["id": 2],
                    "item_requirement": NSNull(),
                ],
                [
                    "position": "Hacker",
                    "user": ["id": 3],
                    "item_requirement": "unexpected-shape",
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let oc = try JSONDecoder().decode(OrganizedCrime2.self, from: data)

        XCTAssertEqual(oc.slots?.count, 3)
        XCTAssertNil(oc.mySlot(playerId: 1)?.itemRequirement)
        XCTAssertNil(oc.mySlot(playerId: 2)?.itemRequirement)
        XCTAssertNil(oc.mySlot(playerId: 3)?.itemRequirement)
        XCTAssertNil(oc.missingItemRequirement(playerId: 1))
        XCTAssertNil(oc.missingItemRequirement(playerId: 2))
        XCTAssertNil(oc.missingItemRequirement(playerId: 3))
    }

    func testOCItemRequirement_displayLabelFormatsNameAndUsage() {
        let lookup: (Int) -> String = { id in
            id == 206 ? "Lockpick" : "Item #\(id)"
        }
        XCTAssertEqual(
            OCItemRequirement(id: 206, isReusable: false, isAvailable: false).displayLabel(itemName: lookup),
            "Lockpick (Consumed)"
        )
        XCTAssertEqual(
            OCItemRequirement(id: 206, isReusable: true, isAvailable: true).displayLabel(itemName: lookup),
            "Lockpick (Reusable)"
        )
        XCTAssertEqual(
            OCItemRequirement(id: 206, isReusable: nil, isAvailable: false).displayLabel(itemName: lookup),
            "Lockpick"
        )
        XCTAssertEqual(
            OCItemRequirement(id: nil, isReusable: false, isAvailable: false).displayLabel(itemName: lookup),
            "Required item (Consumed)"
        )
        XCTAssertEqual(
            OCItemRequirement(id: 0, isReusable: nil, isAvailable: false).displayLabel(itemName: lookup),
            "Required item"
        )
    }

    func testUserMissions_decodesV2PayloadAndEvaluatesContractsLimitsAndRewards() throws {
        let now = 1_780_000_000
        let json: [String: Any] = [
            "missions": [
                "credits": 145,
                "givers": [
                    [
                        "id": 1,
                        "name": "Duke",
                        "contracts": [
                            [
                                "title": "Undercover",
                                "difficulty": "Moderate",
                                "status": "Accepted",
                                "created_at": now - 7_200,
                                "started_at": now - 3_600,
                                "expires_at": now + 18_000,
                                "completed_at": NSNull(),
                            ],
                            [
                                "title": "Shakedown",
                                "difficulty": "Easy",
                                "status": "Available",
                                "created_at": now - 3_600,
                                "expires_at": NSNull(),
                            ],
                            [
                                "title": "Hired Muscle",
                                "difficulty": "Hard",
                                "status": "Available",
                                "created_at": now - 1_800,
                                "expires_at": NSNull(),
                            ],
                            [
                                "title": "Old Job",
                                "difficulty": "Easy",
                                "status": "Complete",
                                "completed_at": now - 86_400,
                            ],
                        ],
                    ],
                    [
                        "id": 2,
                        "name": "George",
                        "contracts": [
                            [
                                "title": "Later Contract",
                                "status": "Accepted",
                                "expires_at": now + 90_000,
                            ],
                        ],
                    ],
                ],
                "rewards": [
                    [
                        "type": "Item",
                        "details": [
                            "id": 367,
                            "name": "Book : Ugly Energy",
                            "amount": 1,
                        ],
                        "cost": 1_200,
                        "expires_at": now + 14_400,
                    ],
                    [
                        "type": "Ammo",
                        "details": [
                            "id": 999,
                            "name": "Far Future Reward",
                            "amount": 50,
                        ],
                        "cost": 250,
                        "expires_at": now + 172_800,
                    ],
                ],
            ],
        ]
        let data = try JSONSerialization.data(withJSONObject: json)
        let missions = try XCTUnwrap(UserSnapshotService.decodeMissions(data, json))

        XCTAssertEqual(missions.credits, 145)
        XCTAssertEqual(missions.givers.count, 2)
        XCTAssertEqual(missions.giversAtContractLimit.map(\.name), ["Duke"])
        XCTAssertEqual(missions.givers[0].openContracts.count, 3)
        XCTAssertFalse(missions.givers[1].isAtContractLimit)

        let soonest = try XCTUnwrap(missions.soonestAcceptedContract(at: now))
        XCTAssertEqual(soonest.giver.name, "Duke")
        XCTAssertEqual(soonest.contract.title, "Undercover")
        XCTAssertEqual(soonest.expiresAt, now + 18_000)

        let expiring = missions.expiringRewards(at: now)
        XCTAssertEqual(expiring.count, 1)
        XCTAssertEqual(expiring[0].reward.displayName, "Book : Ugly Energy")
        XCTAssertEqual(expiring[0].reward.dedupID, "item.367")
        XCTAssertTrue(missions.isReadyForAction(at: now))
        XCTAssertNil(missions.expiredEpoch(at: now))

        // Once the reward expiry passes, expiredEpoch becomes non-nil.
        XCTAssertEqual(missions.expiredEpoch(at: now + 14_400), "\(now + 14_400)")
    }

    func testUserMissions_decodeReturnsNilWhenEnvelopeMissing() throws {
        let json: [String: Any] = ["credits": 10]
        let data = try JSONSerialization.data(withJSONObject: json)
        XCTAssertNil(UserSnapshotService.decodeMissions(data, json))
    }

    func testUserMissions_readyReasonsEvaluatesContractLimitsExpiringRewardsAndCombinedState() {
        let now = 1_780_000_000

        let idleMissions = UserMissions(
            credits: 50,
            givers: [
                MissionGiver(id: 1, name: "Duke", contracts: [
                    MissionContract(title: "One", status: "Accepted", expiresAt: now + 3_600),
                    MissionContract(title: "Two", status: "Available"),
                    MissionContract(title: "Done", status: "Complete"),
                ]),
            ],
            rewards: [
                MissionReward(
                    type: "Item",
                    details: MissionRewardDetails(id: 10, name: "Far Reward"),
                    expiresAt: now + UserMissions.rewardExpiryWindowSeconds + 1
                ),
                MissionReward(
                    type: "Item",
                    details: MissionRewardDetails(id: 11, name: "Already Expired"),
                    expiresAt: now
                ),
                MissionReward(type: "Item", details: MissionRewardDetails(id: 12, name: "No Expiry")),
            ]
        )
        let idleReasons = idleMissions.readyReasons(at: now)
        XCTAssertTrue(idleReasons.isEmpty)
        XCTAssertFalse(idleMissions.isReadyForAction(at: now))

        let fullGiver = MissionGiver(id: 1, name: "Duke", contracts: [
            MissionContract(title: "One", status: "Accepted", expiresAt: now + 3_600),
            MissionContract(title: "Two", status: "Available"),
            MissionContract(title: "Three", status: "Available"),
        ])
        let giverOnly = UserMissions(givers: [fullGiver])
        let giverReasons = giverOnly.readyReasons(at: now)
        XCTAssertEqual(giverReasons.giversAtContractLimit.map(\.name), ["Duke"])
        XCTAssertTrue(giverReasons.expiringRewards.isEmpty)
        XCTAssertTrue(giverOnly.isReadyForAction(at: now))

        let boundaryReward = MissionReward(
            type: "Item",
            details: MissionRewardDetails(id: 20, name: "Boundary Reward"),
            expiresAt: now + UserMissions.rewardExpiryWindowSeconds
        )
        let soonerReward = MissionReward(
            type: "Item",
            details: MissionRewardDetails(id: 21, name: "Book : Ugly Energy"),
            expiresAt: now + 7_200
        )
        let combined = UserMissions(
            givers: [fullGiver],
            rewards: [boundaryReward, soonerReward]
        )
        let combinedReasons = combined.readyReasons(at: now)
        XCTAssertFalse(combinedReasons.isEmpty)
        XCTAssertEqual(combinedReasons.giversAtContractLimit.map(\.name), ["Duke"])
        XCTAssertEqual(
            combinedReasons.expiringRewards.map(\.reward.displayName),
            ["Book : Ugly Energy", "Boundary Reward"]
        )
        XCTAssertEqual(
            combinedReasons.expiringRewards.map(\.expiresAt),
            [now + 7_200, now + UserMissions.rewardExpiryWindowSeconds]
        )
        XCTAssertTrue(combined.isReadyForAction(at: now))
    }
}
