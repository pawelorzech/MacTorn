import SwiftUI

/// "How is my job / company doing": company summary and job points, 18:00 TCT daily reset
/// countdown, your status (addiction & work stats), and — when your API key has company
/// access — director alerts for inactive/addicted employees and stock health.
struct CompanyView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openMacTornSettings) private var openSettings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var disclosureTransition: AnyTransition {
        reduceMotion
            ? .opacity
            : .move(edge: .top).combined(with: .opacity)
    }

    private var isModuleEnabled: Bool {
        appState.companion.enabled.contains(.company)
    }

    private var job: UserJob? {
        appState.player.data?.job
    }

    private var keyValidationResult: KeyValidationResult? {
        if case .success(let result) = appState.keyValidation {
            return result
        }
        return nil
    }

    /// True when the validated key grants company endpoints, or when director data is already loaded.
    private var hasCompanyAPIAccess: Bool {
        if let result = keyValidationResult {
            return result.hasCompanyAccess && result.inCompany
        }
        return appState.companion.companyProfile != nil
            || !appState.companion.companyEmployees.isEmpty
            || !appState.companion.companyStock.isEmpty
    }

    private var isEmployed: Bool {
        (job?.isEmployed ?? false) || appState.companion.companyProfile != nil
    }

    private var currentEmployee: CompanyEmployee? {
        guard let playerId = appState.player.data?.playerId else { return nil }
        return appState.companion.companyEmployees.first { $0.id == playerId }
    }

    private var currentJobPoints: Int? {
        guard let jp = appState.companion.jobPoints else { return nil }
        let companyType = appState.companion.companyProfile?.companyType ?? job?.companyType
        let companyTypeName = appState.companion.companyProfile?.companyTypeName ?? job?.resolvedCompanyTypeName
        if let matched = jp.points(forCompanyType: companyType, companyTypeName: companyTypeName) {
            return matched
        }
        if let jobName = job?.job?.lowercased(), let cityPoints = jp.jobs[jobName] {
            return cityPoints
        }
        return nil
    }

    private var dailyJobPointsIncome: Int? {
        let rating = appState.companion.companyProfile?.rating ?? job?.rating
        guard let rating, rating > 0 else { return nil }
        return rating
    }

    private var hasContent: Bool {
        isEmployed
            || appState.companion.jobPoints != nil
            || appState.companion.workStats != nil
            || appState.companion.companyProfile != nil
            || !appState.companion.companyEmployees.isEmpty
            || !appState.companion.companyStock.isEmpty
    }

    var body: some View {
        BoardPage {
            ModuleStateView(
                state: appState.presentationState(
                    for: .company,
                    hasContent: hasContent
                ),
                onRetry: {
                    appState.refreshNow()
                    if isModuleEnabled {
                        appState.companion.retry(.company)
                    }
                }
            )

            if isEmployed {
                companyHeaderSection
                dailyResetSection
            } else if !appState.isLoading {
                BoardSection("Company") {
                    BoardEmptyState(
                        title: "Not employed",
                        detail: "Join a player-run company or Torn city job to track job points, work stats, and the 18:00 TCT daily reset."
                    )
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                if !isModuleEnabled {
                    BoardNotice(
                        tone: .idle,
                        message: "Company & job module is off",
                        detail: "Uses Torn API budget to load job points, work stats, and director alerts."
                    ) {
                        Button("Enable") {
                            withAnimation(Board.Motion.disclosure(reduceMotion: reduceMotion)) {
                                appState.companion.setEnabled(.company, true)
                                appState.companion.start()
                            }
                        }
                        .buttonStyle(.boardInline)
                        .accessibilityLabel("Enable Company & job")
                        .accessibilityHint("Enables Company & job using your Torn API budget and starts polling")
                        .uiTestID("uitest.company.enableModule")
                    }
                    .transition(disclosureTransition)
                } else {
                    VStack(alignment: .leading, spacing: 18) {
                        ModuleIssues(feature: .company)

                        if isEmployed
                            || appState.companion.workStats != nil
                            || appState.companion.jobPoints != nil
                            || appState.personalRehabEstimate != nil {
                            yourStatusSection
                        }

                        if hasCompanyAPIAccess {
                            directorAlertsSection
                            stockHealthSection
                        } else if job?.isDirector == true, let result = keyValidationResult, !result.hasCompanyAccess {
                            BoardNotice(
                                tone: .idle,
                                message: "Director tools require company key access",
                                detail: "Update your API key with Company access to view employee alerts, stock health, and daily income."
                            ) {
                                Button("Settings") { openSettings(.account) }
                                    .buttonStyle(.boardInline)
                                    .uiTestID("uitest.company.openAccountSettings")
                            }
                        }
                    }
                    .transition(disclosureTransition)
                }
            }
            .clipped()
            .animation(Board.Motion.disclosure(reduceMotion: reduceMotion), value: isModuleEnabled)

            BoardSection("Open in Torn") {
                TornLinks(links: [
                    TornLinks.Link(title: "Open Company", url: TornLink.company),
                ])
                .padding(.top, Board.Space.s)
            }
        }
    }

    // MARK: - Company Header

    private var companyHeaderSection: some View {
        let companyName = appState.companion.companyProfile?.name
            ?? job?.displayCompanyName
            ?? job?.displayPosition
            ?? "Company"
        let rating = appState.companion.companyProfile?.rating ?? job?.rating
        let typeName = appState.companion.companyProfile?.companyTypeName ?? job?.resolvedCompanyTypeName
        let role = currentEmployee?.position ?? job?.displayPosition
        let dailyWage = currentEmployee?.wage

        let subtitleParts: [String] = [
            rating.flatMap { $0 > 0 ? "\($0)★" : nil },
            typeName,
        ].compactMap { $0 }

        var roleLineParts: [String] = []
        if let role, role != companyName {
            roleLineParts.append(role)
        }
        if let dailyWage, dailyWage > 0 {
            roleLineParts.append("\(TornFormatter.formatMoney(dailyWage))/day")
        }

        return HStack(alignment: .firstTextBaseline, spacing: Board.Space.m) {
            VStack(alignment: .leading, spacing: 2) {
                Text(companyName)
                    .font(.boardTitle)
                    .foregroundStyle(Board.ink)
                    .lineLimit(2)

                if !subtitleParts.isEmpty {
                    Text(subtitleParts.joined(separator: " "))
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(1)
                }

                if !roleLineParts.isEmpty {
                    Text(roleLineParts.joined(separator: " · "))
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: Board.Space.s)

            if let points = currentJobPoints {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(TornFormatter.formatNumber(points))
                        .font(.figure(24))
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    if let dailyJP = dailyJobPointsIncome {
                        Text(verbatim: "Job Points (+\(dailyJP)/day)")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    } else {
                        Text("Job Points")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: - Daily Reset (18:00 TCT)

    private var dailyResetSection: some View {
        let serverClock = appState.player.serverClock
        let leadMinutes = appState.alertPreferences.effectiveCompanyResetLeadMinutes

        return BoardSection(title: "Daily reset", trailing: {
            if isModuleEnabled {
                ModuleFreshness(feature: .company)
            } else {
                Text("18:00 TCT")
            }
        }) {
            DailyResetRow(
                serverClock: serverClock,
                leadMinutes: leadMinutes
            )
        }
    }

    // MARK: - Your Status

    struct AddictionStatusRow: Equatable {
        let label: String
        let value: String
        let detail: String
        let tone: Board.Tone
        let isFigure: Bool
    }

    static func addictionStatusRow(
        employee: CompanyEmployee?,
        rehab: RehabEstimate?,
        threshold: Int
    ) -> AddictionStatusRow? {
        if let employee {
            let magnitude = employee.addictionMagnitude
            let isWarning = magnitude >= threshold
            return AddictionStatusRow(
                label: "Addiction penalty",
                value: employee.addictionPenalty == 0 ? "0" : "\(employee.addictionPenalty)",
                detail: isWarning ? "Rehab recommended before 18:00 TCT" : "Within company threshold",
                tone: isWarning ? .alert : .ready,
                isFigure: true
            )
        }
        guard let rehab else { return nil }
        let detail: String
        if let plan = rehab.safePlan {
            detail = "\(plan.safeRehabsLabel) · \(TornFormatter.formatMoney(plan.estimatedFee)) est. rehab"
        } else if let stats = rehab.personalDrugStats {
            detail = "\(TornFormatter.formatNumber(stats.rehabilitations)) lifetime rehabs · \(TornFormatter.formatMoney(RehabEstimator.sessionFee))/rehab · Decay \(RehabEstimator.dailyDecayTimeLabel)"
        } else {
            detail = "\(rehab.sourceDetailPrefix) · Decay \(RehabEstimator.dailyDecayTimeLabel)"
        }
        return AddictionStatusRow(
            label: "Addiction",
            value: rehab.addictionDisplayLabel,
            detail: detail,
            tone: .alert,
            isFigure: false
        )
    }

    private var yourStatusSection: some View {
        let addictionThreshold = appState.alertPreferences.clampedCompanyAddictionThreshold
        let addictionRow = Self.addictionStatusRow(
            employee: currentEmployee,
            rehab: appState.personalRehabEstimate,
            threshold: addictionThreshold
        )

        return BoardSection("Your status") {
            if let row = addictionRow {
                ValueRow(
                    label: row.label,
                    value: row.value,
                    detail: row.detail,
                    tone: row.tone,
                    isFigure: row.isFigure
                )
            }

            if let stats = appState.companion.workStats {
                BoardRow {
                    HStack(spacing: Board.Space.s) {
                        workStatColumn(label: "MAN", value: stats.manualLabor, spokenLabel: "Manual labor")
                        workStatColumn(label: "INT", value: stats.intelligence, spokenLabel: "Intelligence")
                        workStatColumn(label: "END", value: stats.endurance, spokenLabel: "Endurance")
                    }
                }
            } else if appState.companion.isLoading(.company) {
                BoardRow {
                    HStack(spacing: Board.Space.s) {
                        ProgressView().controlSize(.small)
                        Text("Loading work stats…")
                            .font(.boardCaption)
                            .foregroundStyle(Board.inkSecondary)
                    }
                }
            } else if addictionRow == nil {
                BoardEmptyState(
                    title: "No work stats yet",
                    detail: "Refresh to load your work stats and job points."
                )
            }
        }
    }

    private func workStatColumn(label: String, value: Int, spokenLabel: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.boardDetail.weight(.semibold))
                .foregroundStyle(Board.inkSecondary)
            Text(UserWorkStats.formatCompact(value))
                .font(.figureValue)
                .foregroundStyle(Board.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(spokenLabel): \(TornFormatter.formatNumber(value))")
    }

    // MARK: - Director Alerts

    private var directorAlertsSection: some View {
        let now = appState.player.serverClock.serverNow(appState.time.now)
        let addictionThreshold = appState.alertPreferences.clampedCompanyAddictionThreshold
        let inactiveThreshold = appState.alertPreferences.clampedCompanyInactiveDaysThreshold
        let flagged = flaggedEmployees(
            at: now,
            addictionThreshold: addictionThreshold,
            inactiveThreshold: inactiveThreshold
        )
        let note = appState.companion.companyEmployees.isEmpty
            ? ""
            : "\(appState.companion.companyEmployees.count) staff"

        return BoardSection("Director alerts", note: note) {
            if appState.companion.companyEmployees.isEmpty {
                BoardEmptyState(
                    title: "No employee roster loaded",
                    detail: "Refresh to check employee activity and addiction."
                )
            } else if flagged.isEmpty {
                ValueRow(
                    label: "All employees healthy",
                    value: "0 alerts",
                    detail: "No staff inactive \(inactiveThreshold)d+ or at -\(addictionThreshold)+ addiction",
                    tone: .ready,
                    isFigure: false
                )
            } else {
                ForEach(flagged) { entry in
                    InteractiveBoardRow(
                        destinationCue: .externalLink,
                        accessibilityLabel: employeeAccessibilityLabel(for: entry),
                        accessibilityHint: "Opens company in Torn",
                        action: { openTorn(TornLink.company) }
                    ) {
                        HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.employee.name)
                                    .font(.boardStrong)
                                    .foregroundStyle(Board.ink)
                                    .lineLimit(1)
                                Text(entry.employee.position)
                                    .font(.boardDetail)
                                    .foregroundStyle(Board.inkSecondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: Board.Space.s)
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(entry.badgeText)
                                    .font(.boardCaption.weight(.semibold))
                                    .foregroundStyle(entry.tone.ink)
                                    .lineLimit(1)
                                if let relative = entry.employee.lastActionRelative {
                                    Text(relative)
                                        .font(.boardDetail)
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    .uiTestID("uitest.company.alert.\(entry.employee.id)")
                }
            }
        }
    }

    private struct FlaggedEmployee: Identifiable {
        let employee: CompanyEmployee
        let inactiveDays: Int
        let addictionMagnitude: Int
        let isInactive: Bool
        let isAddicted: Bool

        var id: Int { employee.id }

        var tone: Board.Tone {
            (isInactive || addictionMagnitude >= 10) ? .alert : .counting
        }

        var badgeText: String {
            var parts: [String] = []
            if isInactive {
                parts.append("Inactive \(inactiveDays)d")
            }
            if isAddicted {
                parts.append("Addiction -\(addictionMagnitude)")
            }
            return parts.joined(separator: " · ")
        }
    }

    private func flaggedEmployees(
        at now: Date,
        addictionThreshold: Int,
        inactiveThreshold: Int
    ) -> [FlaggedEmployee] {
        appState.companion.companyEmployees.compactMap { employee in
            let inactive = employee.inactiveDays(at: now)
            let addiction = employee.addictionMagnitude
            let isInactive = inactive >= inactiveThreshold
            let isAddicted = addiction >= addictionThreshold
            guard isInactive || isAddicted else { return nil }
            return FlaggedEmployee(
                employee: employee,
                inactiveDays: inactive,
                addictionMagnitude: addiction,
                isInactive: isInactive,
                isAddicted: isAddicted
            )
        }
        .sorted { lhs, rhs in
            if lhs.isInactive != rhs.isInactive { return lhs.isInactive }
            if lhs.inactiveDays != rhs.inactiveDays { return lhs.inactiveDays > rhs.inactiveDays }
            if lhs.addictionMagnitude != rhs.addictionMagnitude { return lhs.addictionMagnitude > rhs.addictionMagnitude }
            return lhs.employee.name.localizedCaseInsensitiveCompare(rhs.employee.name) == .orderedAscending
        }
    }

    // MARK: - Stock Health & Daily Income

    private var stockHealthSection: some View {
        let lowDaysThreshold = appState.alertPreferences.clampedCompanyLowStockDaysThreshold
        let sortedStock = appState.companion.companyStock.sorted { lhs, rhs in
            let leftDays = lhs.daysRemaining ?? .greatestFiniteMagnitude
            let rightDays = rhs.daysRemaining ?? .greatestFiniteMagnitude
            if leftDays != rightDays { return leftDays < rightDays }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return BoardSection("Stock health") {
            if let profile = appState.companion.companyProfile {
                ValueRow(
                    label: "Daily income",
                    value: TornFormatter.formatMoney(profile.dailyIncome),
                    detail: "\(TornFormatter.formatNumber(profile.dailyCustomers)) customers · \(profile.employeesHired)/\(profile.employeesCapacity) hired"
                )
            }

            if sortedStock.isEmpty {
                BoardEmptyState(
                    title: "No stock items",
                    detail: "Service companies or companies without stock inventory have no supply items to track."
                )
            } else {
                ForEach(sortedStock) { item in
                    let isLow = item.isLow(minimumDays: lowDaysThreshold)
                    let tone: Board.Tone = isLow ? .alert : (item.healthPercentage < 75 ? .counting : .ready)
                    let coverageText = stockCoverageLabel(for: item)
                    let detailText = item.onOrder > 0
                        ? "\(TornFormatter.formatNumber(item.inStock)) in stock · \(TornFormatter.formatNumber(item.onOrder)) on order"
                        : "\(TornFormatter.formatNumber(item.inStock)) in stock"

                    InteractiveBoardRow(
                        destinationCue: .externalLink,
                        accessibilityLabel: stockAccessibilityLabel(for: item, coverageText: coverageText),
                        accessibilityHint: "Opens company in Torn",
                        action: { openTorn(TornLink.company) }
                    ) {
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(item.name)
                                        .font(.boardStrong)
                                        .foregroundStyle(Board.ink)
                                        .lineLimit(1)
                                    Text(detailText)
                                        .font(.boardDetail)
                                        .foregroundStyle(Board.inkSecondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: Board.Space.s)
                                VStack(alignment: .trailing, spacing: 1) {
                                    Text("\(item.healthPercentage)%")
                                        .font(.figureValue)
                                        .foregroundStyle(isLow ? tone.ink : Board.ink)
                                        .lineLimit(1)
                                    Text(coverageText)
                                        .font(.boardDetail)
                                        .foregroundStyle(isLow ? tone.ink : Board.inkSecondary)
                                        .lineLimit(1)
                                }
                            }
                            ProgressLine(progress: Double(item.healthPercentage) / 100.0, color: tone.fill, height: 4)
                        }
                    }
                    .uiTestID("uitest.company.stock.\(item.name)")
                }
            }
        }
    }

    private func employeeAccessibilityLabel(for entry: FlaggedEmployee) -> String {
        var parts = [entry.employee.name]
        if !entry.employee.position.isEmpty {
            parts.append(entry.employee.position)
        }
        parts.append(entry.badgeText)
        if let relative = entry.employee.lastActionRelative, !relative.isEmpty {
            parts.append("last active \(relative)")
        }
        return parts.joined(separator: ", ")
    }

    private func stockAccessibilityLabel(for item: CompanyStockItem, coverageText: String) -> String {
        var parts = [
            item.name,
            "\(item.healthPercentage) percent",
            coverageText,
            "\(TornFormatter.formatNumber(item.inStock)) in stock",
        ]
        if item.onOrder > 0 {
            parts.append("\(TornFormatter.formatNumber(item.onOrder)) on order")
        }
        return parts.joined(separator: ", ")
    }

    private func stockCoverageLabel(for item: CompanyStockItem) -> String {
        if item.inStock <= 0 {
            return "Out of stock"
        }
        if let days = item.daysRemaining {
            return String(format: "%.1fd left", days)
        }
        return "No sales data"
    }
}

/// Leaf view for the 18:00 TCT daily company reset row so the next reset timestamp is cached
/// once per 24-hour cycle and `TimelineView` ticks on per-minute `CountdownSchedule` boundaries
/// instead of waking every second.
private struct DailyResetRow: View {
    let serverClock: ServerClock
    let leadMinutes: Int

    @State private var targetTimestamp: Int

    init(serverClock: ServerClock, leadMinutes: Int) {
        self.serverClock = serverClock
        self.leadMinutes = leadMinutes
        _targetTimestamp = State(
            initialValue: Self.nextResetTimestamp(after: Date(), serverClock: serverClock)
        )
    }

    var body: some View {
        TimelineView(
            CountdownSchedule(
                targetTimestamp: targetTimestamp,
                serverClock: serverClock,
                precision: .perMinute
            )
        ) { context in
            let serverNowUnix = serverClock.serverUnix(context.date)
            let rawRemaining = targetTimestamp - serverNowUnix
            let isExpired = rawRemaining <= 0
            let effectiveTarget = isExpired
                ? Self.nextResetTimestamp(after: context.date, serverClock: serverClock)
                : targetTimestamp
            let remaining = max(0, effectiveTarget - serverNowUnix)
            let countdown = Self.formattedCountdown(remainingSeconds: remaining)
            let inWindow = CompanyResetSchedule.isWithinPreResetWindow(
                remainingSeconds: remaining,
                leadMinutes: leadMinutes
            )
            let progress = min(max(1.0 - Double(remaining) / 86_400.0, 0), 1)

            CountdownRow(
                tone: inWindow ? .alert : .counting,
                title: "Company tick",
                detail: "18:00 TCT daily reset",
                value: countdown,
                progress: progress
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Daily company reset at 18:00 TCT, \(TornFormatter.spokenDuration(remaining)) remaining")
            .task(id: isExpired) {
                guard isExpired else { return }
                if effectiveTarget != targetTimestamp {
                    targetTimestamp = effectiveTarget
                }
            }
        }
        .onChange(of: serverClock) { _, newClock in
            let refreshed = Self.nextResetTimestamp(after: Date(), serverClock: newClock)
            if refreshed != targetTimestamp {
                targetTimestamp = refreshed
            }
        }
    }

    private static func nextResetTimestamp(after localDate: Date, serverClock: ServerClock) -> Int {
        let serverNow = serverClock.serverNow(localDate)
        return Int(CompanyResetSchedule.nextResetDate(after: serverNow).timeIntervalSince1970)
    }

    private static func formattedCountdown(remainingSeconds: Int) -> String {
        if remainingSeconds >= 60 {
            return TornFormatter.coarseDuration(remainingSeconds)
        }
        if remainingSeconds > 0 {
            return "< 1m"
        }
        return "0m"
    }
}
