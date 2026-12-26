import SwiftUI

struct BackupRestoreSettingsSection: View {
    static let importPreviewAnchorID = "settings.backup.importPreview"

    @Bindable var coordinator: SettingsCoordinator
    var isFirstRun: Bool = false

    private let previewColumns = [
        GridItem(.flexible(), spacing: 14),
        GridItem(.flexible(), spacing: 14),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Save or restore preferences, watchlists, alerts, stakeouts, and quick links as a JSON file. Your API key stays in the macOS Keychain.")
                .font(.boardCaption)
                .foregroundStyle(Board.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.bottom, 10)

            HStack(spacing: 8) {
                if !isFirstRun {
                    Button {
                        Task { await coordinator.exportSettings() }
                    } label: {
                        if coordinator.activeBackupOperation == .exporting {
                            HStack(spacing: 5) {
                                ProgressView()
                                    .controlSize(.small)
                                Text("Exporting…")
                            }
                        } else {
                            Text("Export Settings…")
                        }
                    }
                    .buttonStyle(.boardFill)
                    .disabled(coordinator.isBackupControlsDisabled)
                    .uiTestID("uitest.backup.export")
                }

                Button("Import Settings…") {
                    coordinator.chooseBackupFileForImport()
                }
                .buttonStyle(.boardFill)
                .disabled(coordinator.isBackupControlsDisabled)
                .uiTestID("uitest.backup.import")
            }

            BoardDisclosure(item: coordinator.pendingBackupImport) { preview in
                importPreviewCard(preview)
                    .padding(.top, 10)
                    .id(Self.importPreviewAnchorID)
            }

            BoardDisclosure(item: coordinator.backupNotice) { notice in
                BoardNotice(
                    tone: notice.kind == .success ? .ready : .alert,
                    message: notice.message,
                    detail: notice.detail
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
                .uiTestID(notice.kind == .success ? "uitest.backup.successNotice" : "uitest.backup.errorNotice")
            }
        }
        .padding(.top, Board.Space.m)
        .onChange(of: coordinator.backupNotice) { _, newNotice in
            guard let newNotice else { return }
            let announcement = [newNotice.message, newNotice.detail]
                .compactMap { $0 }
                .joined(separator: " ")
            AccessibilityNotification.Announcement(announcement).post()
        }
        .onChange(of: coordinator.pendingBackupImport) { oldPreview, newPreview in
            if let newPreview {
                AccessibilityNotification.Announcement(
                    "Ready to import \(newPreview.fileName). Review the preview and choose Replace Settings or Cancel."
                ).post()
            } else if oldPreview != nil, coordinator.backupNotice == nil {
                AccessibilityNotification.Announcement("Backup import canceled.").post()
            }
        }
    }

    private func importPreviewCard(_ preview: SettingsBackupImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Ready to import: \(preview.fileName)")
                    .font(.boardStrong)
                    .foregroundStyle(Board.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Text("Schema v\(preview.snapshot.schemaVersion) · App \(preview.snapshot.appVersion) · \(preview.formattedFileSize)")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .monospacedDigit()

                Text("Exported \(preview.formattedExportedAt)")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
            }

            Board.hairline.frame(height: 1)

            LazyVGrid(columns: previewColumns, spacing: 4) {
                previewCountCell("Preferences", count: preview.summary.preferencesCount)
                previewCountCell("Alert rules", count: preview.summary.alertRulesCount)
                previewCountCell("Watchlist", count: preview.summary.watchlistCount)
                previewCountCell("Stakeouts", count: preview.summary.stakeoutCount)
                previewCountCell("Foreign stocks", count: preview.summary.foreignStockRuleCount)
                previewCountCell("Forum threads", count: preview.summary.forumThreadCount)
                previewCountCell("Stock alerts", count: preview.summary.stockPriceAlertCount)
                previewCountCell("Quick links", count: preview.summary.quickLinksCount)
            }

            Board.hairline.frame(height: 1)

            if !preview.optInFeaturesSwitchedOn.isEmpty {
                HStack(spacing: 6) {
                    StateDot(tone: .alert)
                    Text("Switches on: \(preview.optInFeaturesSwitchedOn.joined(separator: ", "))")
                        .font(.boardDetail.weight(.semibold))
                        .foregroundStyle(Board.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .uiTestID("uitest.backup.optInFeatures")
            }

            if !preview.keptSectionNames.isEmpty {
                Text("Not in this file, kept as is: \(preview.keptSectionNames.joined(separator: ", ")).")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 6) {
                StateDot(tone: .ready)
                Text("API key in Keychain will not be changed.")
                    .font(.boardDetail)
                    .foregroundStyle(Board.Tone.ready.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isFirstRun && preview.summary.stockPriceAlertCount > 0 {
                HStack(spacing: 6) {
                    StateDot(tone: .idle)
                    Text("Stock price alerts (\(preview.summary.stockPriceAlertCount)) will apply after you save your API key.")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .uiTestID("uitest.backup.deferredStockAlerts")
            }

            HStack(spacing: 8) {
                Button("Cancel") {
                    coordinator.cancelPendingBackupImport()
                }
                .buttonStyle(.boardFill)
                .disabled(coordinator.isBackupOperationInFlight)
                .uiTestID("uitest.backup.cancelImport")

                Button {
                    Task { await coordinator.confirmPendingBackupImport() }
                } label: {
                    if coordinator.activeBackupOperation == .restoring {
                        HStack(spacing: 5) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Restoring…")
                        }
                    } else {
                        Text("Replace Settings")
                    }
                }
                .buttonStyle(BoardButtonStyle(kind: .primary, fillsWidth: true))
                .disabled(coordinator.isBackupControlsDisabled)
                .uiTestID("uitest.backup.confirmImport")
            }
            .padding(.top, 2)
        }
        .padding(10)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.outline, lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .uiTestID("uitest.backup.preview")
    }

    private func previewCountCell(_ label: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(label):")
                .font(.boardDetail)
                .foregroundStyle(Board.inkSecondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(TornFormatter.formatNumber(count))
                .font(.boardDetail.weight(.semibold))
                .foregroundStyle(Board.ink)
                .monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label): \(count)")
    }
}
