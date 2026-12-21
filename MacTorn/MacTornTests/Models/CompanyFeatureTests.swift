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

    func testEndpointGateDeniesCompanyEndpointsWithoutCompanyAPIAccessOrMembership() throws {
        let employeeKey = try makeKeyInfo(companyAccess: false, companyID: 98765)
        let profileEndpoint = try XCTUnwrap(TornEndpointRegistry.endpoint(id: "company.profile"))
        let jobPointsEndpoint = try XCTUnwrap(TornEndpointRegistry.endpoint(id: "user.jobpoints"))

        XCTAssertEqual(
            TornEndpointGate.check(profileEndpoint, against: employeeKey),
            .denied(.companyAPIAccessDisabled)
        )
        XCTAssertEqual(
            TornEndpointGate.check(jobPointsEndpoint, against: employeeKey),
            .allowed
        )

        let unemployedKey = try makeKeyInfo(companyAccess: true, companyID: nil)
        XCTAssertEqual(
            TornEndpointGate.check(profileEndpoint, against: unemployedKey),
            .denied(.notInCompany)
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

    // MARK: - Company Models & Reset Schedule

    func testJobPointsAndWorkStatsDecoding() throws {
        let v2JP = """
        {
          "jobpoints": {
            "jobs": { "army": 14 },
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

        let v1JP = """
        {
          "jobpoints": {
            "jobs": {},
            "companies": {
              "28": { "name": "Oil Rig", "jobpoints": 88 }
            }
          }
        }
        """
        let decodedV1 = try JSONDecoder().decode(JobPointsResponse.self, from: Data(v1JP.utf8)).jobpoints
        XCTAssertEqual(decodedV1.points(forCompanyType: 28), 88)

        let statsJSON = """
        { "workstats": { "manual_labor": 45210, "intelligence": 1250000, "endurance": 850 } }
        """
        let stats = try JSONDecoder().decode(WorkStatsResponse.self, from: Data(statsJSON.utf8)).workstats
        XCTAssertEqual(stats.total, 1_296_060)
        XCTAssertEqual(UserWorkStats.formatCompact(stats.manualLabor), "45.2k")
        XCTAssertEqual(UserWorkStats.formatCompact(stats.intelligence), "1.2M")
        XCTAssertEqual(UserWorkStats.formatCompact(stats.endurance), "850")
    }

    func testCompanyProfileEmployeesAndStockDecoding() throws {
        let profileJSON = """
        {
          "company": {
            "ID": 98765,
            "name": "Apex Logistics",
            "company_type": 40,
            "rating": 9,
            "director": 42,
            "employees_hired": 8,
            "employees_capacity": 10,
            "daily_income": 3200000,
            "daily_customers": 210,
            "weekly_income": 22400000,
            "weekly_customers": 1470,
            "days_old": 500
          }
        }
        """
        let profile = try JSONDecoder().decode(CompanyProfileResponse.self, from: Data(profileJSON.utf8)).company
        XCTAssertEqual(profile.id, 98765)
        XCTAssertEqual(profile.companyTypeName, "Logistics Management")
        XCTAssertEqual(profile.dailyIncome, 3_200_000)

        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let threeDaysAgo = Int(now.timeIntervalSince1970) - 3 * 86_400 - 3_600
        let employeesJSON = """
        {
          "company_employees": {
            "501": {
              "name": "GhostRider",
              "position": "Driver",
              "days_in_company": 40,
              "wage": 150000,
              "effectiveness": { "total": 90, "addiction": -9, "inactivity": -15 },
              "last_action": { "status": "Offline", "timestamp": \(threeDaysAgo), "relative": "3 days ago" }
            }
          }
        }
        """
        let employees = try JSONDecoder().decode(CompanyEmployeesResponse.self, from: Data(employeesJSON.utf8)).employees
        XCTAssertEqual(employees.count, 1)
        XCTAssertEqual(employees[0].addictionMagnitude, 9)
        XCTAssertEqual(employees[0].inactiveDays(at: now), 3)

        let stockJSON = """
        {
          "company_stock": {
            "Fuel": {
              "cost": 100,
              "rrp": 250,
              "price": 250,
              "in_stock": 120,
              "on_order": 50,
              "sold_amount": 100,
              "sold_worth": 25000
            }
          }
        }
        """
        let stock = try JSONDecoder().decode(CompanyStockResponse.self, from: Data(stockJSON.utf8)).stock
        XCTAssertEqual(stock.count, 1)
        XCTAssertEqual(stock[0].daysRemaining ?? -1, 1.2, accuracy: 0.01)
        XCTAssertEqual(stock[0].healthPercentage, 30)
        XCTAssertTrue(stock[0].isLow(minimumDays: 2))
        XCTAssertFalse(stock[0].isLow(minimumDays: 1))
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
    private func makeApp(session: NetworkSession, defaults: UserDefaults = .createMockDefaults()) -> AppState {
        AppState(
            session: session,
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: SystemTimeSource(),
            accountSession: AccountSessionStore(
                defaults: defaults,
                credentialStore: CompanyTestKeyStore(),
                hydrateSynchronously: true
            )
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

    @MainActor
    func testDirectorFetchesAllFiveCompanyEndpointsAndInvokesCallback() async throws {
        let session = CompanyRoutedSession(routes: [
            "/v2/user/jobpoints": #"{"jobpoints":{"jobs":{},"companies":[{"company":{"id":35,"name":"Software Corporation"},"points":50}]}}"#,
            "/v2/user/workstats": #"{"workstats":{"manual_labor":1000,"intelligence":2000,"endurance":3000}}"#,
            "/v2/company/profile": #"{"company":{"ID":98765,"name":"Apex","company_type":35,"rating":10,"director":42,"employees_hired":5,"employees_capacity":10,"daily_income":1000000,"daily_customers":50,"weekly_income":7000000,"weekly_customers":350,"days_old":100}}"#,
            "/v2/company/employees": #"{"company_employees":{"42":{"name":"Boss","position":"Director","days_in_company":100,"wage":0,"effectiveness":{"total":100,"addiction":-2,"inactivity":0}}}}"#,
            "/v2/company/stock": #"{"company_stock":{"Servers":{"cost":100,"rrp":200,"price":200,"in_stock":50,"on_order":0,"sold_amount":50,"sold_worth":10000}}}"#,
        ])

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
        XCTAssertEqual(app.companion.companyStock.count, 1)
        XCTAssertEqual(callbackCount, 1)

        app.companion.reset()
        XCTAssertNil(app.companion.jobPoints)
        XCTAssertNil(app.companion.workStats)
        XCTAssertNil(app.companion.companyProfile)
        XCTAssertTrue(app.companion.companyEmployees.isEmpty)
        XCTAssertTrue(app.companion.companyStock.isEmpty)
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
            selfAddictionPenalty: nil,
            employees: employees,
            stock: stock,
            hasCompanyAccess: true,
            at: outsideWindow
        )
        XCTAssertTrue(notifier.sent.isEmpty)

        // Inside pre-reset window -> 3 alerts fire
        store.checkCompanyPreResetAlerts(
            selfAddictionPenalty: nil,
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
            XCTAssertEqual(sent.type.tornURL, TornLink.company)
        }

        // Second check in same cycle -> deduped
        store.checkCompanyPreResetAlerts(
            selfAddictionPenalty: nil,
            employees: employees,
            stock: stock,
            hasCompanyAccess: true,
            at: insideWindow.addingTimeInterval(600)
        )
        XCTAssertEqual(notifier.sent.count, 3)

        // Next day's 18:00 TCT cycle -> fires again
        store.checkCompanyPreResetAlerts(
            selfAddictionPenalty: nil,
            employees: employees,
            stock: stock,
            hasCompanyAccess: true,
            at: nextDayWindow
        )
        XCTAssertEqual(notifier.sent.count, 6)
    }

    // MARK: - Navigation Shortcut Overflow Protection

    func testCommandKeyEquivalentHandlesTenAndMorePositionsSafely() {
        let positions = (1...11).map { MacTornCommand.keyEquivalent(forPosition: $0) }
        XCTAssertEqual(positions[0], "1")
        XCTAssertEqual(positions[8], "9")
        XCTAssertEqual(positions[9], "0")
        XCTAssertNil(positions[10])
    }
}
