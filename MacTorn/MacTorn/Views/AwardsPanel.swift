import SwiftUI

/// Native Torn-API Awards & Merits companion panel embedded inside `StatusView`.
/// Displays achieved honor/medal counts, unspent merits, up to 5 per-account pinned
/// goals, and a filterable/sortable Closest to Unlock list using MacTorn's opaque
/// dispatch-board design tokens.
struct AwardsPanel: View {
    static let scrollAnchorID = "status.awardsPanel"
    private static let upcomingRowCap = 8

    @Environment(AppState.self) private var app
    @State private var selectedCategory: AwardCategory = .all
    @State private var sortOrder: AwardSortOrder = .closest

    var body: some View {
        if app.companion.enabled.contains(.awards) {
            BoardSection(title: "Awards & Merits", trailing: { ModuleFreshness(feature: .awards) }) {
                ModuleIssues(feature: .awards)

                if let summary = app.companion.awardsSummary {
                    VStack(alignment: .leading, spacing: Board.Space.m) {
                        summaryStrip(summary)

                        if !summary.pinned.isEmpty {
                            pinnedGoalsSection(summary.pinned)
                        }

                        closestToUnlockSection(summary)

                        openTornAwardsLink
                    }
                    .padding(.top, Board.Space.s)
                } else {
                    BoardEmptyState(
                        title: "No awards data yet",
                        detail: "Honors, medals, and merit progress load on the next refresh."
                    )
                    openTornAwardsLink
                }
            }
            .id(Self.scrollAnchorID)
            .uiTestID("uitest.status.awardsPanel")
            .onChange(of: selectedCategory) { _, newCategory in
                app.companion.loadAwardCategoryDetailsIfNeeded(for: newCategory)
            }
        }
    }

    // MARK: - Summary Strip

    private func summaryStrip(_ summary: AwardsSummary) -> some View {
        let honorsText: String = {
            if let achieved = summary.achievedHonors {
                return "\(TornFormatter.formatNumber(achieved)) / \(TornFormatter.formatNumber(summary.totalHonors))"
            }
            return summary.totalHonors > 0 ? "— / \(TornFormatter.formatNumber(summary.totalHonors))" : "—"
        }()
        let medalsText: String = {
            if let achieved = summary.achievedMedals {
                return "\(TornFormatter.formatNumber(achieved)) / \(TornFormatter.formatNumber(summary.totalMedals))"
            }
            return summary.totalMedals > 0 ? "— / \(TornFormatter.formatNumber(summary.totalMedals))" : "—"
        }()

        return HStack(spacing: 0) {
            summaryMetricCell(
                value: honorsText,
                label: "Honors",
                valueColor: summary.hasHonorsStatus ? Board.ink : Board.inkSecondary,
                labelColor: Board.inkSecondary
            )

            Board.hairline.frame(width: 1)

            summaryMetricCell(
                value: medalsText,
                label: "Medals",
                valueColor: summary.hasMedalsStatus ? Board.ink : Board.inkSecondary,
                labelColor: Board.inkSecondary
            )

            Board.hairline.frame(width: 1)

            let meritsText = summary.unspentMerits.map { TornFormatter.formatNumber($0) } ?? "—"
            let hasUnspent = (summary.unspentMerits ?? 0) > 0
            summaryMetricCell(
                value: meritsText,
                label: summary.unspentMerits == nil ? "Merits" : "Unspent Merits",
                valueColor: hasUnspent ? Board.Tone.ready.ink : (summary.unspentMerits == nil ? Board.inkSecondary : Board.ink),
                labelColor: hasUnspent ? Board.Tone.ready.ink : Board.inkSecondary
            )
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.outline, lineWidth: 1)
        }
    }

    private func summaryMetricCell(
        value: String,
        label: String,
        valueColor: Color,
        labelColor: Color
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.figureValue)
                .foregroundStyle(valueColor)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Text(label)
                .font(.boardDetail)
                .foregroundStyle(labelColor)
                .lineLimit(1)
        }
        .padding(.horizontal, Board.Space.s)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(value)")
    }

    // MARK: - Pinned Goals

    private func pinnedGoalsSection(_ pinned: [PinnedAwardItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text("Pinned Goals")
                    .font(.boardDetail.weight(.semibold))
                    .foregroundStyle(Board.inkSecondary)
                Spacer(minLength: Board.Space.s)
                Text("\(app.companion.pinnedAwardIDs.count) / \(CompanionStore.maxPinnedAwards)")
                    .font(.boardDetail)
                    .monospacedDigit()
                    .foregroundStyle(Board.inkSecondary)
            }

            VStack(spacing: 0) {
                ForEach(Array(pinned.enumerated()), id: \.element.id) { index, pin in
                    pinnedRow(pin)
                    if index < pinned.count - 1 {
                        Board.hairline.frame(height: 1)
                    }
                }
            }
            .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.control))
            .overlay {
                RoundedRectangle(cornerRadius: Board.Radius.control)
                    .strokeBorder(Board.outline, lineWidth: 1)
            }
        }
    }

    @ViewBuilder
    private func pinnedRow(_ pin: PinnedAwardItem) -> some View {
        switch pin.state {
        case .tracking(let item):
            awardRow(item, isPinned: true, canPinMore: true)
        case .completed(let name):
            HStack(alignment: .center, spacing: 6) {
                unpinButton(for: pin.awardID, name: name)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.boardStrong)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    Text("Earned")
                        .font(.boardDetail)
                        .foregroundStyle(Board.Tone.ready.ink)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("100%")
                    .font(.figure(14))
                    .foregroundStyle(Board.Tone.ready.ink)
                    .lineLimit(1)
            }
            .padding(.horizontal, Board.Space.s)
            .padding(.vertical, 7)
            .accessibilityElement(children: .contain)
        case .unavailable(_, let reason):
            let name = pin.displayName
            HStack(alignment: .center, spacing: 6) {
                unpinButton(for: pin.awardID, name: name)
                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.boardStrong)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    Text(reason)
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text("—")
                    .font(.figure(14))
                    .foregroundStyle(Board.inkSecondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, Board.Space.s)
            .padding(.vertical, 7)
            .accessibilityElement(children: .contain)
        }
    }

    private func unpinButton(for awardID: AwardID, name: String) -> some View {
        Button {
            app.companion.togglePinnedAward(awardID)
        } label: {
            Image(systemName: "pin.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Board.accent)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Unpin \(name)")
        .help("Unpin goal")
    }

    // MARK: - Closest to Unlock

    private func closestToUnlockSection(_ summary: AwardsSummary) -> some View {
        let categories = summary.availableCategories
        let effectiveCategory = categories.contains(selectedCategory) ? selectedCategory : .all
        let pinnedSet = Set(app.companion.pinnedAwardIDs)
        let filtered = AwardsProgressEvaluator.filter(
            summary.upcoming,
            category: effectiveCategory,
            excluding: pinnedSet,
            sortOrder: sortOrder
        )
        let visible = Array(filtered.prefix(Self.upcomingRowCap))
        let canPinMore = app.companion.pinnedAwardIDs.count < CompanionStore.maxPinnedAwards

        return VStack(alignment: .leading, spacing: Board.Space.s) {
            HStack(alignment: .center, spacing: Board.Space.s) {
                Text("Closest to Unlock")
                    .font(.boardDetail.weight(.semibold))
                    .foregroundStyle(Board.inkSecondary)
                Spacer(minLength: Board.Space.s)
                Button {
                    sortOrder = sortOrder.toggled
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.arrow.down")
                            .font(.system(size: 9, weight: .semibold))
                            .accessibilityHidden(true)
                        Text(sortOrder.title)
                            .font(.boardDetail.weight(.medium))
                    }
                    .foregroundStyle(Board.ink)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.small))
                    .overlay {
                        RoundedRectangle(cornerRadius: Board.Radius.small)
                            .strokeBorder(Board.outline, lineWidth: 1)
                    }
                    .contentShape(RoundedRectangle(cornerRadius: Board.Radius.small))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Sort upcoming awards: \(sortOrder.title)")
                .accessibilityHint("Switches between Closest completion and Rarity sorting")
            }

            if categories.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Board.Space.xs) {
                        ForEach(categories) { category in
                            categoryPill(category, isSelected: effectiveCategory == category)
                        }
                    }
                }
            }

            if !summary.hasHonorsStatus && !summary.hasMedalsStatus && !summary.hasAuthoritativeProgress {
                BoardEmptyState(
                    title: "Awards status unavailable",
                    detail: "Grant honors or medals access on your Torn API key to track upcoming awards."
                )
            } else if !summary.hasProgressCounters {
                BoardEmptyState(
                    title: "Progress counters unavailable",
                    detail: "Grant personalstats access on your Torn API key to see live completion bars."
                )
            } else if visible.isEmpty {
                BoardEmptyState(title: "No upcoming awards in this category")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(visible.enumerated()), id: \.element.id) { index, item in
                        awardRow(item, isPinned: false, canPinMore: canPinMore)
                        if index < visible.count - 1 {
                            Board.hairline.frame(height: 1)
                        }
                    }
                }
                .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.control))
                .overlay {
                    RoundedRectangle(cornerRadius: Board.Radius.control)
                        .strokeBorder(Board.outline, lineWidth: 1)
                }
            }
        }
    }

    private func categoryPill(_ category: AwardCategory, isSelected: Bool) -> some View {
        Button {
            selectedCategory = category
        } label: {
            Text(category.title)
                .font(.boardDetail.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Board.onAccent : Board.inkSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    isSelected ? Board.accent : Board.well,
                    in: RoundedRectangle(cornerRadius: Board.Radius.small)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: Board.Radius.small)
                        .strokeBorder(isSelected ? Board.accent : Board.outline, lineWidth: 1)
                }
                .contentShape(RoundedRectangle(cornerRadius: Board.Radius.small))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Filter by \(category.title)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    // MARK: - Award Row

    private func awardRow(_ item: AwardProgressItem, isPinned: Bool, canPinMore: Bool) -> some View {
        let pinDisabled = !isPinned && !canPinMore
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 6) {
                Button {
                    app.companion.togglePinnedAward(item.awardID)
                } label: {
                    Image(systemName: isPinned ? "pin.fill" : "pin")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isPinned ? Board.accent : Board.inkSecondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(pinDisabled)
                .opacity(pinDisabled ? 0.35 : 1)
                .accessibilityLabel(isPinned ? "Unpin \(item.name)" : "Pin \(item.name)")
                .help(isPinned ? "Unpin goal" : (pinDisabled ? "Maximum \(CompanionStore.maxPinnedAwards) pinned goals reached" : "Pin goal"))

                VStack(alignment: .leading, spacing: 1) {
                    Text(item.name)
                        .font(.boardStrong)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    if isPinned {
                        Text(item.formattedProgressDetail)
                            .font(.boardDetail)
                            .monospacedDigit()
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(item.percentComplete)%")
                        .font(.figure(14))
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)
                    if !isPinned, let rarity = item.formattedRarity {
                        Text(rarity)
                            .font(.boardDetail)
                            .monospacedDigit()
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
                .fixedSize()
            }

            ProgressLine(progress: item.progress, color: Board.accent, height: 4)
        }
        .padding(.horizontal, Board.Space.s)
        .padding(.vertical, 7)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Footer Link

    private var openTornAwardsLink: some View {
        HStack {
            Spacer(minLength: 0)
            Button {
                BrowserManager.shared.open(TornLink.awards)
            } label: {
                HStack(spacing: 4) {
                    Text("Open Torn Awards")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 9, weight: .semibold))
                        .accessibilityHidden(true)
                }
                .font(.boardDetail.weight(.medium))
                .foregroundStyle(Board.inkSecondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Torn Awards")
            .accessibilityHint("Opens Torn awards page in your browser")
            Spacer(minLength: 0)
        }
        .padding(.top, 2)
    }
}
