import AppKit
import SwiftUI

struct NotificationsSettingsSection: View {
    @Environment(AppState.self) private var appState
    @Environment(AppNavigationState.self) private var navigation: AppNavigationState?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var coordinator: SettingsCoordinator
    @State private var clockRevision: UInt = 0

    var body: some View {
        @Bindable var appState = appState
        VStack(alignment: .leading, spacing: 0) {
            notificationPermissionBanner

            SwitchRow(
                title: "Enable alerts",
                detail: "Pause all MacTorn notifications without losing your settings below.",
                isOn: $appState.alertPreferences.masterEnabled
            )
            .uiTestID("uitest.alerts.master")

            VStack(alignment: .leading, spacing: 0) {
                alertGroupHeading("Quiet hours & pause")
                quietHoursAndPauseGroup(
                    quietHoursEnabled: $appState.alertPreferences.quietHoursEnabled,
                    quietHoursStartMinutes: $appState.alertPreferences.quietHoursStartMinutes,
                    quietHoursEndMinutes: $appState.alertPreferences.quietHoursEndMinutes,
                    allowCriticalAlerts: $appState.alertPreferences.allowCriticalAlertsDuringQuietHours
                )

                alertSoundRow(sound: $appState.alertPreferences.sound)
                bannerActionsGroup(snoozeDuration: $appState.alertPreferences.bannerSnoozeDuration)

                alertGroupHeading("Inbox")
                SwitchRow(
                    title: "New messages",
                    detail: "Alert when unread message count increases.",
                    isOn: $appState.alertPreferences.newMessagesEnabled
                )
                .uiTestID("uitest.alerts.newMessages")
                SwitchRow(
                    title: "New events",
                    detail: "Alert when unread event count increases.",
                    isOn: $appState.alertPreferences.newEventsEnabled
                )
                .uiTestID("uitest.alerts.newEvents")

                alertGroupHeading("Bars")
                ForEach(appState.notificationRules) { rule in
                    barRuleRow(rule)
                }

                alertGroupHeading("Cooldowns & status")
                cooldownsAndReleaseGroup(
                    drugReadyEnabled: $appState.alertPreferences.drugReadyEnabled,
                    drugReadyLeadSeconds: $appState.alertPreferences.drugReadyLeadSeconds,
                    medicalReadyEnabled: $appState.alertPreferences.medicalReadyEnabled,
                    medicalReadyLeadSeconds: $appState.alertPreferences.medicalReadyLeadSeconds,
                    boosterReadyEnabled: $appState.alertPreferences.boosterReadyEnabled,
                    boosterReadyLeadSeconds: $appState.alertPreferences.boosterReadyLeadSeconds,
                    releasedEnabled: $appState.alertPreferences.releasedEnabled,
                    releasedLeadSeconds: $appState.alertPreferences.releasedLeadSeconds
                )
                SwitchRow(
                    title: "Landed",
                    detail: "When a flight arrives.",
                    isOn: $appState.alertPreferences.landedEnabled
                )
                SwitchRow(title: "OC ready", isOn: $appState.alertPreferences.ocReadyEnabled)
                SwitchRow(
                    title: "OC missing item",
                    detail: "When your OC slot lacks a required item.",
                    isOn: $appState.alertPreferences.ocMissingItemEnabled
                )
                SwitchRow(
                    title: "OC idle",
                    detail: "When you are not in an active OC.",
                    isOn: $appState.alertPreferences.ocIdleEnabled
                )
                SwitchRow(title: "Virus ready", isOn: $appState.alertPreferences.virusReadyEnabled)
                SwitchRow(title: "City Bank ready", isOn: $appState.alertPreferences.cityBankReadyEnabled)
                SwitchRow(title: "Education complete", isOn: $appState.alertPreferences.educationCompleteEnabled)
                SwitchRow(title: "Race finished", isOn: $appState.alertPreferences.raceFinishedEnabled)
                SwitchRow(
                    title: "Racing idle",
                    detail: "When you are not in an active race.",
                    isOn: $appState.alertPreferences.racingIdleEnabled
                )
                SwitchRow(title: "Bounty on you", isOn: $appState.alertPreferences.bountyOnMeEnabled)
                foreignStockRestocksRow(
                    isOn: $appState.alertPreferences.foreignStockRestockEnabled
                )
                SwitchRow(
                    title: "Player stakeouts",
                    detail: "When a watched player becomes okay, lands, or comes online.",
                    isOn: $appState.alertPreferences.stakeoutEnabled
                )

                alertGroupHeading("Property rent")
                propertyRentGroup(
                    propertyRentExpiringEnabled: $appState.alertPreferences.propertyRentExpiringEnabled,
                    propertyRentLeadDays: $appState.alertPreferences.propertyRentLeadDays,
                    propertyRentIncludeTenants: $appState.alertPreferences.propertyRentIncludeTenants
                )

                alertGroupHeading("Missions")
                missionsGroup(
                    missionExpiringEnabled: $appState.alertPreferences.missionExpiringEnabled,
                    missionExpiringLeadHours: $appState.alertPreferences.missionExpiringLeadHours,
                    missionContractLimitEnabled: $appState.alertPreferences.missionContractLimitEnabled,
                    missionRewardExpiringEnabled: $appState.alertPreferences.missionRewardExpiringEnabled
                )

                alertGroupHeading("Daily refills")
                dailyRefillsGroup(
                    refillReminderEnabled: $appState.alertPreferences.refillReminderEnabled,
                    refillEnergyEnabled: $appState.alertPreferences.refillEnergyEnabled,
                    refillNerveEnabled: $appState.alertPreferences.refillNerveEnabled,
                    refillTokenEnabled: $appState.alertPreferences.refillTokenEnabled,
                    refillReminderHourTCT: $appState.alertPreferences.refillReminderHourTCT
                )

                alertGroupHeading("Chain watcher")
                chainWatcherGroup(
                    chainExpiringEnabled: $appState.alertPreferences.chainExpiringEnabled,
                    chainSound: $appState.alertPreferences.chainSound
                )

                alertGroupHeading("Ranked war")
                rankedWarGroup(
                    rankedWarAlertsEnabled: $appState.alertPreferences.rankedWarAlertsEnabled,
                    rankedWarLeadMinutes: $appState.alertPreferences.rankedWarLeadMinutes,
                    rankedWarStartAlertEnabled: $appState.alertPreferences.rankedWarStartAlertEnabled,
                    rankedWarSound: $appState.alertPreferences.rankedWarSound
                )

                alertGroupHeading("NPC loot")
                npcLootGroup(
                    level4Enabled: $appState.alertPreferences.npcLootLevel4Enabled,
                    level5Enabled: $appState.alertPreferences.npcLootLevel5Enabled,
                    lootRangersEnabled: $appState.alertPreferences.lootRangersEnabled,
                    leadMinutes: $appState.alertPreferences.npcLootLeadMinutes
                )

                alertGroupHeading("Company (18:00 TCT reset)")
                companyResetGroup(
                    addictionEnabled: $appState.alertPreferences.companyAddictionAlertEnabled,
                    addictionThreshold: $appState.alertPreferences.companyAddictionThreshold,
                    inactiveEnabled: $appState.alertPreferences.companyInactiveEmployeesAlertEnabled,
                    inactiveDaysThreshold: $appState.alertPreferences.companyInactiveDaysThreshold,
                    lowStockEnabled: $appState.alertPreferences.companyLowStockAlertEnabled,
                    lowStockDaysThreshold: $appState.alertPreferences.companyLowStockDaysThreshold,
                    leadMinutes: $appState.alertPreferences.companyResetLeadMinutes
                )

                SettingChoiceRow(
                    title: "Before landing",
                    detail: "Scheduled reminders while flying."
                ) {
                    LandingAlertChips()
                }

                alertGroupHeading("Torn calendar")
                calendarEventsGroup(
                    calendarEventEnabled: $appState.alertPreferences.calendarEventEnabled,
                    calendarEventLeadMinutes: $appState.alertPreferences.calendarEventLeadMinutes
                )

                alertGroupHeading("Watchers & modules")
                BoardRow {
                    HStack(alignment: .firstTextBaseline, spacing: Board.Space.s) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Forum category watch")
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                            Text("Configure category monitoring and paste Torn forum URLs in the Forums tab.")
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let navigation {
                            Spacer(minLength: Board.Space.s)
                            Button("Forums") {
                                navigation.select(.forums)
                            }
                            .buttonStyle(.boardInline)
                            .accessibilityLabel("Open Forums tab to configure category watch")
                        }
                    }
                }

                ForEach(CompanionStore.Feature.allCases.filter(\.canAlert), id: \.self) { feature in
                    companionAlertRow(for: feature)
                }
            }
            .disabled(!appState.alertPreferences.masterEnabled)
            .opacity(appState.alertPreferences.masterEnabled ? 1 : 0.55)
        }
        .task {
            await coordinator.refreshNotificationAuthStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await coordinator.refreshNotificationAuthStatus() }
        }
    }

    @ViewBuilder
    private var notificationPermissionBanner: some View {
        switch coordinator.notificationAuthStatus {
        case "not requested":
            BoardNotice(
                tone: .counting,
                message: "Notifications not enabled"
            ) {
                Button("Enable Notifications") {
                    Task { await coordinator.requestNotificationPermission() }
                }
                .buttonStyle(.board(.counting, fillsWidth: false))
            }
            .padding(.top, Board.Space.m)
            .padding(.bottom, Board.Space.s)
            .uiTestID("uitest.alerts.permissionBanner")
        case "denied":
            BoardNotice(
                tone: .alert,
                message: "macOS notifications are off"
            ) {
                Button("Open System Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.board(.alert, fillsWidth: false))
            }
            .padding(.top, Board.Space.m)
            .padding(.bottom, Board.Space.s)
            .uiTestID("uitest.alerts.permissionBanner")
        default:
            EmptyView()
        }
    }

    private func quietHoursAndPauseGroup(
        quietHoursEnabled: Binding<Bool>,
        quietHoursStartMinutes: Binding<Int>,
        quietHoursEndMinutes: Binding<Int>,
        allowCriticalAlerts: Binding<Bool>
    ) -> some View {
        let startTimeBinding = Binding<Date>(
            get: {
                AlertSuppressionEvaluator.localDate(
                    forMinutesOfDay: quietHoursStartMinutes.wrappedValue,
                    on: appState.notifications.time.now,
                    calendar: appState.notifications.calendar
                )
            },
            set: { newDate in
                quietHoursStartMinutes.wrappedValue = AlertSuppressionEvaluator.minutesOfDay(
                    for: newDate,
                    calendar: appState.notifications.calendar
                )
            }
        )
        let endTimeBinding = Binding<Date>(
            get: {
                AlertSuppressionEvaluator.localDate(
                    forMinutesOfDay: quietHoursEndMinutes.wrappedValue,
                    on: appState.notifications.time.now,
                    calendar: appState.notifications.calendar
                )
            },
            set: { newDate in
                quietHoursEndMinutes.wrappedValue = AlertSuppressionEvaluator.minutesOfDay(
                    for: newDate,
                    calendar: appState.notifications.calendar
                )
            }
        )

        return VStack(alignment: .leading, spacing: 0) {
            BoardRow {
                TimelineView(
                    AlertSuppressionSchedule(
                        preferences: appState.notifications.alertPreferences,
                        calendar: appState.notifications.calendar,
                        clockRevision: clockRevision
                    )
                ) { context in
                    let state = appState.notifications.suppressionState(at: context.date)

                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: Board.Space.s) {
                            Text("Pause alerts")
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)

                            Spacer(minLength: Board.Space.s)

                            switch state {
                            case .temporaryMute:
                                if let statusText = state.statusText() {
                                    Text(statusText)
                                        .font(.boardDetail.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Board.Tone.counting.ink)
                                        .accessibilityLabel(state.accessibilityStatusLabel())
                                }

                                Button("Resume") {
                                    appState.resumeAlerts()
                                }
                                .buttonStyle(.boardInline)
                                .accessibilityLabel("Resume alerts")
                                .accessibilityHint("End temporary mute immediately")
                                .uiTestID("uitest.alerts.resumeMute")
                            case .quietHours:
                                if let statusText = state.statusText() {
                                    Text(statusText)
                                        .font(.boardDetail.weight(.medium))
                                        .monospacedDigit()
                                        .foregroundStyle(Board.Tone.counting.ink)
                                        .accessibilityLabel(state.accessibilityStatusLabel())
                                }
                            case .active, .masterDisabled:
                                EmptyView()
                            }
                        }

                        HStack(spacing: 4) {
                            ForEach(QuickMutePreset.allCases) { preset in
                                Button {
                                    appState.muteAlerts(for: preset)
                                } label: {
                                    Text(preset.chipTitle)
                                        .font(.boardCaption.weight(.medium))
                                        .lineLimit(1)
                                        .foregroundStyle(Board.inkSecondary)
                                        .padding(.horizontal, 9)
                                        .frame(minHeight: 28)
                                        .background(Color.clear, in: RoundedRectangle(cornerRadius: Board.Radius.control))
                                        .overlay {
                                            RoundedRectangle(cornerRadius: Board.Radius.control)
                                                .strokeBorder(Board.outline, lineWidth: 1)
                                        }
                                        .contentShape(RoundedRectangle(cornerRadius: Board.Radius.control))
                                }
                                .buttonStyle(.plain)
                                .fixedSize(horizontal: true, vertical: false)
                                .accessibilityLabel(preset.accessibilityLabel)
                                .accessibilityHint("Temporarily pause notifications")
                                .uiTestID("uitest.alerts.quickMute.\(preset.rawValue)")
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Quick mute durations")
                    }
                }
                .refreshAlertSuppressionScheduleOnClockChanges($clockRevision)
            }

            SwitchRow(
                title: "Quiet hours",
                detail: "Daily schedule in local time (same-day or overnight)",
                isOn: quietHoursEnabled
            )
            .uiTestID("uitest.alerts.quietHours")

            BoardRow {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: Board.Space.s) {
                        DatePicker(
                            "Start time",
                            selection: startTimeBinding,
                            displayedComponents: .hourAndMinute
                        )
                        .datePickerStyle(.field)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Quiet hours start time")
                        .accessibilityHint("Local time when daily quiet hours begin")
                        .uiTestID("uitest.alerts.quietHoursStart")

                        Text("to")
                            .font(.boardCaption)
                            .foregroundStyle(Board.inkSecondary)

                        DatePicker(
                            "End time",
                            selection: endTimeBinding,
                            displayedComponents: .hourAndMinute
                        )
                        .datePickerStyle(.field)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Quiet hours end time")
                        .accessibilityHint("Local time when daily quiet hours end")
                        .uiTestID("uitest.alerts.quietHoursEnd")

                        Spacer(minLength: 0)
                    }

                    if quietHoursEnabled.wrappedValue
                        && AlertPreferences.normalizedMinutesOfDay(quietHoursStartMinutes.wrappedValue)
                            == AlertPreferences.normalizedMinutesOfDay(quietHoursEndMinutes.wrappedValue) {
                        BoardNotice(
                            tone: .counting,
                            message: "Start and end times match; quiet hours are inactive."
                        )
                    }
                }
            }
            .disabled(!quietHoursEnabled.wrappedValue)
            .opacity(quietHoursEnabled.wrappedValue ? 1 : 0.55)

            SwitchRow(
                title: "Allow critical alerts",
                detail: "Bypass quiet hours and temporary mutes for Chain expiring, Landing, Travel approaching, and Bounty on you.",
                isOn: allowCriticalAlerts
            )
            .uiTestID("uitest.alerts.allowCriticalAlerts")
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func alertSoundRow(sound: Binding<NotificationSound>) -> some View {
        BoardRow {
            HStack(spacing: Board.Space.s) {
                Text("Alert sound")
                    .font(.boardBody)
                    .foregroundStyle(Board.ink)
                Spacer(minLength: Board.Space.s)
                Picker("Alert sound", selection: sound) {
                    ForEach(NotificationSound.allCases, id: \.self) { option in
                        Text(option.displayName).tag(option)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .fixedSize()
                .accessibilityLabel("Alert sound")

                IconButton(systemImage: "speaker.wave.2", label: "Preview alert sound") {
                    appState.notifier.play(appState.alertPreferences.sound)
                }
                .disabled(appState.alertPreferences.sound == .none)
            }
        }
    }

    private func cooldownsAndReleaseGroup(
        drugReadyEnabled: Binding<Bool>,
        drugReadyLeadSeconds: Binding<Int>,
        medicalReadyEnabled: Binding<Bool>,
        medicalReadyLeadSeconds: Binding<Int>,
        boosterReadyEnabled: Binding<Bool>,
        boosterReadyLeadSeconds: Binding<Int>,
        releasedEnabled: Binding<Bool>,
        releasedLeadSeconds: Binding<Int>
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            BoardRow {
                cooldownOrReleaseAlertRow(
                    title: "Drug ready",
                    detail: nil,
                    isOn: drugReadyEnabled,
                    leadSeconds: drugReadyLeadSeconds,
                    selectedLeadSeconds: appState.alertPreferences.effectiveDrugReadyLeadSeconds,
                    options: AlertPreferences.cooldownLeadSecondOptions,
                    uiTestID: "uitest.alerts.drugReady"
                )
            }

            BoardRow {
                cooldownOrReleaseAlertRow(
                    title: "Medical ready",
                    detail: nil,
                    isOn: medicalReadyEnabled,
                    leadSeconds: medicalReadyLeadSeconds,
                    selectedLeadSeconds: appState.alertPreferences.effectiveMedicalReadyLeadSeconds,
                    options: AlertPreferences.cooldownLeadSecondOptions,
                    uiTestID: "uitest.alerts.medicalReady"
                )
            }

            BoardRow {
                cooldownOrReleaseAlertRow(
                    title: "Booster ready",
                    detail: nil,
                    isOn: boosterReadyEnabled,
                    leadSeconds: boosterReadyLeadSeconds,
                    selectedLeadSeconds: appState.alertPreferences.effectiveBoosterReadyLeadSeconds,
                    options: AlertPreferences.cooldownLeadSecondOptions,
                    uiTestID: "uitest.alerts.boosterReady"
                )
            }

            cooldownOrReleaseAlertRow(
                title: "Released",
                detail: "When hospital or jail ends.",
                isOn: releasedEnabled,
                leadSeconds: releasedLeadSeconds,
                selectedLeadSeconds: appState.alertPreferences.effectiveReleasedLeadSeconds,
                options: AlertPreferences.releaseLeadSecondOptions,
                uiTestID: "uitest.alerts.released"
            )
            .padding(.vertical, 8)
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func cooldownOrReleaseAlertRow(
        title: String,
        detail: String?,
        isOn: Binding<Bool>,
        leadSeconds: Binding<Int>,
        selectedLeadSeconds: Int,
        options: [Int],
        uiTestID: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: isOn) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)
                    if let detail {
                        Text(detail)
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .uiTestID(uiTestID)

            HStack(spacing: Board.Space.s) {
                Text("Warn before")
                    .font(.boardDetail)
                    .foregroundStyle(Board.inkSecondary)
                    .fixedSize(horizontal: true, vertical: false)

                HStack(spacing: 4) {
                    ForEach(options, id: \.self) { seconds in
                        ToggleChip(
                            title: AlertPreferences.leadTimeShortLabel(seconds),
                            isOn: Binding(
                                get: { selectedLeadSeconds == seconds },
                                set: { isSelected in
                                    if isSelected {
                                        leadSeconds.wrappedValue = seconds
                                    }
                                }
                            )
                        )
                        .accessibilityLabel(
                            seconds == 0
                                ? "\(title) advance warning off"
                                : "Warn \(AlertPreferences.leadTimeSpokenLabel(seconds)) before \(title.lowercased())"
                        )
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(title) advance warning lead time")
            }
            .disabled(!isOn.wrappedValue)
            .opacity(isOn.wrappedValue ? 1 : 0.55)
        }
    }

    private func propertyRentGroup(
        propertyRentExpiringEnabled: Binding<Bool>,
        propertyRentLeadDays: Binding<Int>,
        propertyRentIncludeTenants: Binding<Bool>
    ) -> some View {
        let leadDaysSelection = Binding<Int>(
            get: { appState.alertPreferences.effectivePropertyRentLeadDays },
            set: { propertyRentLeadDays.wrappedValue = $0 }
        )

        return VStack(alignment: .leading, spacing: 0) {
            SwitchRow(
                title: "Property rent expiring",
                detail: "Send a macOS banner before a rented property lease lapses.",
                isOn: propertyRentExpiringEnabled
            )
            .uiTestID("uitest.alerts.propertyRentExpiring")

            SettingChoiceRow(
                title: "Warn before expiry",
                detail: "Applies to macOS banners and Next Up."
            ) {
                Picker("Warn before expiry", selection: leadDaysSelection) {
                    ForEach(AlertPreferences.propertyRentLeadDayOptions, id: \.self) { days in
                        Text("\(days)d")
                            .accessibilityLabel("Warn \(days) \(days == 1 ? "day" : "days") before expiry")
                            .tag(days)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Property rent warning lead time")
                .uiTestID("uitest.alerts.propertyRentLeadDays")
            }

            SwitchRow(
                title: "Include rented-out properties",
                detail: "Show tenant leases nearing expiry in banners and Next Up.",
                isOn: propertyRentIncludeTenants
            )
            .uiTestID("uitest.alerts.propertyRentIncludeTenants")
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func missionsGroup(
        missionExpiringEnabled: Binding<Bool>,
        missionExpiringLeadHours: Binding<[Int]>,
        missionContractLimitEnabled: Binding<Bool>,
        missionRewardExpiringEnabled: Binding<Bool>
    ) -> some View {
        let selectedHours = appState.alertPreferences.effectiveMissionExpiringLeadHours

        return VStack(alignment: .leading, spacing: 0) {
            SwitchRow(
                title: "Mission contract expiring",
                detail: "Send a macOS banner before an accepted mission contract expires.",
                isOn: missionExpiringEnabled
            )
            .uiTestID("uitest.alerts.missionExpiring")

            VStack(alignment: .leading, spacing: Board.Space.xs) {
                SettingChoiceRow(
                    title: "Warn before expiry",
                    detail: "Select one or more countdown checkpoints."
                ) {
                    HStack(spacing: Board.Space.xs) {
                        ForEach(AlertPreferences.missionExpiringLeadHourOptions, id: \.self) { hours in
                            ToggleChip(
                                title: "\(hours)h",
                                isOn: Binding(
                                    get: { selectedHours.contains(hours) },
                                    set: { isSelected in
                                        var updated = Set(selectedHours)
                                        if isSelected {
                                            updated.insert(hours)
                                        } else {
                                            updated.remove(hours)
                                        }
                                        missionExpiringLeadHours.wrappedValue =
                                            AlertPreferences.validatedMissionExpiringLeadHours(Array(updated))
                                    }
                                )
                            )
                            .accessibilityLabel("Warn \(hours) \(hours == 1 ? "hour" : "hours") before mission expiry")
                            .uiTestID("uitest.alerts.missionExpiringLeadHours.\(hours)")
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Mission expiry warning checkpoints")
                }

                if missionExpiringEnabled.wrappedValue && selectedHours.isEmpty {
                    BoardNotice(
                        tone: .counting,
                        message: "Select at least one checkpoint, mission expiry alerts are inactive."
                    )
                    .padding(.bottom, Board.Space.xs)
                }
            }
            .disabled(!missionExpiringEnabled.wrappedValue)
            .opacity(missionExpiringEnabled.wrappedValue ? 1 : 0.55)

            SwitchRow(
                title: "Contract limit reached",
                detail: "Warn once per day when a mission giver reaches 3 open contracts.",
                isOn: missionContractLimitEnabled
            )
            .uiTestID("uitest.alerts.missionContractLimit")

            SwitchRow(
                title: "Mission Reward expiring",
                detail: "Warn when a Mission Reward offer expires within 24 hours.",
                isOn: missionRewardExpiringEnabled
            )
            .uiTestID("uitest.alerts.missionRewardExpiring")
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func bannerActionsGroup(
        snoozeDuration: Binding<BannerSnoozeDuration>
    ) -> some View {
        SettingChoiceRow(
            title: "Banner snooze duration",
            detail: "Choose Options on a macOS banner to open MacTorn or snooze it."
        ) {
            Picker("Banner snooze duration", selection: snoozeDuration) {
                ForEach(BannerSnoozeDuration.allCases) { duration in
                    Text(duration.shortTitle)
                        .accessibilityLabel(duration.displayName)
                        .tag(duration)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .accessibilityLabel("Banner snooze duration")
            .accessibilityHint("Choose how long snoozed notification banners wait before reappearing")
            .uiTestID("uitest.alerts.bannerSnoozeDuration")
        }
    }

    private func dailyRefillsGroup(
        refillReminderEnabled: Binding<Bool>,
        refillEnergyEnabled: Binding<Bool>,
        refillNerveEnabled: Binding<Bool>,
        refillTokenEnabled: Binding<Bool>,
        refillReminderHourTCT: Binding<Int>
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SwitchRow(
                title: "Refill reminder",
                detail: "Remind before 00:00 TCT reset if selected refills are unclaimed.",
                isOn: refillReminderEnabled
            )
            .uiTestID("uitest.alerts.refillReminder")

            VStack(alignment: .leading, spacing: 0) {
                BoardRow {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Track refills")
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)

                        HStack(spacing: 4) {
                            ToggleChip(title: "Energy", isOn: refillEnergyEnabled)
                                .accessibilityLabel("Track Energy refill")
                            ToggleChip(title: "Nerve", isOn: refillNerveEnabled)
                                .accessibilityLabel("Track Nerve refill")
                            ToggleChip(title: "Token", isOn: refillTokenEnabled)
                                .accessibilityLabel("Track Token refill")
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Refills to track")

                        if appState.alertPreferences.refillReminderEnabled
                            && !appState.alertPreferences.hasSelectedRefillReminders {
                            BoardNotice(
                                tone: .counting,
                                message: "Select at least one refill, daily refill reminders are inactive."
                            )
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: Board.Space.s) {
                        Text("Remind after")
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)
                        Spacer(minLength: Board.Space.s)
                        Picker("Remind after", selection: refillReminderHourTCT) {
                            ForEach(Array(AlertPreferences.refillReminderHourRange), id: \.self) { hour in
                                Text("\(hour):00 TCT").tag(hour)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .fixedSize()
                        .accessibilityLabel("Remind after")
                    }

                    Text("Fires once per TCT day and opens the Points Building.")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 8)
            }
            .disabled(!appState.alertPreferences.refillReminderEnabled)
            .opacity(appState.alertPreferences.refillReminderEnabled ? 1 : 0.55)
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func chainWatcherGroup(
        chainExpiringEnabled: Binding<Bool>,
        chainSound: Binding<NotificationSound?>
    ) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            SwitchRow(
                title: "Chain expiring",
                detail: "Checks every second while a faction chain is active.",
                isOn: chainExpiringEnabled
            )
            .uiTestID("uitest.alerts.chainExpiring")

            VStack(alignment: .leading, spacing: 0) {
                BoardRow {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Warn at")
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)

                        HStack(spacing: 4) {
                            ForEach(appState.alertPreferences.chainThresholds) { setting in
                                ToggleChip(
                                    title: setting.shortDisplayName,
                                    isOn: Binding(
                                        get: {
                                            appState.alertPreferences.chainThresholds
                                                .first { $0.id == setting.id }?.enabled ?? setting.enabled
                                        },
                                        set: { newValue in
                                            appState.updateChainThreshold(id: setting.id, enabled: newValue)
                                        }
                                    )
                                )
                                .accessibilityLabel("Warn at \(setting.displayName)")
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Chain warning thresholds")

                        // Without at least one enabled threshold, `hasActiveChainWatch` stays
                        // false while the switch reads as armed. Say so.
                        if appState.alertPreferences.chainExpiringEnabled
                            && appState.alertPreferences.enabledChainThresholds.isEmpty {
                            BoardNotice(
                                tone: .counting,
                                message: "Select at least one threshold, chain alerts are inactive."
                            )
                        }

                        Text("Stepped alerts fire once per drop and re-arm after a hit.")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: Board.Space.s) {
                    Text("Chain alert sound")
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)
                    Spacer(minLength: Board.Space.s)
                    Picker("Chain alert sound", selection: chainSound) {
                        Text("Use Global Sound").tag(Optional<NotificationSound>.none)
                        ForEach(NotificationSound.allCases, id: \.self) { sound in
                            Text(sound.displayName).tag(Optional(sound))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Chain alert sound")

                    let previewSound = appState.alertPreferences.effectiveChainSound ?? appState.alertPreferences.sound
                    IconButton(systemImage: "speaker.wave.2", label: "Preview chain alert sound") {
                        appState.notifier.play(previewSound)
                    }
                    .disabled(previewSound == .none)
                }
                .padding(.vertical, 8)
            }
            .disabled(!appState.alertPreferences.chainExpiringEnabled)
            .opacity(appState.alertPreferences.chainExpiringEnabled ? 1 : 0.55)
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func rankedWarGroup(
        rankedWarAlertsEnabled: Binding<Bool>,
        rankedWarLeadMinutes: Binding<[Int]>,
        rankedWarStartAlertEnabled: Binding<Bool>,
        rankedWarSound: Binding<NotificationSound?>
    ) -> some View {
        let chipColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 3)

        return VStack(alignment: .leading, spacing: 0) {
            SwitchRow(
                title: "Ranked war alerts",
                detail: "Notify before a scheduled Ranked War begins.",
                isOn: rankedWarAlertsEnabled
            )
            .uiTestID("uitest.alerts.rankedWarAlerts")

            VStack(alignment: .leading, spacing: 0) {
                BoardRow {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Alert before start")
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)

                        LazyVGrid(columns: chipColumns, spacing: 4) {
                            ForEach(AlertPreferences.rankedWarLeadMinuteOptions, id: \.self) { minutes in
                                ToggleChip(
                                    title: AlertPreferences.rankedWarLeadShortLabel(minutes),
                                    isOn: Binding(
                                        get: {
                                            appState.alertPreferences.effectiveRankedWarLeadMinutes.contains(minutes)
                                        },
                                        set: { isOn in
                                            var updated = Set(appState.alertPreferences.effectiveRankedWarLeadMinutes)
                                            if isOn {
                                                updated.insert(minutes)
                                            } else {
                                                updated.remove(minutes)
                                            }
                                            rankedWarLeadMinutes.wrappedValue =
                                                AlertPreferences.validatedRankedWarLeadMinutes(Array(updated))
                                        }
                                    )
                                )
                                .accessibilityLabel(
                                    "Alert \(AlertPreferences.rankedWarLeadSpokenLabel(minutes)) before Ranked War starts"
                                )
                            }

                            ToggleChip(
                                title: "At start",
                                isOn: rankedWarStartAlertEnabled
                            )
                            .accessibilityLabel("Alert when Ranked War starts")
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Ranked War pre-start alert times")

                        if appState.alertPreferences.rankedWarAlertsEnabled
                            && !appState.alertPreferences.hasAnyRankedWarAlertSelected {
                            BoardNotice(
                                tone: .counting,
                                message: "Select at least one reminder, Ranked War alerts are inactive."
                            )
                        }

                        Text("Scheduled locally before war kickoff using Torn server time.")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                HStack(spacing: Board.Space.s) {
                    Text("Alert sound")
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)
                    Spacer(minLength: Board.Space.s)
                    Picker("Ranked war alert sound", selection: rankedWarSound) {
                        Text("Use Global Sound").tag(Optional<NotificationSound>.none)
                        ForEach(NotificationSound.allCases, id: \.self) { sound in
                            Text(sound.displayName).tag(Optional(sound))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .accessibilityLabel("Ranked war alert sound")
                    .uiTestID("uitest.alerts.rankedWarSound")

                    let previewSound = appState.alertPreferences.effectiveRankedWarSound ?? appState.alertPreferences.sound
                    IconButton(systemImage: "speaker.wave.2", label: "Preview Ranked War alert sound") {
                        appState.notifier.play(previewSound)
                    }
                    .disabled(previewSound == .none)
                }
                .padding(.vertical, 8)
            }
            .disabled(!appState.alertPreferences.rankedWarAlertsEnabled)
            .opacity(appState.alertPreferences.rankedWarAlertsEnabled ? 1 : 0.55)
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func npcLootGroup(
        level4Enabled: Binding<Bool>,
        level5Enabled: Binding<Bool>,
        lootRangersEnabled: Binding<Bool>,
        leadMinutes: Binding<Int>
    ) -> some View {
        let isFeedEnabled = appState.npcLoot.isEnabled
        let hasAnyAlert = isFeedEnabled && appState.alertPreferences.hasAnyNPCLootAlertEnabled
        let leadMinutesSelection = Binding<Int>(
            get: { appState.alertPreferences.effectiveNPCLootLeadMinutes },
            set: { leadMinutes.wrappedValue = $0 }
        )

        return VStack(alignment: .leading, spacing: 0) {
            if !isFeedEnabled {
                BoardRow {
                    HStack(alignment: .center, spacing: Board.Space.s) {
                        Text("Uses public community feeds; never sends your Torn API key.")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button("Enable NPC loot timers") {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                                coordinator.npcLootTimersEnabled = true
                            }
                        }
                        .buttonStyle(.board)
                        .fixedSize()
                        .accessibilityLabel("Enable NPC loot timers")
                        .accessibilityHint("Enables public community NPC loot feeds without sending your Torn API key")
                        .uiTestID("uitest.alerts.enableNPCLootTimers")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                SwitchRow(
                    title: "Loot Level IV",
                    detail: "Schedule an alert before an NPC reaches Loot Level IV.",
                    isOn: level4Enabled
                )
                .uiTestID("uitest.alerts.npcLootLevel4")

                SwitchRow(
                    title: "Loot Level V",
                    detail: "Schedule an alert before an NPC reaches Loot Level V.",
                    isOn: level5Enabled
                )
                .uiTestID("uitest.alerts.npcLootLevel5")

                SwitchRow(
                    title: "Loot Rangers attacks",
                    detail: "Schedule an alert before a planned Loot Rangers attack.",
                    isOn: lootRangersEnabled
                )
                .uiTestID("uitest.alerts.lootRangers")

                SettingChoiceRow(
                    title: "Alert before",
                    detail: "Clicking a delivered banner opens the target NPC's attack page in Torn."
                ) {
                    Picker("Alert before", selection: leadMinutesSelection) {
                        ForEach(NPCLootLimits.leadTimeOptions, id: \.self) { minutes in
                            Text("\(minutes)m")
                                .accessibilityLabel("Alert \(minutes) \(minutes == 1 ? "minute" : "minutes") before NPC loot")
                                .tag(minutes)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("NPC loot alert lead time")
                    .uiTestID("uitest.alerts.npcLootLeadMinutes")
                }
                .disabled(!hasAnyAlert)
                .opacity(hasAnyAlert ? 1 : 0.55)
            }
            .disabled(!isFeedEnabled)
            .opacity(isFeedEnabled ? 1 : 0.55)
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func companyResetGroup(
        addictionEnabled: Binding<Bool>,
        addictionThreshold: Binding<Int>,
        inactiveEnabled: Binding<Bool>,
        inactiveDaysThreshold: Binding<Int>,
        lowStockEnabled: Binding<Bool>,
        lowStockDaysThreshold: Binding<Int>,
        leadMinutes: Binding<Int>
    ) -> some View {
        let isModuleEnabled = appState.companion.enabled.contains(.company)
        let hasAnyAlert = isModuleEnabled && appState.alertPreferences.hasAnyCompanyAlertEnabled
        let selectedLead = appState.alertPreferences.effectiveCompanyResetLeadMinutes

        return VStack(alignment: .leading, spacing: 0) {
            if !isModuleEnabled {
                BoardRow {
                    HStack(alignment: .center, spacing: Board.Space.s) {
                        Text("Company & job is off. Uses Torn API budget for employees, stock, and pre-reset alerts.")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button("Enable") {
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                                appState.companion.setEnabled(.company, true)
                                appState.companion.start()
                            }
                        }
                        .buttonStyle(.board)
                        .fixedSize()
                        .accessibilityLabel("Enable Company & job")
                        .accessibilityHint("Enables Company & job using your Torn API budget and unlocks Company alerts")
                        .uiTestID("uitest.alerts.enableCompany")
                    }
                }
            }

            VStack(alignment: .leading, spacing: 0) {
                SwitchRow(
                    title: "Employee addiction warning",
                    detail: "Directors only. Alert before 18:00 TCT when staff exceed the addiction threshold.",
                    isOn: addictionEnabled
                )
                .uiTestID("uitest.alerts.companyAddiction")

                if addictionEnabled.wrappedValue {
                    let addiction = appState.alertPreferences.clampedCompanyAddictionThreshold
                    ThresholdStepperRow(
                        title: "Warn at -\(addiction)+ addiction",
                        value: addictionThreshold,
                        range: AlertPreferences.companyAddictionThresholdRange,
                        accessibilityLabel: "Employee addiction warning threshold",
                        accessibilityValue: "Minus \(addiction) or worse addiction",
                        testID: "uitest.alerts.companyAddiction.stepper"
                    )
                }

                SwitchRow(
                    title: "Inactive employees",
                    detail: "Directors only. Alert before 18:00 TCT when staff have been inactive too long.",
                    isOn: inactiveEnabled
                )
                .uiTestID("uitest.alerts.companyInactive")

                if inactiveEnabled.wrappedValue {
                    let days = appState.alertPreferences.clampedCompanyInactiveDaysThreshold
                    let unit = days == 1 ? "day" : "days"
                    ThresholdStepperRow(
                        title: "Warn at \(days)+ \(unit) inactive",
                        value: inactiveDaysThreshold,
                        range: AlertPreferences.companyInactiveDaysThresholdRange,
                        accessibilityLabel: "Inactive employees threshold",
                        accessibilityValue: "\(days) or more \(unit) inactive",
                        testID: "uitest.alerts.companyInactive.stepper"
                    )
                }

                SwitchRow(
                    title: "Low company stock",
                    detail: "Directors only. Alert before 18:00 TCT when inventory drops below target coverage.",
                    isOn: lowStockEnabled
                )
                .uiTestID("uitest.alerts.companyLowStock")

                if lowStockEnabled.wrappedValue {
                    let days = appState.alertPreferences.clampedCompanyLowStockDaysThreshold
                    let unit = days == 1 ? "day" : "days"
                    ThresholdStepperRow(
                        title: "Warn below \(days) \(unit) of stock",
                        value: lowStockDaysThreshold,
                        range: AlertPreferences.companyLowStockDaysThresholdRange,
                        accessibilityLabel: "Low company stock threshold",
                        accessibilityValue: "Below \(days) \(unit) of stock",
                        testID: "uitest.alerts.companyLowStock.stepper"
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("Warn before 18:00 TCT")
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)

                    HStack(spacing: 4) {
                        ForEach(AlertPreferences.companyResetLeadOptions, id: \.self) { minutes in
                            ToggleChip(
                                title: "\(minutes)m",
                                isOn: Binding(
                                    get: { selectedLead == minutes },
                                    set: { isSelected in
                                        if isSelected {
                                            leadMinutes.wrappedValue = minutes
                                        }
                                    }
                                )
                            )
                            .accessibilityLabel("Warn \(minutes) minutes before 18:00 TCT reset")
                        }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel("Company reset alert lead time")

                    Text("Fires at most once per 18:00 TCT daily cycle and opens Companies in Torn.")
                        .font(.boardDetail)
                        .foregroundStyle(Board.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 8)
                .disabled(!hasAnyAlert)
                .opacity(hasAnyAlert ? 1 : 0.55)
            }
            .disabled(!isModuleEnabled)
            .opacity(isModuleEnabled ? 1 : 0.55)
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    @ViewBuilder
    private func foreignStockRestocksRow(isOn: Binding<Bool>) -> some View {
        if appState.foreignStocks.isEnabled {
            SwitchRow(
                title: "Foreign stock restocks",
                detail: "When a watched foreign item restocks.",
                isOn: isOn
            )
            .uiTestID("uitest.alerts.foreignStockRestocks")
        } else {
            BoardRow {
                VStack(alignment: .leading, spacing: Board.Space.s) {
                    HStack(spacing: Board.Space.s) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Foreign stock restocks")
                                .font(.boardBody)
                                .foregroundStyle(Board.ink)
                            Text("Live foreign stocks are off. Uses public community feeds; never sends your Torn API key.")
                                .font(.boardDetail)
                                .foregroundStyle(Board.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: Board.Space.s)

                        Toggle("", isOn: isOn)
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .labelsHidden()
                            .accessibilityLabel("Foreign stock restocks alert")
                            .disabled(true)
                            .opacity(0.55)
                    }

                    Button("Enable live stocks") {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                            coordinator.liveForeignStocksEnabled = true
                        }
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Enable live stocks")
                    .accessibilityHint("Enables public community foreign stock feeds without sending your Torn API key")
                    .uiTestID("uitest.alerts.enableLiveStocks")
                }
            }
            .uiTestID("uitest.alerts.foreignStockRestocks")
        }
    }

    @ViewBuilder
    private func companionAlertRow(for feature: CompanionStore.Feature) -> some View {
        let isModuleEnabled = appState.companion.enabled.contains(feature)
        let alertBinding = Binding(
            get: { appState.companion.alerts.contains(feature) },
            set: { appState.companion.setAlerts(feature, $0) }
        )

        if isModuleEnabled {
            SwitchRow(
                title: feature.title,
                detail: "Notify on changes.",
                isOn: alertBinding
            )
            .uiTestID("uitest.alerts.companion.\(feature.rawValue)")
        } else {
            BoardRow {
                HStack(spacing: Board.Space.s) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(feature.title)
                            .font(.boardBody)
                            .foregroundStyle(Board.ink)
                        Text("Uses Torn API budget.")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: Board.Space.s)

                    Button("Enable") {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.15)) {
                            appState.companion.setEnabled(feature, true)
                            appState.companion.start()
                        }
                    }
                    .buttonStyle(.boardInline)
                    .accessibilityLabel("Enable \(feature.title)")
                    .accessibilityHint("Enables \(feature.title) using your Torn API budget and unlocks alerts")
                    .uiTestID("uitest.alerts.enableCompanion.\(feature.rawValue)")

                    Toggle("", isOn: alertBinding)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .accessibilityLabel("\(feature.title) alert")
                        .disabled(true)
                        .opacity(0.55)
                }
            }
            .uiTestID("uitest.alerts.companion.\(feature.rawValue)")
        }
    }

    private func calendarEventsGroup(
        calendarEventEnabled: Binding<Bool>,
        calendarEventLeadMinutes: Binding<Int>
    ) -> some View {
        let selectedLeadMinutes = appState.alertPreferences.effectiveCalendarEventLeadMinutes
        let previewText = selectedLeadMinutes == 0
            ? "CaffeineCon has started"
            : "CaffeineCon starts in \(AlertPreferences.calendarEventLeadShortLabel(selectedLeadMinutes))"

        return VStack(alignment: .leading, spacing: 0) {
            SwitchRow(
                title: "Calendar events",
                detail: "Notify before Torn events start",
                isOn: calendarEventEnabled
            )
            .uiTestID("uitest.alerts.calendarEvents")

            VStack(alignment: .leading, spacing: Board.Space.s) {
                BoardRow {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Lead time")
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)

                        HStack(spacing: 4) {
                            ForEach(AlertPreferences.calendarEventLeadMinutesOptions, id: \.self) { minutes in
                                ToggleChip(
                                    title: AlertPreferences.calendarEventLeadShortLabel(minutes),
                                    isOn: Binding(
                                        get: { selectedLeadMinutes == minutes },
                                        set: { isSelected in
                                            if isSelected {
                                                calendarEventLeadMinutes.wrappedValue = minutes
                                            }
                                        }
                                    )
                                )
                                .accessibilityLabel(
                                    "Notify \(AlertPreferences.calendarEventLeadSpokenLabel(minutes))"
                                )
                                .uiTestID("uitest.alerts.calendarEventLead.\(minutes)")
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Calendar event alert lead time")
                    }
                }

                HStack(spacing: Board.Space.s) {
                    Image(systemName: "calendar")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Board.Tone.counting.ink)
                        .frame(width: 26, height: 26)
                        .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.control))
                        .overlay {
                            RoundedRectangle(cornerRadius: Board.Radius.control)
                                .strokeBorder(Board.hairline, lineWidth: 1)
                        }
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("MacTorn")
                                .font(.boardCaption.weight(.semibold))
                                .foregroundStyle(Board.ink)
                            Spacer(minLength: Board.Space.s)
                            Text("now")
                                .font(.boardCaption)
                                .foregroundStyle(Board.inkSecondary)
                        }
                        Text(previewText)
                            .font(.boardDetail)
                            .foregroundStyle(Board.inkSecondary)
                            .lineLimit(1)
                    }
                }
                .padding(Board.Space.s)
                .background(Board.surface, in: RoundedRectangle(cornerRadius: Board.Radius.control))
                .overlay {
                    RoundedRectangle(cornerRadius: Board.Radius.control)
                        .strokeBorder(Board.hairline, lineWidth: 1)
                }
                .padding(.vertical, Board.Space.xs)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Notification preview: \(previewText)")
            }
            .disabled(!calendarEventEnabled.wrappedValue)
            .opacity(calendarEventEnabled.wrappedValue ? 1 : 0.55)
        }
        .padding(.horizontal, Board.Space.s)
        .background(Board.well, in: RoundedRectangle(cornerRadius: Board.Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Board.Radius.control)
                .strokeBorder(Board.hairline, lineWidth: 1)
        }
        .padding(.bottom, Board.Space.xs)
    }

    private func alertGroupHeading(_ title: String) -> some View {
        Text(title)
            .font(.boardCaption.weight(.semibold))
            .foregroundStyle(Board.inkSecondary)
            .padding(.top, Board.Space.m)
            .padding(.bottom, Board.Space.xs)
            .accessibilityAddTraits(.isHeader)
    }

    private func barRuleRow(_ rule: NotificationRule) -> some View {
        let currentThreshold = appState.notificationRules.first { $0.id == rule.id }?.threshold ?? rule.threshold
        let currentEnabled = appState.notificationRules.first { $0.id == rule.id }?.enabled ?? rule.enabled

        return BoardRow {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: Board.Space.s) {
                    Text(rule.displayTitle)
                        .font(.boardBody)
                        .foregroundStyle(Board.ink)
                        .lineLimit(1)

                    Spacer(minLength: Board.Space.xs)

                    Text("\(rule.isFallingThreshold ? "≤" : "≥") \(currentThreshold)%")
                        .font(.figureValue)
                        .foregroundStyle(Board.inkSecondary)

                    Stepper("", value: Binding(
                        get: { appState.notificationRules.first { $0.id == rule.id }?.threshold ?? rule.threshold },
                        set: { appState.updateNotificationRule(id: rule.id, threshold: $0) }
                    ), in: 1...100)
                        .labelsHidden()
                        .controlSize(.small)
                        .accessibilityLabel("\(rule.displayTitle) threshold")
                        .accessibilityValue("\(currentThreshold) percent")
                        .uiTestID("uitest.alerts.bar.\(rule.id).stepper")

                    Toggle("", isOn: Binding(
                        get: { currentEnabled },
                        set: { appState.updateNotificationRule(id: rule.id, enabled: $0) }
                    ))
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .accessibilityLabel("\(rule.displayTitle) alert")
                        .uiTestID("uitest.alerts.bar.\(rule.id).toggle")
                }

                HStack(spacing: 4) {
                    ForEach(rule.thresholdPresets, id: \.self) { preset in
                        ToggleChip(
                            title: "\(preset)%",
                            isOn: Binding(
                                get: { currentThreshold == preset },
                                set: { isSelected in
                                    if isSelected {
                                        appState.updateNotificationRule(id: rule.id, threshold: preset)
                                    }
                                }
                            )
                        )
                        .accessibilityLabel("Set \(rule.displayTitle) threshold to \(preset) percent")
                        .uiTestID("uitest.alerts.bar.\(rule.id).preset.\(preset)")
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(rule.displayTitle) threshold presets")
            }
        }
    }
}
