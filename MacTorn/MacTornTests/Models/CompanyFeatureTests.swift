import SwiftUI
import XCTest
@testable import MacTorn

final class CompanyFeatureTests: XCTestCase {

    // MARK: - Key Info & Endpoint Gating

    private func makeKeyInfo(
        companyAccess: Bool,
        companyID: Int?,
        omitCompanyAccessField: Bool = false
    ) throws -> TornKeyInfo {
        var access: [String: Any] = [
            "level": 3,
            "type": "Limited Access",
            "faction": true,
            "log": ["custom_permissions": false, "available": []],
        ]
        if !omitCompanyAccessField {
            access["company"] = companyAccess
        }
        let payload: [String: Any] = [
            "info": [
                "access": access,
                "user": [
                    "id": 42,
                    "faction_id": 100,
                    "company_id": companyID.map { $0 as Any } ?? NSNull(),
                ],
                "selections": [
                    "user": ["basic", "bars", "cooldowns", "travel", "profile", "money", "battlestats", "properties", "stocks"],
                    "faction": ["basic", "chain"],
                    "market": ["itemmarket"],
                    "property": [],
                    "torn": ["stocks"],
                    "racing": [],
                    "forum": [],
                    "key": ["info"],
                    "company": ["profile", "employees", "stock"],
                ],
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        return try JSONDecoder().decode(TornKeyInfo.Response.self, from: data).info
    }

    func testKeyInfoDecodesCompanyAccessAndCompanyId() throws {
        let directorKey = try makeKeyInfo(companyAccess: true, companyID: 98765)
        XCTAssertTrue(directorKey.access.company)
        XCTAssertEqual(directorKey.user.companyId, 98765)

        let result = KeyValidator.validate(directorKey)
        XCTAssertTrue(result.inCompany)
        XCTAssertTrue(result.hasCompanyAccess)

        for id in ["company.profile", "company.employees", "company.stock", "user.jobpoints", "user.workstats"] {
            let entry = try XCTUnwrap(result.availability.first { $0.endpointID == id })
            XCTAssertTrue(entry.available, "Expected \(id) to be available for director key")
        }
    }

    func testKeyInfoDefaultsCompanyAccessToFalseWhenOmitted() throws {
        let info = try makeKeyInfo(companyAccess: false, companyID: 98765, omitCompanyAccessField: true)
        XCTAssertFalse(info.access.company)
        XCTAssertEqual(info.user.companyId, 98765)

        let result = KeyValidator.validate(info)
        XCTAssertTrue(result.inCompany)
        XCTAssertFalse(result.hasCompanyAccess)
    }

    @MainActor
    func testEndpointGateDeniesCompanyEndpointsWithoutCompanyAPIAccessOrMembership() throws {
        let employeeKey = try makeKeyInfo(companyAccess: false, companyID: 98765)
        let gate = TornEndpointGate()
        let coordinator = PollingCoordinator()

        XCTAssertEqual(
            gate.denial(for: "company.profile", keyInfo: employeeKey, coordinator: coordinator),
            .companyAPIAccessDisabled
        )
        XCTAssertNil(gate.denial(for: "user.jobpoints", keyInfo: employeeKey, coordinator: coordinator))

        let unemployedKey = try makeKeyInfo(companyAccess: true, companyID: nil)
        XCTAssertEqual(
            gate.denial(for: "company.profile", keyInfo: unemployedKey, coordinator: coordinator),
            .notInCompany
        )

        XCTAssertFalse(TornEndpointDenial.companyAPIAccessDisabled.label.isEmpty)
        XCTAssertFalse(TornEndpointDenial.companyAPIAccessDisabled.userExplanation.isEmpty)
        XCTAssertFalse(TornEndpointDenial.notInCompany.label.isEmpty)
        XCTAssertFalse(TornEndpointDenial.notInCompany.userExplanation.isEmpty)
    }

    func testAllNewCompanyEndpointsAreOptInWithAtLeast300SecondInterval() throws {
        let ids = ["user.jobpoints", "user.workstats", "company.profile", "company.employees", "company.stock"]
        for id in ids {
            let endpoint = try XCTUnwrap(TornEndpointRegistry.endpoint(id: id))
            XCTAssertGreaterThanOrEqual(endpoint.minimumInterval ?? 0, 300, "\(id) must have minimumInterval >= 300")
            XCTAssertFalse(endpoint.critical)
        }
    }

    // MARK: - UserJob Decoding

    func testUserJobDecodesPlayerCompanyAndCityJobAndUnemployed() throws {
        let directorJSON = """
        {
          "job": "Director",
          "position": "Director",
          "company_id": 98765,
          "company_name": "Apex &amp; Co",
          "company_type": 35,
          "rating": 10
        }
        """
        let director = try JSONDecoder().decode(UserJob.self, from: Data(directorJSON.utf8))
        XCTAssertTrue(director.isEmployed)
        XCTAssertTrue(director.isInPlayerCompany)
        XCTAssertTrue(director.isDirector)
        XCTAssertEqual(director.displayCompanyName, "Apex & Co")
        XCTAssertEqual(director.displayPosition, "Director")
        XCTAssertEqual(director.resolvedCompanyTypeName, "Software Corporation")
        XCTAssertEqual(director.rating, 10)

        let cityJSON = """
        {
          "job": "Medical",
          "position": "Brain Surgeon",
          "company_id": 0,
          "company_name": "None",
          "company_type": 0
        }
        """
        let city = try JSONDecoder().decode(UserJob.self, from: Data(cityJSON.utf8))
        XCTAssertTrue(city.isEmployed)
        XCTAssertFalse(city.isInPlayerCompany)
        XCTAssertFalse(city.isDirector)
        XCTAssertNil(city.displayCompanyName)
        XCTAssertEqual(city.displayPosition, "Brain Surgeon")

        let unemployedJSON = """
        {
          "job": "None",
          "position": "None",
          "company_id": 0,
          "company_name": "None"
        }
        """
        let unemployed = try JSONDecoder().decode(UserJob.self, from: Data(unemployedJSON.utf8))
        XCTAssertFalse(unemployed.isEmployed)
        XCTAssertFalse(unemployed.isInPlayerCompany)
        XCTAssertFalse(unemployed.isDirector)
        XCTAssertNil(unemployed.displayCompanyName)
        XCTAssertNil(unemployed.displayPosition)
    }

    func testFastPollDecodesJobLenientlyOnTypeMismatch() throws {
        let malformedJobJSON = """
        {
          "name": "Tester",
          "player_id": 42,
          "job": ["unexpected"],
          "server_time": 1770000000
        }
        """
        let snapshotWithArrayJob = try JSONDecoder().decode(TornResponse.self, from: Data(malformedJobJSON.utf8))
        XCTAssertEqual(snapshotWithArrayJob.name, "Tester")
        XCTAssertEqual(snapshotWithArrayJob.playerId, 42)
        XCTAssertNil(snapshotWithArrayJob.job)

        let mismatchedFieldJSON = """
        {
          "name": "Tester",
          "player_id": 42,
          "job": {
            "job": "Employee",
            "position": "Developer",
            "company_id": "98765",
            "company_name": "Apex",
            "company_type": "35",
            "rating": "invalid"
          },
          "server_time": 1770000000
        }
        """
        let snapshotWithMismatchedFields = try JSONDecoder().decode(TornResponse.self, from: Data(mismatchedFieldJSON.utf8))
        XCTAssertEqual(snapshotWithMismatchedFields.job?.companyId, 98765)
        XCTAssertEqual(snapshotWithMismatchedFields.job?.companyType, 35)
        XCTAssertEqual(snapshotWithMismatchedFields.job?.resolvedCompanyTypeName, "Software Corporation")
        XCTAssertNil(snapshotWithMismatchedFields.job?.rating)
    }

    // MARK: - Company Models & Reset Schedule

    func testJobPointsAndWorkStatsDecoding() throws {
        let v2JP = """
        {
          "jobpoints": {
            "jobs": {
              "army": 14,
              "casino": 0,
              "education": 0,
              "grocer": 0,
              "law": 0,
              "medical": 0
            },
            "companies": [
              { "company": { "id": 35, "name": "Software Corporation" }, "points": 142 }
            ]
          }
        }
        """
        let decodedV2 = try JSONDecoder().decode(JobPointsResponse.self, from: Data(v2JP.utf8)).jobpoints
        XCTAssertEqual(decodedV2.jobs["army"], 14)
        XCTAssertEqual(decodedV2.points(forCompanyType: 35), 142)
        XCTAssertEqual(decodedV2.points(forCompanyType: nil, companyTypeName: "software corporation"), 142)

        let statsJSON = """
        {
          "workstats": {
            "manual_labor": 45210,
            "intelligence": 1250000,
            "endurance": 850,
            "total": 1296060
          }
        }
        """
        let stats = try JSONDecoder().decode(WorkStatsResponse.self, from: Data(statsJSON.utf8)).workstats
        XCTAssertEqual(stats.total, 1_296_060)
        XCTAssertEqual(UserWorkStats.formatCompact(stats.manualLabor), "45.2k")
        XCTAssertEqual(UserWorkStats.formatCompact(stats.intelligence), "1.2M")
        XCTAssertEqual(UserWorkStats.formatCompact(stats.endurance), "850")
    }

    func testJobPointsDecodesOmittedAndNullCompaniesAsEmptyArray() throws {
        let omittedCompaniesJSON = """
        {
          "jobpoints": {
            "jobs": {
              "army": 7
            }
          }
        }
        """
        let decodedOmitted = try JSONDecoder().decode(
            JobPointsResponse.self,
            from: Data(omittedCompaniesJSON.utf8)
        ).jobpoints
        XCTAssertEqual(decodedOmitted.jobs["army"], 7)
        XCTAssertTrue(decodedOmitted.companies.isEmpty)

        let nullCompaniesJSON = """
        {
          "jobpoints": {
            "jobs": {
              "medical": 3
            },
            "companies": null
          }
        }
        """
        let decodedNull = try JSONDecoder().decode(
            JobPointsResponse.self,
            from: Data(nullCompaniesJSON.utf8)
        ).jobpoints
        XCTAssertEqual(decodedNull.jobs["medical"], 3)
        XCTAssertTrue(decodedNull.companies.isEmpty)
    }

    func testCompanyProfileEmployeesAndStockDecoding() throws {
        let profileJSON = """
        {
          "profile": {
            "id": 98765,
            "name": "Apex Logistics",
            "created_at": 1700000000,
            "days_old": 500,
            "image": null,
            "type": { "id": 40, "name": "Logistics Management" },
            "rating": 9,
            "director": {
              "id": 42,
              "name": "Boss",
              "status": {
                "description": "Okay",
                "details": null,
                "state": "Okay",
                "until": null,
                "color": "green"
              },
              "last_action": {
                "status": "Online",
                "timestamp": 1770000000,
                "relative": "1 minute ago"
              }
            },
            "employees": { "hired": 8, "capacity": 10 },
            "income": { "daily": 3200000, "weekly": 22400000 },
            "customers": { "daily": 210, "weekly": 1470 },
            "applications_allowed": true
          }
        }
        """
        let profile = try JSONDecoder().decode(CompanyProfileResponse.self, from: Data(profileJSON.utf8)).company
        XCTAssertEqual(profile.id, 98765)
        XCTAssertEqual(profile.directorId, 42)
        XCTAssertEqual(profile.companyType, 40)
        XCTAssertEqual(profile.companyTypeName, "Logistics Management")
        XCTAssertEqual(profile.employeesHired, 8)
        XCTAssertEqual(profile.employeesCapacity, 10)
        XCTAssertEqual(profile.dailyIncome, 3_200_000)
        XCTAssertEqual(profile.weeklyIncome, 22_400_000)
        XCTAssertEqual(profile.dailyCustomers, 210)
        XCTAssertEqual(profile.weeklyCustomers, 1_470)

        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let threeDaysAgo = Int(now.timeIntervalSince1970) - 3 * 86_400 - 3_600
        let employeesJSON = """
        {
          "employees": [
            {
              "id": 501,
              "name": "GhostRider",
              "position": { "id": 12, "name": "Driver" },
              "days_in_company": 40,
              "status": {
                "description": "Okay",
                "details": null,
                "state": "Okay",
                "until": null,
                "color": "green"
              },
              "last_action": {
                "status": "Offline",
                "timestamp": \(threeDaysAgo),
                "relative": "3 days ago"
              },
              "stats": { "manual_labor": 50000, "intelligence": 40000, "endurance": 60000 },
              "effectiveness": {
                "working_stats": 95,
                "settled_in": 10,
                "book": 0,
                "merits": 5,
                "director_education": 5,
                "management": 0,
                "wrong_gender": 0,
                "addiction": -9,
                "inactivity": -15,
                "total": 90
              },
              "joined_at": 1766000000,
              "wage": 150000,
              "value": 0
            }
          ]
        }
        """
        let employees = try JSONDecoder().decode(CompanyEmployeesResponse.self, from: Data(employeesJSON.utf8)).employees
        XCTAssertEqual(employees.count, 1)
        XCTAssertEqual(employees[0].id, 501)
        XCTAssertEqual(employees[0].position, "Driver")
        XCTAssertEqual(employees[0].addictionMagnitude, 9)
        XCTAssertEqual(employees[0].inactiveDays(at: now), 3)

        let stockJSON = """
        {
          "stock": [
            {
              "id": 1,
              "name": "Fuel",
              "cost": 100,
              "rrp": 250,
              "price": 250,
              "in_stock": 120,
              "on_order": 50,
              "sold_amount": 100,
              "sold_worth": 25000
            }
          ]
        }
        """
        let stock = try JSONDecoder().decode(CompanyStockResponse.self, from: Data(stockJSON.utf8)).stock
        XCTAssertEqual(stock.count, 1)
        XCTAssertEqual(stock[0].name, "Fuel")
        XCTAssertEqual(stock[0].daysRemaining ?? -1, 1.2, accuracy: 0.01)
        XCTAssertEqual(stock[0].healthPercentage, 30)
        XCTAssertTrue(stock[0].isLow(minimumDays: 2))
        XCTAssertFalse(stock[0].isLow(minimumDays: 1))
    }

    func testCompanyDecodersSurfaceMalformedPayloadsAsErrors() {
        let legacyProfileJSON = #"{"company":{"ID":98765,"name":"Apex"}}"#
        XCTAssertThrowsError(
            try JSONDecoder().decode(CompanyProfileResponse.self, from: Data(legacyProfileJSON.utf8))
        )

        let stringPositionEmployeeJSON = """
        {
          "employees": [
            {
              "id": 501,
              "name": "GhostRider",
              "position": "Driver",
              "days_in_company": 40,
              "last_action": { "status": "Offline", "timestamp": 1770000000, "relative": "1m ago" }
            }
          ]
        }
        """
        XCTAssertThrowsError(
            try JSONDecoder().decode(CompanyEmployeesResponse.self, from: Data(stringPositionEmployeeJSON.utf8))
        )

        let malformedStockJSON = #"{"company_stock":{"Fuel":{"in_stock":10}}}"#
        XCTAssertThrowsError(
            try JSONDecoder().decode(CompanyStockResponse.self, from: Data(malformedStockJSON.utf8))
        )
    }

    func testCompanyResetScheduleCountdownAndCycleKey() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let beforeReset = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 30, second: 0))!
        XCTAssertEqual(CompanyResetSchedule.secondsUntilReset(at: beforeReset), 5_400)
        XCTAssertEqual(CompanyResetSchedule.formattedCountdown(at: beforeReset), "01:30:00")
        XCTAssertTrue(CompanyResetSchedule.isWithinPreResetWindow(at: beforeReset, leadMinutes: 120))
        XCTAssertFalse(CompanyResetSchedule.isWithinPreResetWindow(at: beforeReset, leadMinutes: 60))
        XCTAssertEqual(CompanyResetSchedule.cycleKey(for: beforeReset), "2026-06-10T18:00Z")

        let afterReset = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 18, minute: 5, second: 0))!
        XCTAssertEqual(CompanyResetSchedule.cycleKey(for: afterReset), "2026-06-11T18:00Z")
        XCTAssertFalse(CompanyResetSchedule.isWithinPreResetWindow(at: afterReset, leadMinutes: 180))
    }

    func testCompanyResetScheduleRemainingSecondsHelpers() {
        XCTAssertEqual(CompanyResetSchedule.formattedCountdown(remainingSeconds: -10), "00:00:00")
        XCTAssertEqual(CompanyResetSchedule.formattedCountdown(remainingSeconds: 0), "00:00:00")
        XCTAssertEqual(CompanyResetSchedule.formattedCountdown(remainingSeconds: 59), "00:00:59")
        XCTAssertEqual(CompanyResetSchedule.formattedCountdown(remainingSeconds: 5_400), "01:30:00")
        XCTAssertEqual(CompanyResetSchedule.formattedCountdown(remainingSeconds: 86_400), "24:00:00")

        XCTAssertFalse(CompanyResetSchedule.isWithinPreResetWindow(remainingSeconds: -5, leadMinutes: 60))
        XCTAssertFalse(CompanyResetSchedule.isWithinPreResetWindow(remainingSeconds: 0, leadMinutes: 60))
        XCTAssertTrue(CompanyResetSchedule.isWithinPreResetWindow(remainingSeconds: 1, leadMinutes: 60))
        XCTAssertTrue(CompanyResetSchedule.isWithinPreResetWindow(remainingSeconds: 3_600, leadMinutes: 60))
        XCTAssertFalse(CompanyResetSchedule.isWithinPreResetWindow(remainingSeconds: 3_601, leadMinutes: 60))

        // Non-positive leadMinutes clamps to 1 minute (60s).
        XCTAssertTrue(CompanyResetSchedule.isWithinPreResetWindow(remainingSeconds: 60, leadMinutes: 0))
        XCTAssertFalse(CompanyResetSchedule.isWithinPreResetWindow(remainingSeconds: 61, leadMinutes: 0))
    }

    func testCompanyResetScheduleRolloverAt1800TCT() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let sameDayReset = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 18, minute: 0, second: 0))!
        let nextDayReset = calendar.date(from: DateComponents(year: 2026, month: 6, day: 11, hour: 18, minute: 0, second: 0))!
        let oneSecondBefore = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 17, minute: 59, second: 59))!
        let oneSecondAfter = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 18, minute: 0, second: 1))!

        XCTAssertEqual(CompanyResetSchedule.nextResetDate(after: oneSecondBefore), sameDayReset)
        XCTAssertEqual(CompanyResetSchedule.secondsUntilReset(at: oneSecondBefore), 1)
        XCTAssertTrue(CompanyResetSchedule.isWithinPreResetWindow(at: oneSecondBefore, leadMinutes: 15))
        XCTAssertEqual(CompanyResetSchedule.cycleKey(for: oneSecondBefore), "2026-06-10T18:00Z")

        // At exact 18:00:00 TCT, nextResetDate advances strictly to the following day.
        XCTAssertEqual(CompanyResetSchedule.nextResetDate(after: sameDayReset), nextDayReset)
        XCTAssertEqual(CompanyResetSchedule.secondsUntilReset(at: sameDayReset), 86_400)
        XCTAssertFalse(CompanyResetSchedule.isWithinPreResetWindow(at: sameDayReset, leadMinutes: 180))
        XCTAssertEqual(CompanyResetSchedule.cycleKey(for: sameDayReset), "2026-06-11T18:00Z")

        XCTAssertEqual(CompanyResetSchedule.nextResetDate(after: oneSecondAfter), nextDayReset)
        XCTAssertEqual(CompanyResetSchedule.secondsUntilReset(at: oneSecondAfter), 86_399)
        XCTAssertEqual(CompanyResetSchedule.cycleKey(for: oneSecondAfter), "2026-06-11T18:00Z")
    }

    func testCompanyResetPerMinuteCountdownScheduleEmits1440TicksPerCycle() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        let clock = ServerClock.synchronized
        let exactReset = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 18, minute: 0, second: 0))!
        let oneSecondAfterReset = exactReset.addingTimeInterval(1)
        let nextReset = CompanyResetSchedule.nextResetDate(after: exactReset)
        let targetTimestamp = Int(nextReset.timeIntervalSince1970)

        // Starting 1s into the cycle (86,399s remaining): 1,440 future ticks (1,441 entries including anchor)
        // vs 86,399 future ticks for a 1 Hz schedule.
        let cycleSchedule = CountdownSchedule(
            targetTimestamp: targetTimestamp,
            serverClock: clock,
            precision: .perMinute
        )
        let entries = Array(cycleSchedule.entries(from: oneSecondAfterReset, mode: .normal))
        XCTAssertEqual(entries.count - 1, 1_440)
        XCTAssertEqual(entries.first, oneSecondAfterReset)
        XCTAssertEqual(entries.last, nextReset)
        XCTAssertEqual(targetTimestamp - clock.serverUnix(entries[entries.count - 2]), 59)
        XCTAssertEqual(targetTimestamp - clock.serverUnix(entries.last!), 0)

        // Starting at exact 18:00:00 TCT rollover (86,400s remaining): 1 tick at +1s (1d 0h -> 23h 59m)
        // plus 1,440 minute/expiry ticks = 1,441 future ticks (1,442 entries including anchor).
        let rolloverEntries = Array(cycleSchedule.entries(from: exactReset, mode: .normal))
        XCTAssertEqual(rolloverEntries.count - 1, 1_441)
        XCTAssertEqual(rolloverEntries.first, exactReset)
        XCTAssertEqual(rolloverEntries[1], exactReset.addingTimeInterval(1))
        XCTAssertEqual(rolloverEntries.last, nextReset)
    }

    // MARK: - CompanionStore Company Gating & Refresh

    private final class CompanyTestKeyStore: APIKeyStoring, @unchecked Sendable {
        private var key = "company-test-key"
        func get() -> String? { key }
        @discardableResult func set(_ value: String) -> Bool { key = value; return true }
    }

    private final class CompanyRoutedSession: NetworkSession, @unchecked Sendable {
        private let lock = NSLock()
        private let routes: [String: Data]
        private var urls: [URL] = []

        init(routes: [String: String]) {
            self.routes = routes.mapValues { Data($0.utf8) }
        }

        var requestedPaths: [String] {
            lock.withLock { urls.map(\.path) }
        }

        func data(for request: URLRequest) async throws -> (Data, URLResponse) {
            let url = request.url ?? URL(string: "https://api.torn.com")!
            lock.withLock { urls.append(url) }
            let body = routes[url.path] ?? Data("{}".utf8)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (body, response)
        }
    }

    @MainActor
    private func makeApp(
        session: NetworkSession,
        defaults: UserDefaults = .createMockDefaults(),
        time: TimeSource = SystemTimeSource(),
        notifier: Notifying = SilentNotifier()
    ) -> AppState {
        AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: time,
            accountSession: AccountSessionStore(
                defaults: defaults,
                credentialStore: CompanyTestKeyStore(),
                hydrateSynchronously: true
            ),
            notifier: notifier
        )
    }

    @MainActor
    func testNonDirectorSkipsCompanyEndpointsWithZeroErrors() async throws {
        let session = CompanyRoutedSession(routes: [
            "/v2/user/jobpoints": #"{"jobpoints":{"jobs":{},"companies":[]}}"#,
            "/v2/user/workstats": #"{"workstats":{"manual_labor":1000,"intelligence":2000,"endurance":3000}}"#,
        ])

        let app = makeApp(session: session)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: false, companyID: 98765)
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        let paths = session.requestedPaths
        XCTAssertTrue(paths.contains("/v2/user/jobpoints"))
        XCTAssertTrue(paths.contains("/v2/user/workstats"))
        XCTAssertFalse(paths.contains("/v2/company/profile"))
        XCTAssertFalse(paths.contains("/v2/company/employees"))
        XCTAssertFalse(paths.contains("/v2/company/stock"))
        XCTAssertTrue(app.companion.errors.isEmpty)
        XCTAssertEqual(app.companion.workStats?.endurance, 3000)
        app.companion.reset()
    }

    private static let directorRoutes: [String: String] = [
        "/v2/user/jobpoints": #"{"jobpoints":{"jobs":{"army":0,"casino":0,"education":0,"grocer":0,"law":0,"medical":0},"companies":[{"company":{"id":35,"name":"Software Corporation"},"points":50}]}}"#,
        "/v2/user/workstats": #"{"workstats":{"manual_labor":1000,"intelligence":2000,"endurance":3000,"total":6000}}"#,
        "/v2/company/profile": #"{"profile":{"id":98765,"name":"Apex","created_at":1700000000,"days_old":100,"image":null,"type":{"id":35,"name":"Software Corporation"},"rating":10,"director":{"id":42,"name":"Boss","status":{"description":"Okay","details":null,"state":"Okay","until":null,"color":"green"},"last_action":{"status":"Online","timestamp":1770000000,"relative":"1 minute ago"}},"employees":{"hired":5,"capacity":10},"income":{"daily":1000000,"weekly":7000000},"customers":{"daily":50,"weekly":350},"applications_allowed":true}}"#,
        "/v2/company/employees": #"{"employees":[{"id":42,"name":"Boss","position":{"id":1,"name":"Director"},"days_in_company":100,"status":{"description":"Okay","details":null,"state":"Okay","until":null,"color":"green"},"last_action":{"status":"Online","timestamp":1770000000,"relative":"1 minute ago"},"stats":{"manual_labor":1000,"intelligence":2000,"endurance":3000},"effectiveness":{"working_stats":100,"settled_in":10,"book":0,"merits":0,"director_education":0,"management":0,"wrong_gender":0,"addiction":-2,"inactivity":0,"total":108},"joined_at":1760000000,"wage":0,"value":0}]}"#,
        "/v2/company/stock": #"{"stock":[{"id":1,"name":"Servers","cost":100,"rrp":200,"price":200,"in_stock":50,"on_order":0,"sold_amount":50,"sold_worth":10000}]}"#,
    ]

    @MainActor
    func testDirectorFetchesAllFiveCompanyEndpointsAndInvokesCallback() async throws {
        let session = CompanyRoutedSession(routes: Self.directorRoutes)

        let app = makeApp(session: session)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: true, companyID: 98765)
        var callbackCount = 0
        app.companion.onCompanyDataUpdated = { callbackCount += 1 }
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        XCTAssertEqual(app.companion.jobPoints?.points(forCompanyType: 35), 50)
        XCTAssertEqual(app.companion.companyProfile?.name, "Apex")
        XCTAssertEqual(app.companion.companyEmployees.count, 1)
        XCTAssertEqual(app.companion.companyEmployees[0].position, "Director")
        XCTAssertEqual(app.companion.companyStock.count, 1)
        XCTAssertEqual(callbackCount, 1)

        app.companion.reset()
        XCTAssertNil(app.companion.jobPoints)
        XCTAssertNil(app.companion.workStats)
        XCTAssertNil(app.companion.companyProfile)
        XCTAssertTrue(app.companion.companyEmployees.isEmpty)
        XCTAssertTrue(app.companion.companyStock.isEmpty)
    }

    @MainActor
    func testLosingCompanyAccessOnSameAccountClearsCachedDirectorDataAndFreshness() async throws {
        let session = CompanyRoutedSession(routes: Self.directorRoutes)
        let app = makeApp(session: session)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: true, companyID: 98765)
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        XCTAssertNotNil(app.companion.companyProfile)
        XCTAssertEqual(app.companion.companyEmployees.count, 1)
        XCTAssertEqual(app.companion.companyStock.count, 1)
        XCTAssertNotNil(app.companion.fetchedAt["company.profile"])
        XCTAssertNotNil(app.companion.fetchedAt["company.employees"])
        XCTAssertNotNil(app.companion.fetchedAt["company.stock"])

        // Same account loses company API access (e.g. stepped down as director or key scope downgraded).
        app.companion.errors["company.profile"] = "Stale error"
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: false, companyID: 98765)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        XCTAssertNil(app.companion.companyProfile)
        XCTAssertTrue(app.companion.companyEmployees.isEmpty)
        XCTAssertTrue(app.companion.companyStock.isEmpty)
        XCTAssertNil(app.companion.fetchedAt["company.profile"])
        XCTAssertNil(app.companion.fetchedAt["company.employees"])
        XCTAssertNil(app.companion.fetchedAt["company.stock"])
        XCTAssertNil(app.companion.errors["company.profile"])
        XCTAssertNil(app.companion.errors["company.employees"])
        XCTAssertNil(app.companion.errors["company.stock"])
        // Personal job/workstats remain available for the same account.
        XCTAssertNotNil(app.companion.jobPoints)
        XCTAssertNotNil(app.companion.workStats)
        app.companion.reset()
    }

    @MainActor
    func testCachedKeyInfoWithoutCompanyAccessPreservesLoadedCompanyStateUntilLiveCapabilitiesConfirmLoss() async throws {
        let defaults = UserDefaults.createMockDefaults()
        let session = CompanyRoutedSession(routes: Self.directorRoutes)
        let app = makeApp(session: session, defaults: defaults)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: true, companyID: 98765)
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        XCTAssertEqual(app.companion.companyProfile?.name, "Apex")
        XCTAssertEqual(app.companion.companyEmployees.count, 1)
        XCTAssertEqual(app.companion.companyStock.count, 1)

        // Persist a stale cached keyInfo lacking company access and restore it as cached.
        let seedApp = makeApp(session: MockNetworkSession(), defaults: defaults)
        app.requester.forgetKeyInfo()
        seedApp.requester.adopt(try makeKeyInfo(companyAccess: false, companyID: 98765), at: Date())
        app.requester.restoreCachedKeyInfo()
        XCTAssertTrue(app.requester.isKeyInfoFromCache)
        XCTAssertEqual(app.requester.keyInfo?.access.company, false)

        // Trigger a company refresh while capabilities are still from cache: company state must stay intact.
        app.requester.makeDue(["user.jobpoints", "user.workstats"])
        app.companion.start()
        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        XCTAssertEqual(app.companion.companyProfile?.name, "Apex",
                       "cached capabilities must not clear previously loaded company profile")
        XCTAssertEqual(app.companion.companyEmployees.count, 1,
                       "cached capabilities must not clear previously loaded company employees")
        XCTAssertEqual(app.companion.companyStock.count, 1,
                       "cached capabilities must not clear previously loaded company stock")

        // Once live capabilities confirm missing company access, state clears on the next refresh.
        app.requester.adopt(try makeKeyInfo(companyAccess: false, companyID: 98765), at: Date())
        XCTAssertFalse(app.requester.isKeyInfoFromCache)
        app.companion.start()
        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        XCTAssertNil(app.companion.companyProfile)
        XCTAssertTrue(app.companion.companyEmployees.isEmpty)
        XCTAssertTrue(app.companion.companyStock.isEmpty)
        app.companion.reset()
    }

    // MARK: - Pre-Reset Alerts & Once-Per-Cycle Deduplication

    @MainActor
    func testPreResetAlertsFireOncePerCycleAndOpenCompaniesPage() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let outsideWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 12, minute: 0, second: 0))!
        let insideWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 30, second: 0))!
        let nextDayWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 11, hour: 16, minute: 30, second: 0))!

        let notifier = RecordingNotifier()
        let time = MutableTimeSource(outsideWindow)
        let store = NotificationSettingsStore(
            defaults: .createMockDefaults(),
            notifier: notifier,
            time: time
        )
        store.alertPreferences.companyAddictionAlertEnabled = true
        store.alertPreferences.companyAddictionThreshold = 5
        store.alertPreferences.companyInactiveEmployeesAlertEnabled = true
        store.alertPreferences.companyInactiveDaysThreshold = 2
        store.alertPreferences.companyLowStockAlertEnabled = true
        store.alertPreferences.companyLowStockDaysThreshold = 2
        store.alertPreferences.companyResetLeadMinutes = 120

        let employees = [
            CompanyEmployee(
                id: 1, name: "ViperX", position: "Tech", daysInCompany: 20, wage: 100_000,
                effectivenessTotal: 80, addictionPenalty: -8, inactivityPenalty: 0,
                lastActionTimestamp: Int(insideWindow.timeIntervalSince1970) - 3_600,
                lastActionStatus: "Idle", lastActionRelative: "1 hour ago"
            ),
            CompanyEmployee(
                id: 2, name: "GhostRider", position: "Tech", daysInCompany: 20, wage: 100_000,
                effectivenessTotal: 60, addictionPenalty: 0, inactivityPenalty: -10,
                lastActionTimestamp: Int(insideWindow.timeIntervalSince1970) - 3 * 86_400,
                lastActionStatus: "Offline", lastActionRelative: "3 days ago"
            ),
        ]
        let stock = [
            CompanyStockItem(name: "Servers", cost: 100, rrp: 200, price: 200, inStock: 50, onOrder: 0, soldAmount: 50, soldWorth: 10_000)
        ]

        // Outside pre-reset window -> zero alerts
        store.checkCompanyPreResetAlerts(
            employees: employees,
            stock: stock,
            hasCompanyAccess: true,
            at: outsideWindow
        )
        XCTAssertTrue(notifier.sent.isEmpty)

        // Inside pre-reset window -> 3 alerts fire
        store.checkCompanyPreResetAlerts(
            employees: employees,
            stock: stock,
            hasCompanyAccess: true,
            at: insideWindow
        )
        XCTAssertEqual(notifier.sent.count, 3)
        XCTAssertEqual(
            Set(notifier.sent.map(\.type)),
            [.companyAddiction, .companyInactiveEmployees, .companyLowStock]
        )
        for sent in notifier.sent {
            XCTAssertEqual(sent.type.url, TornLink.company)
            XCTAssertEqual(sent.type.categoryGroup, .general)
            XCTAssertEqual(sent.type.panelTab, .company)
        }

        // Second check in same cycle -> deduped
        store.checkCompanyPreResetAlerts(
            employees: employees,
            stock: stock,
            hasCompanyAccess: true,
            at: insideWindow.addingTimeInterval(600)
        )
        XCTAssertEqual(notifier.sent.count, 3)

        // Next day's 18:00 TCT cycle -> fires again
        store.checkCompanyPreResetAlerts(
            employees: employees,
            stock: stock,
            hasCompanyAccess: true,
            at: nextDayWindow
        )
        XCTAssertEqual(notifier.sent.count, 6)
    }

    @MainActor
    func testEnablingCompanyAlertInsideWindowAlertsImmediatelyOnCachedData() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let insideWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 30, second: 0))!

        let session = CompanyRoutedSession(routes: Self.directorRoutes)
        let notifier = RecordingNotifier()
        let clock = MutableTimeSource(insideWindow)
        let app = makeApp(session: session, time: clock, notifier: notifier)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: true, companyID: 98765)
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        let requestCountAfterFetch = session.requestedPaths.count
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertNil(app.companyPreResetTask)

        var scheduledDelays: [TimeInterval] = []
        app.companyPreResetSleep = { delay in
            scheduledDelays.append(delay)
            try await Task.sleep(for: .seconds(60))
        }

        app.alertPreferences.companyResetLeadMinutes = 120
        app.alertPreferences.companyLowStockAlertEnabled = true

        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .companyLowStock)
        XCTAssertEqual(session.requestedPaths.count, requestCountAfterFetch)
        XCTAssertNotNil(app.companyPreResetTask)

        for _ in 0..<20 where scheduledDelays.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        // Already inside today's window -> next timer targets tomorrow's 16:00 TCT window start (23.5h away).
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(scheduledDelays[0], 23.5 * 3600, accuracy: 0.01)

        var resyncCallbackCount = 0
        app.notifications.onCompanyAlertPreferencesChanged = { resyncCallbackCount += 1 }
        app.notifications.resyncAfterSettingsReplaced()
        XCTAssertEqual(resyncCallbackCount, 1)

        app.stopPolling()
        XCTAssertNil(app.companyPreResetTask)
        app.companion.reset()
    }

    @MainActor
    func testCompanyPreResetTimerEvaluatesAtWindowEntryWithoutNewFetch() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let beforeWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 15, minute: 55, second: 0))!
        let windowStart = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 0, second: 0))!

        let session = CompanyRoutedSession(routes: Self.directorRoutes)
        let notifier = RecordingNotifier()
        let clock = MutableTimeSource(beforeWindow)
        let app = makeApp(session: session, time: clock, notifier: notifier)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: true, companyID: 98765)
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        let requestCountAfterFetch = session.requestedPaths.count
        XCTAssertTrue(notifier.sent.isEmpty)

        var scheduledDelays: [TimeInterval] = []
        app.companyPreResetSleep = { delay in
            scheduledDelays.append(delay)
            if scheduledDelays.count == 1 {
                clock.set(windowStart)
                return
            }
            try await Task.sleep(for: .seconds(60))
        }

        app.alertPreferences.companyResetLeadMinutes = 120
        app.alertPreferences.companyLowStockAlertEnabled = true

        // Still outside window before the scheduled wake fires.
        XCTAssertTrue(notifier.sent.isEmpty)

        for _ in 0..<50 where scheduledDelays.count < 2 {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .companyLowStock)
        XCTAssertEqual(session.requestedPaths.count, requestCountAfterFetch)
        XCTAssertEqual(scheduledDelays.count, 2)
        XCTAssertEqual(scheduledDelays[0], 300, accuracy: 0.01)
        XCTAssertEqual(scheduledDelays[1], 86_400, accuracy: 0.01)

        // Account reset cancels any pending pre-reset timer.
        app.resetAccountScopedState()
        XCTAssertNil(app.companyPreResetTask)
        app.stopPolling()
        app.companion.reset()
    }

    @MainActor
    func testDisablingCompanyModuleBetweenFetchAndTimerCancelsScheduleAndPreservesDedup() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let beforeWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 15, minute: 55, second: 0))!
        let windowStart = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 0, second: 0))!
        let staleInWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 10, second: 0))!

        let session = CompanyRoutedSession(routes: Self.directorRoutes)
        let notifier = RecordingNotifier()
        let clock = MutableTimeSource(beforeWindow)
        let app = makeApp(session: session, time: clock, notifier: notifier)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: true, companyID: 98765)
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        var scheduledDelays: [TimeInterval] = []
        var sleepCancelled = false
        app.companyPreResetSleep = { delay in
            scheduledDelays.append(delay)
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                sleepCancelled = true
                throw error
            }
        }

        app.alertPreferences.companyResetLeadMinutes = 120
        app.alertPreferences.companyLowStockAlertEnabled = true
        XCTAssertNotNil(app.companyPreResetTask)

        for _ in 0..<20 where scheduledDelays.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(scheduledDelays.count, 1)
        XCTAssertEqual(scheduledDelays[0], 300, accuracy: 0.01)

        // Disable Company module between fetch and timer firing.
        app.companion.setEnabled(.company, false)
        XCTAssertNil(app.companyPreResetTask)
        // Cached stock/employees remain in memory after disabling.
        XCTAssertFalse(app.companion.companyStock.isEmpty)

        for _ in 0..<20 where !sleepCancelled {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(sleepCancelled)

        // Advance into the pre-reset window while disabled: neither alerts nor dedup fire.
        clock.set(windowStart)
        app.checkCompanyPreResetAlerts()
        app.syncCompanyPreResetAlertSchedule()
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertNil(app.companyPreResetTask)

        // Re-enable after cached data has gone stale (>= 600s old): still silent until fresh fetch.
        clock.set(staleInWindow)
        app.companion.setEnabled(.company, true)
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertNil(app.companyPreResetTask)

        // Fresh fetch while enabled delivers the alert, proving dedup was not consumed earlier.
        app.companion.start()
        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .companyLowStock)
        XCTAssertNotNil(app.companyPreResetTask)

        // Backup restore disabling the Company module also cancels the scheduled timer.
        XCTAssertTrue(
            app.companion.applyPreEncodedBackupSettings(
                enabled: [],
                alerts: [],
                minimumCPR: 0,
                stockPriceAlerts: [:],
                encodedStockAlertsData: nil
            )
        )
        XCTAssertNil(app.companyPreResetTask)

        app.stopPolling()
        app.companion.reset()
    }

    @MainActor
    func testStaleOrErroredCompanyDataDoesNotFirePreResetAlertOrConsumeDedup() async throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let beforeWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 15, minute: 55, second: 0))!
        let freshInWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 0, second: 0))!
        let staleInWindow = calendar.date(from: DateComponents(year: 2026, month: 6, day: 10, hour: 16, minute: 5, second: 0))!

        let session = CompanyRoutedSession(routes: Self.directorRoutes)
        let notifier = RecordingNotifier()
        let clock = MutableTimeSource(beforeWindow)
        let app = makeApp(session: session, time: clock, notifier: notifier)
        app.requester.testKeyInfo = try makeKeyInfo(companyAccess: true, companyID: 98765)
        app.companion.setEnabled(.company, true)
        app.companion.start()

        for task in Array(app.companion.featureTasks.values) {
            await task.value
        }

        app.companyPreResetSleep = { _ in
            try await Task.sleep(for: .seconds(60))
        }
        app.alertPreferences.companyResetLeadMinutes = 120
        app.alertPreferences.companyLowStockAlertEnabled = true

        // 1. Stale data (>= 600s since last fetch) must not fire or schedule.
        clock.set(staleInWindow)
        app.syncCompanyPreResetAlertSchedule()
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertNil(app.companyPreResetTask)

        // 2. Endpoint with an active error must not fire or schedule even within freshness window.
        clock.set(freshInWindow)
        app.companion.errors["company.stock"] = "Temporary API error"
        app.syncCompanyPreResetAlertSchedule()
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertNil(app.companyPreResetTask)

        // 3. Clearing the error on fresh data fires the alert, confirming dedup was preserved.
        app.companion.errors["company.stock"] = nil
        app.syncCompanyPreResetAlertSchedule()
        XCTAssertEqual(notifier.sent.count, 1)
        XCTAssertEqual(notifier.sent[0].type, .companyLowStock)
        XCTAssertNotNil(app.companyPreResetTask)

        app.stopPolling()
        app.companion.reset()
    }

    // MARK: - Navigation Shortcut Overflow Protection

    func testCommandKeyEquivalentHandlesTenAndMorePositionsSafely() {
        let positions = (1...11).map { MacTornCommand.keyEquivalent(forPosition: $0) }
        XCTAssertEqual(positions[0], "1")
        XCTAssertEqual(positions[8], "9")
        XCTAssertNil(positions[9])
        XCTAssertNil(positions[10])
    }

    // MARK: - Personal Addiction Fallback & Travel Annotation

    @MainActor
    func testCompanyViewFallsBackToPersonalAddictionWhenCurrentEmployeeIsNil() throws {
        // 1. Partial API-only data (personalDrugStats loaded, no live slider) shows lifetime rehabs
        // and factual per-session fee / 03:30 TCT decay without fabricating a safe rehab count.
        let partialWithStats = try XCTUnwrap(
            RehabEstimator.estimate(
                companyAddictionPenalty: nil,
                addictionTier: .moderate,
                personalDrugStats: PersonalDrugStats(rehabilitations: 42)
            )
        )
        let rowWithStats = try XCTUnwrap(
            CompanyView.addictionStatusRow(employee: nil, rehab: partialWithStats, threshold: 5)
        )
        XCTAssertEqual(rowWithStats.label, "Addiction")
        XCTAssertEqual(rowWithStats.value, "Moderate (-5% to -10%)")
        XCTAssertEqual(rowWithStats.detail, "42 lifetime rehabs · $250,000/rehab · Decay 03:30 TCT")
        XCTAssertEqual(rowWithStats.tone, .alert)

        // 2. When live slider input is provided, shows safe rehab summary and estimated fee.
        let withLiveSlider = try XCTUnwrap(
            RehabEstimator.estimate(
                companyAddictionPenalty: nil,
                addictionTier: .moderate,
                personalDrugStats: PersonalDrugStats(rehabilitations: 42),
                liveSliderMax: 4
            )
        )
        let rowWithLiveSlider = try XCTUnwrap(
            CompanyView.addictionStatusRow(employee: nil, rehab: withLiveSlider, threshold: 5)
        )
        XCTAssertEqual(rowWithLiveSlider.detail, "Take 3 · Leave 1 · $750,000 est. rehab")

        // 3. Without personalDrugStats (key lacks personalstats), shows honest icon tier and 03:30 TCT decay.
        let iconOnly = try XCTUnwrap(
            RehabEstimator.estimate(companyAddictionPenalty: nil, addictionTier: .mild, personalDrugStats: nil)
        )
        let rowIconOnly = try XCTUnwrap(
            CompanyView.addictionStatusRow(employee: nil, rehab: iconOnly, threshold: 5)
        )
        XCTAssertEqual(rowIconOnly.value, "Mild (-1% to -4%)")
        XCTAssertEqual(rowIconOnly.detail, "Battle-stat penalty icon (with modifiers) · Decay 03:30 TCT")

        // 4. Zero addiction and no employee produces nil.
        XCTAssertNil(CompanyView.addictionStatusRow(employee: nil, rehab: nil, threshold: 5))

        // 5. TravelView annotates Switzerland factually for partial API data and with safe plan when live slider is present.
        let partialSwissNote = TravelView.switzerlandRehabNote(for: .switzerland, rehab: partialWithStats)
        XCTAssertEqual(partialSwissNote?.text, "Addiction: Moderate (-5% to -10%) · 42 lifetime rehabs")
        XCTAssertEqual(partialSwissNote?.tone, .alert)

        let liveSwissNote = TravelView.switzerlandRehabNote(for: .switzerland, rehab: withLiveSlider)
        XCTAssertEqual(liveSwissNote?.text, "Rehab: Take 3 · Leave 1 ($750,000)")
        XCTAssertEqual(liveSwissNote?.tone, .alert)

        XCTAssertNil(TravelView.switzerlandRehabNote(for: .japan, rehab: partialWithStats))
        XCTAssertNil(TravelView.switzerlandRehabNote(for: .switzerland, rehab: nil))
    }
}
