import Foundation
import SwiftUI
import UserNotifications
import XCTest
@testable import MacTorn

@MainActor
final class AlertSuppressionTests: XCTestCase {

    private func makeCalendar(timeZoneID: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: timeZoneID)!
        return calendar
    }

    private func makeDate(
        year: Int,
        month: Int,
        day: Int,
        hour: Int,
        minute: Int,
        second: Int = 0,
        calendar: Calendar
    ) -> Date {
        let components = DateComponents(
            calendar: calendar,
            timeZone: calendar.timeZone,
            year: year,
            month: month,
            day: day,
            hour: hour,
            minute: minute,
            second: second
        )
        return calendar.date(from: components)!
    }

    // MARK: - AlertPreferences tolerant decoding

    func testAlertPreferencesTolerantDecodingAndQuietHoursNormalization() throws {
        // Legacy payload without any mute or quiet-hours fields decodes cleanly to defaults.
        let legacyJSON = #"{"masterEnabled":true,"sound":"Ping"}"#.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(AlertPreferences.self, from: legacyJSON)
        XCTAssertNil(legacy.mutedUntil)
        XCTAssertFalse(legacy.quietHoursEnabled)
        XCTAssertEqual(legacy.quietHoursStartMinutes, 1380)
        XCTAssertEqual(legacy.quietHoursEndMinutes, 420)
        XCTAssertTrue(legacy.allowCriticalAlertsDuringQuietHours)

        // Out-of-range minutes are clamped to 0...1439.
        let clampedJSON = #"""
        {
            "quietHoursEnabled": true,
            "quietHoursStartMinutes": -30,
            "quietHoursEndMinutes": 9999,
            "allowCriticalAlertsDuringQuietHours": false
        }
        """#.data(using: .utf8)!
        let clamped = try JSONDecoder().decode(AlertPreferences.self, from: clampedJSON)
        XCTAssertTrue(clamped.quietHoursEnabled)
        XCTAssertEqual(clamped.quietHoursStartMinutes, 0)
        XCTAssertEqual(clamped.quietHoursEndMinutes, 1439)
        XCTAssertFalse(clamped.allowCriticalAlertsDuringQuietHours)

        // Round-trip preserves mutedUntil and quiet-hours schedule.
        var original = AlertPreferences()
        original.mutedUntil = Date(timeIntervalSince1970: 1_750_000_000)
        original.quietHoursEnabled = true
        original.quietHoursStartMinutes = 22 * 60 + 30
        original.quietHoursEndMinutes = 6 * 60 + 45
        original.allowCriticalAlertsDuringQuietHours = false

        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(AlertPreferences.self, from: encoded)
        XCTAssertEqual(decoded, original)
    }

    // MARK: - QuickMutePreset

    func testQuickMutePresetTargetDates() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let morning = makeDate(year: 2026, month: 6, day: 10, hour: 6, minute: 15, calendar: utc)
        XCTAssertEqual(
            QuickMutePreset.thirtyMinutes.targetDate(from: morning, calendar: utc),
            morning.addingTimeInterval(30 * 60)
        )
        XCTAssertEqual(
            QuickMutePreset.oneHour.targetDate(from: morning, calendar: utc),
            morning.addingTimeInterval(60 * 60)
        )
        XCTAssertEqual(
            QuickMutePreset.twoHours.targetDate(from: morning, calendar: utc),
            morning.addingTimeInterval(2 * 60 * 60)
        )
        XCTAssertEqual(
            QuickMutePreset.untilEightAM.targetDate(from: morning, calendar: utc),
            makeDate(year: 2026, month: 6, day: 10, hour: 8, minute: 0, calendar: utc)
        )

        // After 08:00, "Mute until 08:00" rolls over to the next morning at 08:00.
        let afternoon = makeDate(year: 2026, month: 6, day: 10, hour: 14, minute: 30, calendar: utc)
        XCTAssertEqual(
            QuickMutePreset.untilEightAM.targetDate(from: afternoon, calendar: utc),
            makeDate(year: 2026, month: 6, day: 11, hour: 8, minute: 0, calendar: utc)
        )
    }

    private func normalizeSpaces(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\u{202F}", with: " ")
            .replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    func testAlertSuppressionTimeFormatterRespectsLocaleClockStyle() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let morning = makeDate(year: 2026, month: 6, day: 10, hour: 8, minute: 0, calendar: utc)
        let evening = makeDate(year: 2026, month: 6, day: 10, hour: 22, minute: 30, calendar: utc)

        let usLocale = Locale(identifier: "en_US")
        let twentyFourHourLocale = Locale(identifier: "en_GB")

        XCTAssertEqual(
            normalizeSpaces(AlertSuppressionEvaluator.formattedTime(morning, locale: usLocale, timeZone: utc.timeZone)),
            "8:00 AM"
        )
        XCTAssertEqual(
            normalizeSpaces(AlertSuppressionEvaluator.formattedTime(evening, locale: usLocale, timeZone: utc.timeZone)),
            "10:30 PM"
        )

        XCTAssertEqual(
            normalizeSpaces(AlertSuppressionEvaluator.formattedTime(morning, locale: twentyFourHourLocale, timeZone: utc.timeZone)),
            "08:00"
        )
        XCTAssertEqual(
            normalizeSpaces(AlertSuppressionEvaluator.formattedTime(evening, locale: twentyFourHourLocale, timeZone: utc.timeZone)),
            "22:30"
        )
    }

    func testQuickMutePresetUntilEightAMAndSuppressionStateFormattingRespectLocale() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let usLocale = Locale(identifier: "en_US")
        let twentyFourHourLocale = Locale(identifier: "de_DE")

        XCTAssertEqual(
            normalizeSpaces(QuickMutePreset.untilEightAM.menuTitle(locale: usLocale, calendar: utc)),
            "Mute until 8:00 AM"
        )
        XCTAssertEqual(
            normalizeSpaces(QuickMutePreset.untilEightAM.chipTitle(locale: usLocale, calendar: utc)),
            "Until 8:00 AM"
        )
        XCTAssertEqual(
            normalizeSpaces(QuickMutePreset.untilEightAM.accessibilityLabel(locale: usLocale, calendar: utc)),
            "Mute alerts until 8:00 AM"
        )

        XCTAssertEqual(
            normalizeSpaces(QuickMutePreset.untilEightAM.menuTitle(locale: twentyFourHourLocale, calendar: utc)),
            "Mute until 08:00"
        )
        XCTAssertEqual(
            normalizeSpaces(QuickMutePreset.untilEightAM.chipTitle(locale: twentyFourHourLocale, calendar: utc)),
            "Until 08:00"
        )
        XCTAssertEqual(
            normalizeSpaces(QuickMutePreset.untilEightAM.accessibilityLabel(locale: twentyFourHourLocale, calendar: utc)),
            "Mute alerts until 08:00"
        )

        let resumeAt = makeDate(year: 2026, month: 6, day: 10, hour: 19, minute: 15, calendar: utc)
        let muteState = AlertSuppressionState.temporaryMute(until: resumeAt)
        let quietState = AlertSuppressionState.quietHours(until: resumeAt)

        XCTAssertEqual(
            normalizeSpaces(muteState.statusText(locale: usLocale, timeZone: utc.timeZone) ?? ""),
            "Muted until 7:15 PM"
        )
        XCTAssertEqual(
            normalizeSpaces(muteState.menuStatusText(locale: twentyFourHourLocale, timeZone: utc.timeZone) ?? ""),
            "Muted until 19:15"
        )
        XCTAssertEqual(
            normalizeSpaces(quietState.statusText(locale: usLocale, timeZone: utc.timeZone) ?? ""),
            "Quiet until 7:15 PM"
        )
        XCTAssertEqual(
            normalizeSpaces(quietState.menuStatusText(locale: usLocale, timeZone: utc.timeZone) ?? ""),
            "Quiet hours until 7:15 PM"
        )
        XCTAssertEqual(
            normalizeSpaces(quietState.statusText(locale: twentyFourHourLocale, timeZone: utc.timeZone) ?? ""),
            "Quiet until 19:15"
        )
        XCTAssertEqual(
            normalizeSpaces(quietState.accessibilityStatusLabel(locale: usLocale, timeZone: utc.timeZone)),
            "Quiet hours active until 7:15 PM"
        )
        XCTAssertNil(AlertSuppressionState.active.statusText(locale: usLocale, timeZone: utc.timeZone))
        XCTAssertNil(AlertSuppressionState.masterDisabled.menuStatusText(locale: usLocale, timeZone: utc.timeZone))
    }

    // MARK: - AlertSuppressionEvaluator (Quiet Hours & DST)

    func testMidnightWrappingQuietHoursWindow() {
        let utc = makeCalendar(timeZoneID: "UTC")
        var prefs = AlertPreferences()
        prefs.quietHoursEnabled = true
        prefs.quietHoursStartMinutes = 23 * 60
        prefs.quietHoursEndMinutes = 7 * 60

        let beforeStart = makeDate(year: 2026, month: 6, day: 10, hour: 22, minute: 59, calendar: utc)
        let atStart = makeDate(year: 2026, month: 6, day: 10, hour: 23, minute: 0, calendar: utc)
        let afterMidnight = makeDate(year: 2026, month: 6, day: 11, hour: 2, minute: 30, calendar: utc)
        let justBeforeEnd = makeDate(year: 2026, month: 6, day: 11, hour: 6, minute: 59, calendar: utc)
        let atEnd = makeDate(year: 2026, month: 6, day: 11, hour: 7, minute: 0, calendar: utc)

        XCTAssertFalse(AlertSuppressionEvaluator.isInQuietHours(prefs, at: beforeStart, calendar: utc))
        XCTAssertTrue(AlertSuppressionEvaluator.isInQuietHours(prefs, at: atStart, calendar: utc))
        XCTAssertTrue(AlertSuppressionEvaluator.isInQuietHours(prefs, at: afterMidnight, calendar: utc))
        XCTAssertTrue(AlertSuppressionEvaluator.isInQuietHours(prefs, at: justBeforeEnd, calendar: utc))
        XCTAssertFalse(AlertSuppressionEvaluator.isInQuietHours(prefs, at: atEnd, calendar: utc))

        let expectedEnd = makeDate(year: 2026, month: 6, day: 11, hour: 7, minute: 0, calendar: utc)
        XCTAssertEqual(
            AlertSuppressionEvaluator.quietHoursEndDate(for: prefs, at: atStart, calendar: utc),
            expectedEnd
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.quietHoursEndDate(for: prefs, at: afterMidnight, calendar: utc),
            expectedEnd
        )
        XCTAssertNil(AlertSuppressionEvaluator.quietHoursEndDate(for: prefs, at: atEnd, calendar: utc))
    }

    func testSameDayAndEqualQuietHoursWindows() {
        let utc = makeCalendar(timeZoneID: "UTC")
        var sameDay = AlertPreferences()
        sameDay.quietHoursEnabled = true
        sameDay.quietHoursStartMinutes = 9 * 60
        sameDay.quietHoursEndMinutes = 17 * 60

        let inside = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let outside = makeDate(year: 2026, month: 6, day: 10, hour: 17, minute: 0, calendar: utc)
        XCTAssertTrue(AlertSuppressionEvaluator.isInQuietHours(sameDay, at: inside, calendar: utc))
        XCTAssertFalse(AlertSuppressionEvaluator.isInQuietHours(sameDay, at: outside, calendar: utc))

        // Equal start and end times are treated as inactive.
        var equalBounds = AlertPreferences()
        equalBounds.quietHoursEnabled = true
        equalBounds.quietHoursStartMinutes = 10 * 60
        equalBounds.quietHoursEndMinutes = 10 * 60
        let atBound = makeDate(year: 2026, month: 6, day: 10, hour: 10, minute: 0, calendar: utc)
        XCTAssertFalse(AlertSuppressionEvaluator.isInQuietHours(equalBounds, at: atBound, calendar: utc))
        XCTAssertNil(AlertSuppressionEvaluator.quietHoursEndDate(for: equalBounds, at: atBound, calendar: utc))
    }

    func testQuietHoursHandlesDSTSpringForwardAndFallBack() {
        let ny = makeCalendar(timeZoneID: "America/New_York")
        var prefs = AlertPreferences()
        prefs.quietHoursEnabled = true
        prefs.quietHoursStartMinutes = 23 * 60
        prefs.quietHoursEndMinutes = 7 * 60

        // US spring-forward night: 2026-03-07 23:30 EST -> 2026-03-08 07:00 EDT (6.5 real hours later).
        let springStart = makeDate(year: 2026, month: 3, day: 7, hour: 23, minute: 30, calendar: ny)
        let springEnd = AlertSuppressionEvaluator.quietHoursEndDate(for: prefs, at: springStart, calendar: ny)
        let expectedSpringEnd = makeDate(year: 2026, month: 3, day: 8, hour: 7, minute: 0, calendar: ny)
        XCTAssertEqual(springEnd, expectedSpringEnd)
        XCTAssertEqual(springEnd!.timeIntervalSince(springStart), 6.5 * 3600, accuracy: 1)

        // US fall-back night: 2026-10-31 23:30 EDT -> 2026-11-01 07:00 EST (8.5 real hours later).
        let fallStart = makeDate(year: 2026, month: 10, day: 31, hour: 23, minute: 30, calendar: ny)
        let fallEnd = AlertSuppressionEvaluator.quietHoursEndDate(for: prefs, at: fallStart, calendar: ny)
        let expectedFallEnd = makeDate(year: 2026, month: 11, day: 1, hour: 7, minute: 0, calendar: ny)
        XCTAssertEqual(fallEnd, expectedFallEnd)
        XCTAssertEqual(fallEnd!.timeIntervalSince(fallStart), 8.5 * 3600, accuracy: 1)
    }

    func testCriticalBypassAndMasterEnabledPrecedence() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let night = makeDate(year: 2026, month: 6, day: 10, hour: 23, minute: 30, calendar: utc)

        var prefs = AlertPreferences()
        prefs.quietHoursEnabled = true
        prefs.quietHoursStartMinutes = 23 * 60
        prefs.quietHoursEndMinutes = 7 * 60
        prefs.allowCriticalAlertsDuringQuietHours = true

        // Critical types bypass quiet hours when allowed.
        for critical: NotificationType in [.chainExpiring, .landed, .travelApproaching, .bountyOnMe] {
            XCTAssertFalse(
                AlertSuppressionEvaluator.shouldSuppress(critical, preferences: prefs, at: night, calendar: utc),
                "\(critical) should bypass quiet hours when critical bypass is enabled"
            )
        }
        // Routine types remain suppressed.
        for routine: NotificationType in [.energy, .drugReady, .newMessage, .npcLoot, .priceAlert] {
            XCTAssertTrue(
                AlertSuppressionEvaluator.shouldSuppress(routine, preferences: prefs, at: night, calendar: utc),
                "\(routine) should be suppressed during quiet hours"
            )
        }

        // Disabling critical bypass suppresses critical alerts too.
        prefs.allowCriticalAlertsDuringQuietHours = false
        for critical: NotificationType in [.chainExpiring, .landed, .travelApproaching, .bountyOnMe] {
            XCTAssertTrue(
                AlertSuppressionEvaluator.shouldSuppress(critical, preferences: prefs, at: night, calendar: utc)
            )
        }

        // Turning off masterEnabled always suppresses everything, even with critical bypass on.
        prefs.allowCriticalAlertsDuringQuietHours = true
        prefs.masterEnabled = false
        for critical: NotificationType in [.chainExpiring, .landed, .travelApproaching, .bountyOnMe] {
            XCTAssertTrue(
                AlertSuppressionEvaluator.shouldSuppress(critical, preferences: prefs, at: night, calendar: utc)
            )
        }
    }

    // MARK: - NotificationSettingsStore Integration

    func testTimedMuteExpiryAndCriticalBypassInStore() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: .createMockDefaults(),
            notifier: notifier,
            time: clock,
            calendar: utc
        )

        store.alertPreferences.allowCriticalAlertsDuringQuietHours = false
        store.muteAlerts(for: .thirtyMinutes)

        if case .temporaryMute(let until) = store.suppressionState() {
            XCTAssertEqual(until, start.addingTimeInterval(30 * 60))
        } else {
            XCTFail("Expected temporaryMute state")
        }

        // Routine and critical alerts are both suppressed while muted with bypass off.
        store.sendAlert(title: "Drug", body: "Ready", type: .drugReady)
        store.sendAlert(title: "Chain", body: "Expiring", type: .chainExpiring)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Enabling critical bypass allows critical alerts through while routine alerts stay silent.
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = true
        store.sendAlert(title: "Drug", body: "Ready", type: .drugReady)
        store.sendAlert(title: "Chain", body: "Expiring", type: .chainExpiring)
        XCTAssertEqual(notifier.sent.map(\.type), [.chainExpiring])

        // Advancing clock past mute expiry clears mutedUntil and delivers routine alerts again.
        clock.advance(30 * 60 + 1)
        store.sendAlert(title: "Drug", body: "Ready", type: .drugReady)
        XCTAssertNil(store.alertPreferences.mutedUntil)
        XCTAssertEqual(store.suppressionState(), .active)
        XCTAssertEqual(notifier.sent.map(\.type), [.chainExpiring, .drugReady])
    }

    func testInboxBaselinesUpdateWhileMutedPreventingStaleStormOnResume() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: .createMockDefaults(),
            notifier: notifier,
            time: clock,
            calendar: utc
        )

        // Seed initial baseline at 1 message.
        store.checkInboxNotifications(TornNotifications(messages: 1, events: 0))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Mute for 1 hour and receive 3 new messages (total 4): banner suppressed, baseline updated.
        store.muteAlerts(for: .oneHour)
        store.checkInboxNotifications(TornNotifications(messages: 4, events: 0))
        XCTAssertTrue(notifier.sent.isEmpty)

        // Resuming delivers the held-back alert as one digest, and polling the same unread
        // count (4) adds nothing: no stale banner storm!
        store.resumeAlerts()
        store.checkInboxNotifications(TornNotifications(messages: 4, events: 0))
        XCTAssertEqual(notifier.sent.map(\.identifier), [NotificationSettingsStore.suppressedDigestIdentifier])

        // A genuinely new message (5) fires normally.
        store.checkInboxNotifications(TornNotifications(messages: 5, events: 0))
        XCTAssertEqual(notifier.sent.count, 2)
        XCTAssertEqual(notifier.sent.last?.type, .newMessage)
        XCTAssertEqual(notifier.sent.last?.title, "1 new message")
    }

    func testScheduledTravelNotificationsRespectSuppressionAndResyncOnResume() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: .createMockDefaults(),
            notifier: notifier,
            time: clock,
            calendar: utc
        )

        let arrivalUnix = Int(start.addingTimeInterval(15 * 60).timeIntervalSince1970)
        let travel = makeTravel(destination: "Japan", timestamp: arrivalUnix, departed: Int(start.timeIntervalSince1970), timeLeft: 15 * 60)
        let serverClock = ServerClock.synchronized

        var travelResyncCount = 0
        store.onTravelNotificationSettingsChanged = { [weak store] in
            travelResyncCount += 1
            store?.syncScheduledTravelNotifications(travel: travel, serverClock: serverClock)
        }

        // Enable only the 5-minute-before-landing reminder for deterministic assertions.
        store.travelNotificationSettings = [
            TravelNotificationSetting(id: "5min", secondsBefore: 300, enabled: true),
        ]

        // Mute for 30 minutes with critical bypass OFF -> landing reminder at +10m is suppressed.
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = false
        let scheduledBeforeMute = notifier.scheduled.count
        let cancelledBeforeMute = notifier.cancelled.count
        store.muteAlerts(for: .thirtyMinutes)
        XCTAssertEqual(notifier.scheduled.count, scheduledBeforeMute, "nothing is scheduled while muted")
        XCTAssertGreaterThan(notifier.cancelled.count, cancelledBeforeMute, "muting cancels the pending reminder")
        XCTAssertGreaterThanOrEqual(travelResyncCount, 1)

        // Resume alerts -> didSet triggers resync and schedules the +10m reminder.
        store.resumeAlerts()
        XCTAssertEqual(notifier.scheduled.count, scheduledBeforeMute + 1)
        XCTAssertEqual(notifier.scheduledEntries.last?.type, .travelApproaching)

        // Mute again with critical bypass ON -> .travelApproaching bypasses mute and stays scheduled.
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = true
        let scheduledBefore = notifier.scheduled.count
        store.muteAlerts(for: .thirtyMinutes)
        XCTAssertEqual(notifier.scheduled.count, scheduledBefore + 1)
    }

    func testScheduledNPCLootNotificationsCancelDuringSuppressionAndRescheduleOnExpiry() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: .createMockDefaults(),
            notifier: notifier,
            time: clock,
            calendar: utc
        )

        let baseUnix = Int(start.timeIntervalSince1970)
        // Leslie reaches Level IV at hospOut + 12_600s; with lead 6m (360s), fireDate is baseUnix + 2_400s (+40m).
        // Wait: make fireDate +20m so it falls inside a 30m mute, and still in the future after 10m if resumed,
        // or make a 15m mute by setting mutedUntil directly so after 15m expiry the +20m fireDate is still future!
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: start,
            feedTimestamp: baseUnix,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: baseUnix - 11_040, inNextAttack: true),
            ],
            lootRangers: LootRangersSchedule(attackAt: baseUnix + 1_560, order: [15], reason: nil)
        )
        let serverClock = ServerClock.synchronized

        var npcResyncCount = 0
        store.onNPCLootAlertPreferencesChanged = { [weak store] in
            npcResyncCount += 1
            store?.syncScheduledNPCLootNotifications(snapshot: snapshot, serverClock: serverClock)
        }

        store.alertPreferences.npcLootLeadMinutes = 6
        store.alertPreferences.npcLootLevel4Enabled = true
        store.alertPreferences.lootRangersEnabled = true

        // Both NPC Loot Level IV and Loot Rangers fire at +20m (1_200s) and are scheduled initially.
        XCTAssertEqual(notifier.scheduled.count, 2)

        // Mute for 25 minutes -> both +20m notifications fall inside the mute window and are cancelled.
        store.alertPreferences.mutedUntil = start.addingTimeInterval(25 * 60)
        XCTAssertFalse(notifier.cancelled.isEmpty)
        let lastCancelled = Set(notifier.cancelled.last ?? [])
        XCTAssertTrue(lastCancelled.contains(NotificationSettingsStore.npcLootNotificationIdentifier(npcID: 15, level: .level4)))
        XCTAssertTrue(lastCancelled.contains(NotificationSettingsStore.lootRangersNotificationIdentifier))

        // Resuming alerts while +20m is still in the future reschedules both notifications.
        clock.advance(5 * 60)
        let countBeforeResume = notifier.scheduled.count
        store.resumeAlerts()
        XCTAssertEqual(notifier.scheduled.count, countBeforeResume + 2)

        // Setting a short mute and advancing past expiry triggers a resync via expireMuteIfNeeded().
        store.alertPreferences.mutedUntil = clock.now.addingTimeInterval(60)
        let resyncsBeforeExpiry = npcResyncCount
        clock.advance(61)
        store.expireMuteIfNeeded()
        XCTAssertNil(store.alertPreferences.mutedUntil)
        XCTAssertEqual(npcResyncCount, resyncsBeforeExpiry + 1)
    }

    // MARK: - Autoupdating Calendar & Time Zone Change Reconciliation

    func testDefaultCalendarIsAutoupdatingAndTimeZoneChangeReconcilesScheduledAlerts() {
        let center = NotificationCenter()
        let start = Date(timeIntervalSince1970: 1_781_092_800) // 2026-06-10 12:00:00 UTC
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: .createMockDefaults(),
            notifier: notifier,
            time: clock,
            notificationCenter: center
        )

        // Production default tracks system time zone / locale updates dynamically.
        XCTAssertEqual(store.calendar, .autoupdatingCurrent)

        let baseUnix = Int(start.timeIntervalSince1970)
        let snapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: start,
            feedTimestamp: baseUnix,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: baseUnix - 11_040, inNextAttack: true),
            ],
            lootRangers: nil
        )
        let serverClock = ServerClock.synchronized

        var travelResyncCount = 0
        var npcResyncCount = 0
        store.onTravelNotificationSettingsChanged = {
            travelResyncCount += 1
        }
        store.onNPCLootAlertPreferencesChanged = { [weak store] in
            npcResyncCount += 1
            store?.syncScheduledNPCLootNotifications(snapshot: snapshot, serverClock: serverClock)
        }

        store.alertPreferences.npcLootLeadMinutes = 6
        store.alertPreferences.npcLootLevel4Enabled = true
        let initialScheduledCount = notifier.scheduled.count
        let initialReconcileCount = notifier.pendingSnoozeReconciliations.count
        let initialTravelResyncs = travelResyncCount
        let initialNPCResyncs = npcResyncCount

        // Simulate macOS system time zone change: travel, NPC loot (cancel + rebuild), and
        // pending snoozes must all reconcile immediately.
        center.post(name: .NSSystemTimeZoneDidChange, object: nil)

        XCTAssertEqual(travelResyncCount, initialTravelResyncs + 1)
        XCTAssertEqual(npcResyncCount, initialNPCResyncs + 1)
        XCTAssertEqual(notifier.pendingSnoozeReconciliations.count, initialReconcileCount + 1)
        XCTAssertEqual(notifier.scheduled.count, initialScheduledCount + 1)
        XCTAssertTrue(
            notifier.cancelled.contains {
                $0.contains(NotificationSettingsStore.npcLootNotificationIdentifier(npcID: 15, level: .level4))
            }
        )
    }

    func testPrePollLandingAlertsCancelAndRescheduleOnQuickMuteQuietHoursAndSoundChange() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: clock,
            calendar: utc
        )

        let arrival = start.addingTimeInterval(15 * 60)
        let expectedFireDate = arrival.addingTimeInterval(-300)
        let travel = makeTravel(
            destination: "Japan",
            timestamp: Int(arrival.timeIntervalSince1970),
            departed: Int(start.timeIntervalSince1970),
            timeLeft: 15 * 60
        )

        store.travelNotificationSettings = [
            TravelNotificationSetting(id: "5min", secondsBefore: 300, enabled: true),
        ]
        store.syncScheduledTravelNotifications(travel: travel, serverClock: .synchronized)
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), ["5min_alert"])
        XCTAssertNotNil(defaults.data(forKey: "travelScheduledFlight"))

        // Simulate pre-poll state where travel is nil.
        store.onTravelNotificationSettingsChanged = { [weak store] in
            store?.syncScheduledTravelNotifications(travel: nil, serverClock: .synchronized)
        }

        // 1. Quick Mute (with critical bypass off) cancels the tracked landing alert while keeping ScheduledFlight.
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = false
        let cancelledBeforeMute = notifier.cancelled.count
        let scheduledBeforeMute = notifier.scheduledEntries.count
        store.muteAlerts(for: .thirtyMinutes)

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeMute).contains { $0.contains("5min_alert") },
            "Quick Mute must cancel tracked pre-poll landing alerts"
        )
        XCTAssertEqual(notifier.scheduledEntries.count, scheduledBeforeMute)
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))
        XCTAssertNotNil(defaults.data(forKey: "travelScheduledFlight"))

        // 2. Resuming alerts reschedules the landing alert against the persisted flight.
        let scheduledBeforeResume = notifier.scheduledEntries.count
        store.resumeAlerts()

        let resumedEntries = Array(notifier.scheduledEntries.dropFirst(scheduledBeforeResume))
        XCTAssertEqual(resumedEntries.map(\.identifier), ["5min_alert"])
        XCTAssertEqual(resumedEntries.last?.date, expectedFireDate)
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), ["5min_alert"])

        // 3. Enabling Quiet Hours covering 12:10 UTC cancels the tracked landing alert.
        store.alertPreferences.quietHoursStartMinutes = 12 * 60
        store.alertPreferences.quietHoursEndMinutes = 13 * 60
        let cancelledBeforeQuiet = notifier.cancelled.count
        let scheduledBeforeQuiet = notifier.scheduledEntries.count
        store.alertPreferences.quietHoursEnabled = true

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeQuiet).contains { $0.contains("5min_alert") },
            "Enabling Quiet Hours must cancel tracked pre-poll landing alerts"
        )
        XCTAssertEqual(notifier.scheduledEntries.count, scheduledBeforeQuiet)
        XCTAssertNil(defaults.stringArray(forKey: "travelScheduledAlerts"))

        // 4. Disabling Quiet Hours reschedules the landing alert.
        let scheduledBeforeQuietOff = notifier.scheduledEntries.count
        store.alertPreferences.quietHoursEnabled = false

        let quietOffEntries = Array(notifier.scheduledEntries.dropFirst(scheduledBeforeQuietOff))
        XCTAssertEqual(quietOffEntries.map(\.identifier), ["5min_alert"])
        XCTAssertEqual(quietOffEntries.last?.date, expectedFireDate)
        XCTAssertEqual(quietOffEntries.last?.sound, .default)

        // 5. Changing sound to .none cancels the stale tracked alert and reschedules it silently.
        let cancelledBeforeSound = notifier.cancelled.count
        let scheduledBeforeSound = notifier.scheduledEntries.count
        store.alertPreferences.sound = .none

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeSound).contains { $0.contains("5min_alert") },
            "Changing alert sound must cancel stale pre-poll landing alerts"
        )
        let silentEntries = Array(notifier.scheduledEntries.dropFirst(scheduledBeforeSound))
        XCTAssertEqual(silentEntries.map(\.identifier), ["5min_alert"])
        XCTAssertEqual(silentEntries.last?.date, expectedFireDate)
        XCTAssertEqual(silentEntries.last?.sound, NotificationSound.none)
    }

    func testPrePollLandingAlertsReconcileOnSystemTimeZoneDidChange() {
        let center = NotificationCenter()
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let defaults = UserDefaults.createMockDefaults()
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: clock,
            calendar: utc,
            notificationCenter: center
        )

        let arrival = start.addingTimeInterval(15 * 60)
        let expectedFireDate = arrival.addingTimeInterval(-300)
        let travel = makeTravel(
            destination: "Japan",
            timestamp: Int(arrival.timeIntervalSince1970),
            departed: Int(start.timeIntervalSince1970),
            timeLeft: 15 * 60
        )

        store.travelNotificationSettings = [
            TravelNotificationSetting(id: "5min", secondsBefore: 300, enabled: true),
        ]
        store.syncScheduledTravelNotifications(travel: travel, serverClock: .synchronized)

        // Simulate pre-poll state where travel is nil.
        store.onTravelNotificationSettingsChanged = { [weak store] in
            store?.syncScheduledTravelNotifications(travel: nil, serverClock: .synchronized)
        }

        let cancelledBeforeTZ = notifier.cancelled.count
        let scheduledBeforeTZ = notifier.scheduledEntries.count

        center.post(name: .NSSystemTimeZoneDidChange, object: nil)

        XCTAssertTrue(
            notifier.cancelled.dropFirst(cancelledBeforeTZ).contains { $0.contains("5min_alert") },
            "Time zone change must cancel tracked pre-poll landing alerts before resyncing"
        )
        let rebuiltEntries = Array(notifier.scheduledEntries.dropFirst(scheduledBeforeTZ))
        XCTAssertEqual(rebuiltEntries.map(\.identifier), ["5min_alert"])
        XCTAssertEqual(rebuiltEntries.last?.date, expectedFireDate)
        XCTAssertEqual(defaults.stringArray(forKey: "travelScheduledAlerts"), ["5min_alert"])
    }

    func testNotificationManagerScheduledTriggerIncludesTimeZone() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let ny = makeCalendar(timeZoneID: "America/New_York")
        let fireDate = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 10, second: 30, calendar: utc)

        let trigger = NotificationManager.scheduledTrigger(for: fireDate, calendar: utc)

        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.dateComponents.timeZone, utc.timeZone)
        XCTAssertEqual(trigger.dateComponents.year, 2026)
        XCTAssertEqual(trigger.dateComponents.month, 6)
        XCTAssertEqual(trigger.dateComponents.day, 10)
        XCTAssertEqual(trigger.dateComponents.hour, 12)
        XCTAssertEqual(trigger.dateComponents.minute, 10)
        XCTAssertEqual(trigger.dateComponents.second, 30)
        // Evaluating the trigger's components in a different local timezone must resolve
        // to the exact same absolute instant with zero drift.
        XCTAssertEqual(ny.date(from: trigger.dateComponents), fireDate)
    }

    // MARK: - Snooze Suppression & Pending Snooze Reconciliation

    func testAlreadySnoozedRoutineAlertIsCancelledWhenQuickMuteOrQuietHoursBegins() throws {
        let utc = makeCalendar(timeZoneID: "UTC")
        let noon = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(noon)
        let notifier = RecordingNotifier()
        let store = NotificationSettingsStore(
            defaults: .createMockDefaults(),
            notifier: notifier,
            time: clock,
            calendar: utc
        )

        // 1. Snooze a routine drug-ready banner at 12:00 for 5 minutes (fires at 12:05).
        let drugPayload = NotificationSnoozePayload(
            requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "drugReady.1"),
            title: "Drug Ready!",
            body: "Drug cooldown has ended",
            categoryIdentifier: NotificationType.drugReady.rawValue,
            userInfo: [NotificationUserInfoKey.audible: true]
        )
        let drugSnooze = try XCTUnwrap(
            NotificationActionRouter.snoozeRequestIfAllowed(
                from: drugPayload,
                duration: .fiveMinutes,
                sound: .default,
                preferences: store.alertPreferences,
                now: noon,
                calendar: utc
            )
        )
        // Also include an unrelated non-snooze pending request to ensure it is untouched.
        let travelContent = UNMutableNotificationContent()
        travelContent.categoryIdentifier = NotificationType.travelApproaching.rawValue
        let unrelatedPending = UNNotificationRequest(identifier: "travel_5min", content: travelContent, trigger: nil)

        // 2. At 12:01, user activates Mute 30 min -> store reconciles pending snoozes.
        clock.advance(60)
        let reconciliationsBeforeMute = notifier.pendingSnoozeReconciliations.count
        store.muteAlerts(for: .thirtyMinutes)

        XCTAssertEqual(notifier.pendingSnoozeReconciliations.count, reconciliationsBeforeMute + 1)
        let muteReconciliation = try XCTUnwrap(notifier.pendingSnoozeReconciliations.last)
        let cancelledOnMute = NotificationActionRouter.suppressedPendingSnoozeIdentifiers(
            in: [drugSnooze, unrelatedPending],
            preferences: muteReconciliation.preferences,
            now: muteReconciliation.now,
            calendar: muteReconciliation.calendar
        )
        XCTAssertEqual(cancelledOnMute, ["snooze.drugReady.1"])

        // Even if delivered to willPresent at 12:05, banner and sound are suppressed.
        let fireTime = noon.addingTimeInterval(5 * 60)
        XCTAssertEqual(
            NotificationActionRouter.presentationOptions(
                for: drugSnooze,
                preferences: store.alertPreferences,
                now: fireTime,
                calendar: utc
            ),
            []
        )

        // 3. Quiet hours scenario: snooze one routine alert firing at 22:55 (outside 23:00-07:00)
        //    and another firing at 23:02 (inside 23:00-07:00), then enable quiet hours.
        store.resumeAlerts()
        let beforeQuiet = makeDate(year: 2026, month: 6, day: 10, hour: 22, minute: 50, calendar: utc)
        let nearQuiet = makeDate(year: 2026, month: 6, day: 10, hour: 22, minute: 57, calendar: utc)
        clock.set(nearQuiet)

        let earlySnooze = try XCTUnwrap(
            NotificationActionRouter.snoozeRequestIfAllowed(
                from: NotificationSnoozePayload(
                    requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "drugReady.early"),
                    title: "Drug Ready!",
                    body: "Fires before quiet hours",
                    categoryIdentifier: NotificationType.drugReady.rawValue,
                    userInfo: [:]
                ),
                duration: .fiveMinutes,
                sound: .default,
                preferences: store.alertPreferences,
                now: beforeQuiet,
                calendar: utc
            )
        )
        let insideQuietSnooze = try XCTUnwrap(
            NotificationActionRouter.snoozeRequestIfAllowed(
                from: NotificationSnoozePayload(
                    requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "drugReady.late"),
                    title: "Drug Ready!",
                    body: "Fires inside quiet hours",
                    categoryIdentifier: NotificationType.drugReady.rawValue,
                    userInfo: [:]
                ),
                duration: .fiveMinutes,
                sound: .default,
                preferences: store.alertPreferences,
                now: nearQuiet,
                calendar: utc
            )
        )

        let reconciliationsBeforeQuiet = notifier.pendingSnoozeReconciliations.count
        store.alertPreferences.quietHoursStartMinutes = 23 * 60
        store.alertPreferences.quietHoursEndMinutes = 7 * 60
        store.alertPreferences.quietHoursEnabled = true

        XCTAssertGreaterThan(notifier.pendingSnoozeReconciliations.count, reconciliationsBeforeQuiet)
        let quietReconciliation = try XCTUnwrap(notifier.pendingSnoozeReconciliations.last)
        let cancelledOnQuiet = NotificationActionRouter.suppressedPendingSnoozeIdentifiers(
            in: [earlySnooze, insideQuietSnooze],
            preferences: quietReconciliation.preferences,
            now: quietReconciliation.now,
            calendar: quietReconciliation.calendar
        )
        XCTAssertEqual(cancelledOnQuiet, ["snooze.drugReady.late"])
    }

    func testSnoozeDuringSuppressionRetainsCriticalBypassAndPreventsDuplicates() throws {
        let utc = makeCalendar(timeZoneID: "UTC")
        let noon = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)

        var prefs = AlertPreferences()
        prefs.mutedUntil = noon.addingTimeInterval(30 * 60)
        prefs.allowCriticalAlertsDuringQuietHours = true

        let routinePayload = NotificationSnoozePayload(
            requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "drugReady.1"),
            title: "Drug Ready!",
            body: "Drug cooldown has ended",
            categoryIdentifier: NotificationType.drugReady.rawValue,
            userInfo: [:]
        )
        let criticalPayload = NotificationSnoozePayload(
            requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "chainExpiring"),
            title: "Chain Expiring!",
            body: "Chain timeout in 45 seconds!",
            categoryIdentifier: NotificationType.chainExpiring.rawValue,
            userInfo: [:]
        )

        // Snoozing a routine alert whose fire date falls inside the mute is suppressed.
        XCTAssertNil(
            NotificationActionRouter.snoozeRequestIfAllowed(
                from: routinePayload,
                duration: .fiveMinutes,
                sound: .default,
                preferences: prefs,
                now: noon.addingTimeInterval(5 * 60),
                calendar: utc
            )
        )

        // Snoozing a routine alert whose fire date lands AFTER the mute ends is allowed.
        XCTAssertNotNil(
            NotificationActionRouter.snoozeRequestIfAllowed(
                from: routinePayload,
                duration: .fiveMinutes,
                sound: .default,
                preferences: prefs,
                now: noon.addingTimeInterval(27 * 60),
                calendar: utc
            )
        )

        // Critical alert bypasses active mute, keeps deterministic identifier, is not cancelled
        // by reconciliation, and presents banner + sound at fire time.
        let criticalSnooze = try XCTUnwrap(
            NotificationActionRouter.snoozeRequestIfAllowed(
                from: criticalPayload,
                duration: .fiveMinutes,
                sound: .default,
                preferences: prefs,
                now: noon.addingTimeInterval(5 * 60),
                calendar: utc
            )
        )
        XCTAssertEqual(criticalSnooze.identifier, "snooze.chainExpiring")
        XCTAssertEqual(
            NotificationActionRouter.snoozeIdentifier(for: criticalSnooze.identifier),
            "snooze.chainExpiring"
        )
        XCTAssertTrue(
            NotificationActionRouter.suppressedPendingSnoozeIdentifiers(
                in: [criticalSnooze],
                preferences: prefs,
                now: noon.addingTimeInterval(6 * 60),
                calendar: utc
            ).isEmpty
        )
        XCTAssertEqual(
            NotificationActionRouter.presentationOptions(
                for: criticalSnooze,
                preferences: prefs,
                now: noon.addingTimeInterval(10 * 60),
                calendar: utc
            ),
            [.banner, .sound]
        )

        // Disabling critical bypass or masterEnabled suppresses and cancels critical snoozes too.
        prefs.allowCriticalAlertsDuringQuietHours = false
        XCTAssertNil(
            NotificationActionRouter.snoozeRequestIfAllowed(
                from: criticalPayload,
                duration: .fiveMinutes,
                sound: .default,
                preferences: prefs,
                now: noon.addingTimeInterval(5 * 60),
                calendar: utc
            )
        )
        XCTAssertEqual(
            NotificationActionRouter.suppressedPendingSnoozeIdentifiers(
                in: [criticalSnooze],
                preferences: prefs,
                now: noon.addingTimeInterval(6 * 60),
                calendar: utc
            ),
            ["snooze.chainExpiring"]
        )
        XCTAssertEqual(
            NotificationActionRouter.presentationOptions(
                for: criticalSnooze,
                preferences: prefs,
                now: noon.addingTimeInterval(10 * 60),
                calendar: utc
            ),
            []
        )

        prefs.allowCriticalAlertsDuringQuietHours = true
        prefs.masterEnabled = false
        XCTAssertEqual(
            NotificationActionRouter.suppressedPendingSnoozeIdentifiers(
                in: [criticalSnooze],
                preferences: prefs,
                now: noon.addingTimeInterval(6 * 60),
                calendar: utc
            ),
            ["snooze.chainExpiring"]
        )
        XCTAssertEqual(
            NotificationActionRouter.presentationOptions(
                for: criticalSnooze,
                preferences: prefs,
                now: noon.addingTimeInterval(10 * 60),
                calendar: utc
            ),
            []
        )
    }

    func testDelayedAndReorderedReconciliationCallbacksAcrossMuteThenResumePreservePermittedSnoozes() throws {
        let utc = makeCalendar(timeZoneID: "UTC")
        let noon = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)

        let fakeCenter = DelayedPendingSnoozeCenter()
        let coordinator = PendingSnoozeCoordinator()

        let drugPayload = NotificationSnoozePayload(
            requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "drugReady.1"),
            title: "Drug Ready!",
            body: "Drug cooldown has ended",
            categoryIdentifier: NotificationType.drugReady.rawValue,
            userInfo: [:]
        )
        let initialSnooze = try XCTUnwrap(
            coordinator.replaceSnooze(
                payload: drugPayload,
                sound: .default,
                now: noon,
                calendar: utc,
                center: fakeCenter.center
            )
        )
        XCTAssertEqual(fakeCenter.pendingIdentifiers, [initialSnooze.identifier])
        fakeCenter.removedBatches.removeAll()

        // 1. User selects Mute 30 min at 12:01 -> reconciliation #1 snapshots pending requests.
        var mutedPrefs = AlertPreferences()
        mutedPrefs.mutedUntil = noon.addingTimeInterval(31 * 60)
        coordinator.reconcilePendingSnoozes(
            preferences: mutedPrefs,
            now: noon.addingTimeInterval(60),
            calendar: utc,
            center: fakeCenter.center
        )
        XCTAssertEqual(fakeCenter.queuedCallbacks.count, 1)

        // 2. User immediately clicks Resume before callback #1 completes -> reconciliation #2 starts.
        let resumedPrefs = AlertPreferences()
        coordinator.reconcilePendingSnoozes(
            preferences: resumedPrefs,
            now: noon.addingTimeInterval(61),
            calendar: utc,
            center: fakeCenter.center
        )
        XCTAssertEqual(fakeCenter.queuedCallbacks.count, 2)

        // 3. Reordered delivery: callback #2 (Resume) completes FIRST, then user replaces the
        //    snooze using the same deterministic identifier, then stale callback #1 (Mute) runs.
        fakeCenter.completeCallback(at: 1)
        XCTAssertTrue(fakeCenter.removedBatches.isEmpty)
        XCTAssertEqual(fakeCenter.pendingIdentifiers, ["snooze.drugReady.1"])

        let replacementSnooze = try XCTUnwrap(
            coordinator.replaceSnooze(
                payload: drugPayload,
                sound: .default,
                now: noon.addingTimeInterval(2 * 60),
                calendar: utc,
                center: fakeCenter.center
            )
        )
        XCTAssertEqual(replacementSnooze.identifier, "snooze.drugReady.1")
        fakeCenter.removedBatches.removeAll()

        // Stale Mute callback #1 finally arrives -> MUST be discarded and leave replacement intact.
        fakeCenter.completeCallback(at: 0)
        XCTAssertTrue(fakeCenter.removedBatches.isEmpty)
        XCTAssertEqual(fakeCenter.pendingIdentifiers, ["snooze.drugReady.1"])
        XCTAssertEqual(
            fakeCenter.pendingRequest(for: "snooze.drugReady.1")?.content.userInfo[NotificationUserInfoKey.snoozeFireDate] as? TimeInterval,
            replacementSnooze.content.userInfo[NotificationUserInfoKey.snoozeFireDate] as? TimeInterval
        )
    }

    func testSnoozeReplacementDuringInFlightMuteReconciliationRetriesFreshSnapshotAndKeepsPermittedReplacement() throws {
        let utc = makeCalendar(timeZoneID: "UTC")
        let noon = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)

        let fakeCenter = DelayedPendingSnoozeCenter()
        let coordinator = PendingSnoozeCoordinator()

        let drugPayload = NotificationSnoozePayload(
            requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "drugReady.1"),
            title: "Drug Ready!",
            body: "Drug cooldown has ended",
            categoryIdentifier: NotificationType.drugReady.rawValue,
            userInfo: [:]
        )
        let nervePayload = NotificationSnoozePayload(
            requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "nerve.1"),
            title: "Nerve Full!",
            body: "Nerve bar is full",
            categoryIdentifier: NotificationType.nerve.rawValue,
            userInfo: [:]
        )

        _ = try XCTUnwrap(
            coordinator.replaceSnooze(
                payload: drugPayload,
                sound: .default,
                now: noon,
                calendar: utc,
                center: fakeCenter.center
            )
        )
        _ = try XCTUnwrap(
            coordinator.replaceSnooze(
                payload: nervePayload,
                sound: .default,
                now: noon.addingTimeInterval(60),
                calendar: utc,
                center: fakeCenter.center
            )
        )
        fakeCenter.removedBatches.removeAll()

        // Mute until 12:30 -> callback #1 captures stale snapshot [drug @ 12:05, nerve @ 12:06].
        var mutedPrefs = AlertPreferences()
        mutedPrefs.mutedUntil = noon.addingTimeInterval(30 * 60)
        coordinator.reconcilePendingSnoozes(
            preferences: mutedPrefs,
            now: noon.addingTimeInterval(2 * 60),
            calendar: utc,
            center: fakeCenter.center
        )
        XCTAssertEqual(fakeCenter.queuedCallbacks.count, 1)

        // Before callback #1 runs, user re-snoozes drugReady.1 at 12:27 (fires at 12:32, after mute).
        let permittedReplacement = try XCTUnwrap(
            coordinator.replaceSnooze(
                payload: drugPayload,
                sound: .default,
                now: noon.addingTimeInterval(27 * 60),
                calendar: utc,
                center: fakeCenter.center
            )
        )
        XCTAssertEqual(permittedReplacement.identifier, "snooze.drugReady.1")
        fakeCenter.removedBatches.removeAll()

        // Callback #1 runs -> sees version changed without a newer reconcile, discards stale
        // snapshot (does NOT remove snooze.drugReady.1) and enqueues a fresh retry pass.
        fakeCenter.completeCallback(at: 0)
        XCTAssertTrue(fakeCenter.removedBatches.isEmpty)
        XCTAssertEqual(fakeCenter.queuedCallbacks.count, 1)

        // Fresh retry callback runs with current pending requests [drug @ 12:32, nerve @ 12:06] ->
        // removes ONLY snooze.nerve.1 and preserves permitted snooze.drugReady.1.
        fakeCenter.completeCallback(at: 0)
        XCTAssertEqual(fakeCenter.removedBatches, [["snooze.nerve.1"]])
        XCTAssertEqual(fakeCenter.pendingIdentifiers, ["snooze.drugReady.1"])
    }

    func testDelayedReconciliationCallbackDoesNotRemoveCriticalSnoozeAfterEnablingCriticalBypass() throws {
        let utc = makeCalendar(timeZoneID: "UTC")
        let noon = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)

        let fakeCenter = DelayedPendingSnoozeCenter()
        let coordinator = PendingSnoozeCoordinator()

        let criticalPayload = NotificationSnoozePayload(
            requestIdentifier: NotificationActionRouter.snoozeIdentifier(for: "chainExpiring"),
            title: "Chain Expiring!",
            body: "Chain timeout in 45 seconds!",
            categoryIdentifier: NotificationType.chainExpiring.rawValue,
            userInfo: [:]
        )
        _ = try XCTUnwrap(
            coordinator.replaceSnooze(
                payload: criticalPayload,
                sound: .default,
                now: noon,
                calendar: utc,
                center: fakeCenter.center
            )
        )
        fakeCenter.removedBatches.removeAll()

        // Mute with critical bypass disabled -> callback #1 would suppress chainExpiring.
        var noBypassPrefs = AlertPreferences()
        noBypassPrefs.mutedUntil = noon.addingTimeInterval(30 * 60)
        noBypassPrefs.allowCriticalAlertsDuringQuietHours = false
        coordinator.reconcilePendingSnoozes(
            preferences: noBypassPrefs,
            now: noon.addingTimeInterval(60),
            calendar: utc,
            center: fakeCenter.center
        )

        // Enable critical bypass before callback #1 completes -> callback #2 permits chainExpiring.
        var withBypassPrefs = noBypassPrefs
        withBypassPrefs.allowCriticalAlertsDuringQuietHours = true
        coordinator.reconcilePendingSnoozes(
            preferences: withBypassPrefs,
            now: noon.addingTimeInterval(61),
            calendar: utc,
            center: fakeCenter.center
        )
        XCTAssertEqual(fakeCenter.queuedCallbacks.count, 2)

        // Complete newer callback first, then stale callback -> critical snooze remains intact.
        fakeCenter.completeCallback(at: 1)
        fakeCenter.completeCallback(at: 0)
        XCTAssertTrue(fakeCenter.removedBatches.isEmpty)
        XCTAssertEqual(fakeCenter.pendingIdentifiers, ["snooze.chainExpiring"])
    }

    // MARK: - Suppressed alert digest

    private func makeDigestStore(
        defaults: UserDefaults,
        notifier: RecordingNotifier,
        clock: MutableTimeSource
    ) -> NotificationSettingsStore {
        NotificationSettingsStore(
            defaults: defaults,
            notifier: notifier,
            time: clock,
            calendar: makeCalendar(timeZoneID: "UTC")
        )
    }

    func testSuppressedAlertsArriveAsOneDigestWhenMuteEnds() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let notifier = RecordingNotifier()
        let store = makeDigestStore(defaults: .createMockDefaults(), notifier: notifier, clock: clock)

        store.muteAlerts(for: .thirtyMinutes)
        store.sendAlert(title: "Drug Ready", body: "Ready", type: .drugReady)
        store.sendAlert(title: "Drug Ready", body: "Ready", type: .drugReady)
        store.sendAlert(title: "1 new message", body: "Inbox", type: .newMessage, identifier: "newMessage")
        store.sendAlert(title: "2 new messages", body: "Inbox", type: .newMessage, identifier: "newMessage")
        XCTAssertTrue(notifier.sent.isEmpty)
        XCTAssertEqual(store.suppressedAlerts.map(\.title), ["Drug Ready", "2 new messages"])

        clock.advance(30 * 60 + 1)
        store.handleSuppressionWindowEnd()

        XCTAssertEqual(notifier.sent.map(\.title), ["2 alerts while muted"])
        XCTAssertEqual(notifier.sent.first?.body, "2 new messages, Drug Ready")
        XCTAssertTrue(store.suppressedAlerts.isEmpty)
        store.handleSuppressionWindowEnd()
        XCTAssertEqual(notifier.sent.count, 1, "the digest is delivered once")
    }

    func testQuietHoursQueueSurvivesRelaunchAndIsDeliveredAfterTheyEnd() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 23, minute: 30, calendar: utc))
        let defaults = UserDefaults.createMockDefaults()
        let store = makeDigestStore(defaults: defaults, notifier: RecordingNotifier(), clock: clock)
        store.alertPreferences.quietHoursEnabled = true
        store.sendAlert(title: "Drug Ready", body: "Ready", type: .drugReady)

        clock.set(makeDate(year: 2026, month: 6, day: 11, hour: 7, minute: 1, calendar: utc))
        let notifier = RecordingNotifier()
        let relaunched = makeDigestStore(defaults: defaults, notifier: notifier, clock: clock)

        XCTAssertEqual(notifier.sent.map(\.title), ["1 alert while muted"])
        XCTAssertTrue(relaunched.suppressedAlerts.isEmpty)
    }

    func testDisabledAlertsAreNeverQueuedAndTheQueueIsCappedAndCleared() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let notifier = RecordingNotifier()
        let store = makeDigestStore(defaults: .createMockDefaults(), notifier: notifier, clock: clock)
        store.alertPreferences.stakeoutEnabled = false
        store.muteAlerts(for: .oneHour)

        store.sendAlert(title: "Target", body: "Okay", type: .stakeout)
        XCTAssertTrue(store.suppressedAlerts.isEmpty)

        for index in 0..<(NotificationSettingsStore.suppressedAlertsLimit + 5) {
            store.sendAlert(title: "Forum \(index)", body: "New", type: .forumNewPosts)
        }
        XCTAssertEqual(store.suppressedAlerts.count, NotificationSettingsStore.suppressedAlertsLimit)
        XCTAssertEqual(store.suppressedAlerts.first?.title, "Forum 5")

        store.resetDeduplicationForAPIKeyChange()
        XCTAssertTrue(store.suppressedAlerts.isEmpty, "a new account never sees the old one's alerts")
        store.resumeAlerts()
        XCTAssertTrue(notifier.sent.isEmpty)
    }

    func testAdvanceAlertsRespectSuppressionAtTheirFireDateAndResync() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let notifier = RecordingNotifier()
        let store = makeDigestStore(defaults: .createMockDefaults(), notifier: notifier, clock: clock)
        let ends = CooldownEnds(
            drugEndsAt: Int(start.timeIntervalSince1970) + 20 * 60,
            boosterEndsAt: 0,
            medicalEndsAt: 0
        )
        store.onCooldownReleaseAlertPreferencesChanged = { [weak store] in
            store?.syncScheduledCooldownAndReleaseNotifications(
                cooldownEnds: ends,
                status: nil,
                serverClock: .synchronized
            )
        }
        let identifier = NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug)

        store.alertPreferences.drugReadyLeadSeconds = 60
        XCTAssertEqual(notifier.scheduled, [identifier])

        store.muteAlerts(for: .thirtyMinutes)
        XCTAssertTrue(notifier.cancelled.flatMap { $0 }.contains(identifier))
        XCTAssertEqual(notifier.scheduled, [identifier])

        store.resumeAlerts()
        XCTAssertEqual(notifier.scheduled, [identifier, identifier])
    }

    func testCooldownReleaseAndLandingTogglesGateSendAlertAndDigest() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let notifier = RecordingNotifier()
        let store = makeDigestStore(defaults: .createMockDefaults(), notifier: notifier, clock: clock)
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = false

        store.muteAlerts(for: .thirtyMinutes)
        store.sendAlert(title: "Drug Ready", body: "Ready", type: .drugReady)
        store.sendAlert(title: "Medical Ready", body: "Ready", type: .medicalReady)
        store.sendAlert(title: "Booster Ready", body: "Ready", type: .boosterReady)
        store.sendAlert(title: "Released", body: "Out", type: .released)
        store.sendAlert(title: "Landed", body: "Arrived", type: .landed)
        XCTAssertEqual(store.suppressedAlerts.count, 5)

        store.alertPreferences.drugReadyEnabled = false
        store.alertPreferences.medicalReadyEnabled = false
        store.alertPreferences.boosterReadyEnabled = false
        store.alertPreferences.releasedEnabled = false
        store.alertPreferences.landedEnabled = false

        clock.advance(30 * 60 + 1)
        store.handleSuppressionWindowEnd()

        XCTAssertTrue(notifier.sent.isEmpty, "alerts disabled before mute ends must be dropped from the digest")
        XCTAssertTrue(store.suppressedAlerts.isEmpty)

        store.sendAlert(title: "Drug Ready", body: "Ready", type: .drugReady)
        store.sendAlert(title: "Medical Ready", body: "Ready", type: .medicalReady)
        store.sendAlert(title: "Booster Ready", body: "Ready", type: .boosterReady)
        store.sendAlert(title: "Released", body: "Out", type: .released)
        store.sendAlert(title: "Landed", body: "Arrived", type: .landed)
        XCTAssertTrue(notifier.sent.isEmpty, "disabled cooldown, release, and landing alerts must not send")
    }

    func testChainExpiringToggleAndThresholdsGateSendAlertAndDigest() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let notifier = RecordingNotifier()
        let store = makeDigestStore(defaults: .createMockDefaults(), notifier: notifier, clock: clock)
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = false

        // Disabling chainExpiringEnabled drops queued chain alerts and blocks new sends.
        store.muteAlerts(for: .thirtyMinutes)
        store.sendAlert(title: "Chain Expiring", body: "60s left", type: .chainExpiring)
        XCTAssertEqual(store.suppressedAlerts.count, 1)

        store.alertPreferences.chainExpiringEnabled = false
        clock.advance(30 * 60 + 1)
        store.handleSuppressionWindowEnd()
        XCTAssertTrue(notifier.sent.isEmpty)

        store.sendAlert(title: "Chain Expiring", body: "60s left", type: .chainExpiring)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Re-enabling chainExpiringEnabled with all thresholds disabled still blocks chain alerts.
        store.alertPreferences.chainExpiringEnabled = true
        store.muteAlerts(for: .thirtyMinutes)
        store.sendAlert(title: "Chain Expiring", body: "60s left", type: .chainExpiring)
        XCTAssertEqual(store.suppressedAlerts.count, 1)

        for index in store.alertPreferences.chainThresholds.indices {
            store.alertPreferences.chainThresholds[index].enabled = false
        }
        clock.advance(30 * 60 + 1)
        store.handleSuppressionWindowEnd()
        XCTAssertTrue(notifier.sent.isEmpty, "chain alerts must be dropped when all thresholds are disabled")

        store.sendAlert(title: "Chain Expiring", body: "60s left", type: .chainExpiring)
        XCTAssertTrue(notifier.sent.isEmpty)
    }

    func testBarAndTravelRulesGateSendAlertAndDigest() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let notifier = RecordingNotifier()
        let store = makeDigestStore(defaults: .createMockDefaults(), notifier: notifier, clock: clock)
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = false

        // Default rules have happy and life disabled.
        store.sendAlert(title: "Happy Full", body: "100%", type: .happy)
        store.sendAlert(title: "Life Low", body: "10%", type: .life)
        XCTAssertTrue(notifier.sent.isEmpty)

        // Enable all bar rules (including both energy rules) and queue alerts while muted.
        for index in store.notificationRules.indices {
            store.notificationRules[index].enabled = true
        }
        store.muteAlerts(for: .thirtyMinutes)
        store.sendAlert(title: "Energy Full", body: "100%", type: .energy)
        store.sendAlert(title: "Nerve Full", body: "100%", type: .nerve)
        store.sendAlert(title: "Happy Full", body: "100%", type: .happy)
        store.sendAlert(title: "Life Low", body: "10%", type: .life)
        store.sendAlert(title: "Landing Soon", body: "1m", type: .travelApproaching)
        XCTAssertEqual(store.suppressedAlerts.count, 5)

        // Disable one energy rule (leaving the other enabled) and disable all nerve, happy, life, and travel rules.
        for index in store.notificationRules.indices {
            let rule = store.notificationRules[index]
            if rule.id == "energy_full" || rule.barType != .energy {
                store.notificationRules[index].enabled = false
            }
        }
        for index in store.travelNotificationSettings.indices {
            store.travelNotificationSettings[index].enabled = false
        }

        clock.advance(30 * 60 + 1)
        store.handleSuppressionWindowEnd()

        XCTAssertEqual(notifier.sent.map(\.title), ["1 alert while muted"])
        XCTAssertEqual(notifier.sent.first?.body, "Energy Full")

        // Disabling the remaining energy rule gates all bar and travel sends.
        for index in store.notificationRules.indices {
            store.notificationRules[index].enabled = false
        }
        store.sendAlert(title: "Energy High", body: "80%", type: .energy)
        store.sendAlert(title: "Nerve Full", body: "100%", type: .nerve)
        store.sendAlert(title: "Happy Full", body: "100%", type: .happy)
        store.sendAlert(title: "Life Low", body: "10%", type: .life)
        store.sendAlert(title: "Landing Soon", body: "1m", type: .travelApproaching)
        XCTAssertEqual(notifier.sent.count, 1)
    }

    func testExternalAlertTypesGateSendAlertAndDigestThroughAppState() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let notifier = RecordingNotifier()
        let app = AppState(
            connectivity: ControllableConnectivity(),
            defaults: .createMockDefaults(),
            time: clock,
            notifier: notifier
        )

        let externalTypes: [NotificationType] = [
            .ocOpportunity,
            .stockBonus,
            .tradeChanged,
            .stockPriceAlert,
            .priceAlert,
            .forumNewPosts,
            .factionNewThread
        ]

        // All external alert sources are disabled by default.
        for type in externalTypes {
            app.sendAlert(title: type.rawValue, body: "Body", type: type)
        }
        XCTAssertTrue(notifier.sent.isEmpty)

        // Enable every external alert source and queue them during mute.
        app.companion.setAlerts(.recruiting, true)
        app.companion.setAlerts(.stocks, true)
        app.companion.setAlerts(.trades, true)
        app.companion.setStockPriceAlert(
            stockId: 1,
            acronym: "SYMP",
            name: "Symbiotic Ltd.",
            priceFalls: nil,
            priceReaches: 700.0
        )
        app.watchlist.items = [
            WatchlistItem(
                id: 206,
                name: "Xanax",
                lowestPrice: 0,
                lowestPriceQuantity: 0,
                secondLowestPrice: 0,
                lastUpdated: nil,
                error: nil,
                priceThreshold: 800_000
            )
        ]
        app.forumWatch.threads = [
            WatchedThread(id: 100, title: "Faction Thread", notificationsEnabled: true)
        ]
        app.forumWatch.setCategory(42)
        app.forumWatch.setCategoryMonitoring(true)

        app.muteAlerts(for: .thirtyMinutes)
        for type in externalTypes {
            app.sendAlert(title: type.rawValue, body: "Body", type: type)
        }
        XCTAssertEqual(app.notifications.suppressedAlerts.count, externalTypes.count)

        // Disable every external alert source before mute ends.
        app.companion.setAlerts(.recruiting, false)
        app.companion.setAlerts(.stocks, false)
        app.companion.setAlerts(.trades, false)
        app.companion.setStockPriceAlert(
            stockId: 1,
            acronym: "SYMP",
            name: "Symbiotic Ltd.",
            priceFalls: nil,
            priceReaches: 700.0,
            isEnabled: false
        )
        app.watchlist.items[0].priceThreshold = nil
        app.forumWatch.threads[0].notificationsEnabled = false
        app.forumWatch.setCategoryMonitoring(false)

        clock.advance(30 * 60 + 1)
        app.notifications.handleSuppressionWindowEnd()

        XCTAssertTrue(notifier.sent.isEmpty, "externally disabled alerts must be filtered from the digest")
        XCTAssertTrue(app.notifications.suppressedAlerts.isEmpty)
    }

    func testStartupHydrationAppliesBarAndTravelRulesBeforeDeliveringSuppressedDigest() async {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let defaults = UserDefaults.createMockDefaults()

        let store = makeDigestStore(defaults: defaults, notifier: RecordingNotifier(), clock: clock)
        store.alertPreferences.allowCriticalAlertsDuringQuietHours = false
        store.muteAlerts(for: .thirtyMinutes)
        store.sendAlert(title: "Energy Full", body: "100%", type: .energy)
        store.sendAlert(title: "Landing Soon", body: "1m", type: .travelApproaching)
        XCTAssertEqual(store.suppressedAlerts.count, 2)

        for index in store.notificationRules.indices where store.notificationRules[index].barType == .energy {
            store.notificationRules[index].enabled = false
        }
        store.saveNotificationRules()
        for index in store.travelNotificationSettings.indices {
            store.travelNotificationSettings[index].enabled = false
        }
        store.saveTravelNotificationSettings()

        clock.advance(30 * 60 + 1)

        let notifier = RecordingNotifier()
        let relaunched = AppState(
            connectivity: ControllableConnectivity(),
            defaults: defaults,
            time: clock,
            notifier: notifier
        )
        await relaunched.waitForHydration()

        XCTAssertTrue(
            notifier.sent.isEmpty,
            "startup hydration must apply persisted bar and travel rules before delivering suppressed digests"
        )
        XCTAssertTrue(relaunched.notifications.suppressedAlerts.isEmpty)
    }

    func testExpiredMuteRetainsPersistedStockPriceAlertUntilCredentialHydrationCompletes() async {
        let utc = makeCalendar(timeZoneID: "UTC")
        let clock = MutableTimeSource(makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc))
        let defaults = UserDefaults.createMockDefaults()
        let apiKey = "account-scoped-stock-key"

        // Seed an authenticated session with an account-scoped stock price alert and a muted alert.
        let seedSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: InMemoryAPIKeyStore(apiKey),
            hydrateSynchronously: true
        )
        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            accountSession: seedSession,
            notifier: RecordingNotifier(),
            hydratePersistedStateSynchronously: true
        )
        seedApp.companion.setStockPriceAlert(
            stockId: 1,
            acronym: "SYMP",
            name: "Symbiotic Ltd.",
            priceFalls: nil,
            priceReaches: 700.0
        )
        seedApp.muteAlerts(for: .thirtyMinutes)
        seedApp.sendAlert(title: "SYMP Reached $700", body: "Target hit", type: .stockPriceAlert)
        XCTAssertEqual(seedApp.notifications.suppressedAlerts.count, 1)

        // Advance past mute expiry before relaunch.
        clock.advance(30 * 60 + 1)

        // Relaunch with asynchronous credential hydration held open.
        let heldStore = HeldAPIKeyStore(apiKey)
        let relaunchedSession = AccountSessionStore(
            defaults: defaults,
            credentialStore: heldStore,
            hydrateSynchronously: false
        )
        let notifier = RecordingNotifier()
        let relaunched = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            accountSession: relaunchedSession,
            notifier: notifier
        )
        defer { relaunched.stopPolling() }

        let credentialTask = Task {
            await relaunched.hydrateCredentialsIfNeeded()
        }

        // Wait for persisted-state hydration to finish while credentials are still held.
        await relaunched.persistedStateHydrationTask?.value
        XCTAssertFalse(relaunched.isHydratingPersistedState)
        XCTAssertTrue(relaunched.accountSession.isHydratingCredentials)
        XCTAssertFalse(relaunched.companion.hasConfiguredStockPriceTargets)
        XCTAssertTrue(
            notifier.sent.isEmpty,
            "suppressed digest must not be delivered before credential hydration finishes"
        )
        XCTAssertEqual(
            relaunched.notifications.suppressedAlerts.map(\.title),
            ["SYMP Reached $700"],
            "persisted account-scoped stock alert must be retained while credential hydration is pending"
        )

        // Release credential hydration -> companion reloads account-scoped stock rules and delivers digest.
        heldStore.release()
        await credentialTask.value

        XCTAssertFalse(relaunched.accountSession.isHydratingCredentials)
        XCTAssertTrue(relaunched.companion.hasConfiguredStockPriceTargets)
        XCTAssertEqual(notifier.sent.map(\.title), ["1 alert while muted"])
        XCTAssertEqual(notifier.sent.first?.body, "SYMP Reached $700")
        XCTAssertEqual(notifier.sent.first?.type, .stockPriceAlert)
        XCTAssertTrue(relaunched.notifications.suppressedAlerts.isEmpty)
    }

    // MARK: - Pre-Poll Advance Alert Cancellation

    func testPrePollSuppressionToggleAndSoundChangesCancelPersistedCooldownAndReleaseAlerts() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let baseUnix = Int(start.timeIntervalSince1970)
        let ends = CooldownEnds(
            drugEndsAt: baseUnix + 20 * 60,
            boosterEndsAt: baseUnix + 25 * 60,
            medicalEndsAt: baseUnix + 15 * 60
        )
        let status = Status(
            description: "In hospital",
            details: nil,
            state: "Hospital",
            until: baseUnix + 18 * 60
        )
        let allIdentifiers: Set<String> = [
            NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug),
            NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.medical),
            NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.booster),
            NotificationSettingsStore.releaseAdvanceNotificationIdentifier,
        ]

        func seedAndRelaunch() -> (store: NotificationSettingsStore, notifier: RecordingNotifier) {
            let defaults = UserDefaults.createMockDefaults()
            let clock = MutableTimeSource(start)
            let seedNotifier = RecordingNotifier()
            let seedStore = makeDigestStore(defaults: defaults, notifier: seedNotifier, clock: clock)
            seedStore.alertPreferences.drugReadyLeadSeconds = 60
            seedStore.alertPreferences.medicalReadyLeadSeconds = 60
            seedStore.alertPreferences.boosterReadyLeadSeconds = 60
            seedStore.alertPreferences.releasedLeadSeconds = 60
            seedStore.syncScheduledCooldownAndReleaseNotifications(
                cooldownEnds: ends,
                status: status,
                serverClock: .synchronized
            )
            XCTAssertEqual(Set(seedNotifier.scheduled), allIdentifiers)

            let relaunchedNotifier = RecordingNotifier()
            let relaunched = makeDigestStore(defaults: defaults, notifier: relaunchedNotifier, clock: clock)
            relaunched.onCooldownReleaseAlertPreferencesChanged = { [weak relaunched] in
                relaunched?.syncScheduledCooldownAndReleaseNotifications(
                    cooldownEnds: nil,
                    status: nil,
                    serverClock: .synchronized
                )
            }
            return (relaunched, relaunchedNotifier)
        }

        // 1. Quick Mute before first poll cancels all persisted advance alerts; resuming + polling reschedules them.
        do {
            let (store, notifier) = seedAndRelaunch()
            store.muteAlerts(for: .thirtyMinutes)
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)

            store.resumeAlerts()
            store.syncScheduledCooldownAndReleaseNotifications(
                cooldownEnds: ends,
                status: status,
                serverClock: .synchronized
            )
            XCTAssertEqual(Set(notifier.scheduled), allIdentifiers)
        }

        // 2. Quiet Hours before first poll cancels all persisted advance alerts.
        do {
            let (store, notifier) = seedAndRelaunch()
            store.alertPreferences.quietHoursStartMinutes = 11 * 60
            store.alertPreferences.quietHoursEndMinutes = 14 * 60
            store.alertPreferences.quietHoursEnabled = true
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)
        }

        // 3. Disabling one alert toggle before first poll fails closed, and the next poll reschedules only eligible alerts.
        do {
            let (store, notifier) = seedAndRelaunch()
            store.alertPreferences.drugReadyEnabled = false
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)

            store.syncScheduledCooldownAndReleaseNotifications(
                cooldownEnds: ends,
                status: status,
                serverClock: .synchronized
            )
            let expectedRemaining = allIdentifiers.subtracting([
                NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug),
            ])
            XCTAssertEqual(Set(notifier.scheduled), expectedRemaining)
        }

        // 4. Silencing notification sound before first poll cancels armed alerts; next poll reschedules with .none sound.
        do {
            let (store, notifier) = seedAndRelaunch()
            store.alertPreferences.sound = .none
            XCTAssertEqual(Set(notifier.cancelled.flatMap { $0 }), allIdentifiers)

            store.syncScheduledCooldownAndReleaseNotifications(
                cooldownEnds: ends,
                status: status,
                serverClock: .synchronized
            )
            XCTAssertEqual(Set(notifier.scheduled), allIdentifiers)
            XCTAssertTrue(notifier.scheduledEntries.allSatisfy { $0.sound == .none })
        }
    }

    func testAsyncStartupHydrationPreservesPersistedCooldownAndReleaseAlertsBeforeFirstPoll() async {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let defaults = UserDefaults.createMockDefaults()
        let baseUnix = Int(start.timeIntervalSince1970)
        let ends = CooldownEnds(
            drugEndsAt: baseUnix + 20 * 60,
            boosterEndsAt: 0,
            medicalEndsAt: 0
        )
        let status = Status(
            description: "In hospital",
            details: nil,
            state: "Hospital",
            until: baseUnix + 18 * 60
        )

        let seedNotifier = RecordingNotifier()
        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            notifier: seedNotifier,
            hydratePersistedStateSynchronously: true
        )
        seedApp.alertPreferences.drugReadyLeadSeconds = 60
        seedApp.alertPreferences.releasedLeadSeconds = 60
        seedApp.alertPreferences.sound = .ping
        seedApp.notifications.syncScheduledCooldownAndReleaseNotifications(
            cooldownEnds: ends,
            status: status,
            serverClock: .synchronized
        )
        let expectedIDs: Set<String> = [
            NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug),
            NotificationSettingsStore.releaseAdvanceNotificationIdentifier,
        ]
        XCTAssertEqual(Set(seedNotifier.scheduled), expectedIDs)

        let relaunchedNotifier = RecordingNotifier()
        let relaunched = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            notifier: relaunchedNotifier,
            hydratePersistedStateSynchronously: false
        )
        await relaunched.waitForHydration()

        XCTAssertEqual(relaunched.alertPreferences.drugReadyLeadSeconds, 60)
        XCTAssertEqual(relaunched.alertPreferences.sound, .ping)
        XCTAssertTrue(
            relaunchedNotifier.cancelled.isEmpty,
            "async startup hydration must not cancel persisted cooldown and release alerts before the first poll"
        )

        // When the same live state arrives, persisted dedup epochs prevent duplicate scheduling.
        relaunched.notifications.syncScheduledCooldownAndReleaseNotifications(
            cooldownEnds: ends,
            status: status,
            serverClock: .synchronized
        )
        XCTAssertTrue(relaunchedNotifier.scheduled.isEmpty)
    }

    func testBackupRestoreBeforeFirstPollCancelsPersistedAdvanceAlerts() async throws {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let clock = MutableTimeSource(start)
        let defaults = UserDefaults.createMockDefaults()
        let baseUnix = Int(start.timeIntervalSince1970)
        let ends = CooldownEnds(
            drugEndsAt: baseUnix + 20 * 60,
            boosterEndsAt: 0,
            medicalEndsAt: 0
        )
        let status = Status(
            description: "In hospital",
            details: nil,
            state: "Hospital",
            until: baseUnix + 18 * 60
        )
        let npcSnapshot = NPCLootSnapshot(
            provider: .lootRangers,
            fetchedAt: start,
            feedTimestamp: baseUnix,
            npcs: [
                NPCLootEntry(id: 15, name: "Leslie", hospOut: baseUnix - 11_760, inNextAttack: true),
            ],
            lootRangers: nil
        )

        let seedNotifier = RecordingNotifier()
        let seedApp = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            notifier: seedNotifier,
            hydratePersistedStateSynchronously: true
        )
        seedApp.npcLoot.setEnabled(true)
        seedApp.alertPreferences.npcLootLevel4Enabled = true
        seedApp.alertPreferences.npcLootLeadMinutes = 6
        seedApp.alertPreferences.drugReadyLeadSeconds = 60
        seedApp.alertPreferences.releasedLeadSeconds = 60
        seedApp.npcLoot.adoptSnapshotForTesting(npcSnapshot)
        seedApp.notifications.syncScheduledCooldownAndReleaseNotifications(
            cooldownEnds: ends,
            status: status,
            serverClock: .synchronized
        )
        let expectedIDs: Set<String> = [
            NotificationSettingsStore.npcLootNotificationIdentifier(npcID: 15, level: .level4),
            NotificationSettingsStore.cooldownAdvanceNotificationIdentifier(.drug),
            NotificationSettingsStore.releaseAdvanceNotificationIdentifier,
        ]
        XCTAssertEqual(Set(seedNotifier.scheduled), expectedIDs)

        // Capture a backup where advance alerts stay enabled but sound is silenced.
        let backupSource = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: .createMockDefaults(),
            time: clock,
            notifier: RecordingNotifier(),
            hydratePersistedStateSynchronously: true
        )
        backupSource.npcLoot.setEnabled(true)
        backupSource.alertPreferences.npcLootLevel4Enabled = true
        backupSource.alertPreferences.npcLootLeadMinutes = 6
        backupSource.alertPreferences.drugReadyLeadSeconds = 60
        backupSource.alertPreferences.releasedLeadSeconds = 60
        backupSource.alertPreferences.sound = .none
        let backup = await SettingsBackupService.captureSnapshot(from: backupSource, now: start)

        let relaunchedNotifier = RecordingNotifier()
        let relaunched = AppState(
            session: MockNetworkSession(),
            connectivity: ControllableConnectivity(connected: false),
            defaults: defaults,
            time: clock,
            notifier: relaunchedNotifier,
            hydratePersistedStateSynchronously: true
        )
        try await SettingsBackupService.apply(backup, to: relaunched)

        let cancelled = Set(relaunchedNotifier.cancelled.flatMap { $0 })
        XCTAssertTrue(
            expectedIDs.isSubset(of: cancelled),
            "backup restore before first poll must cancel persisted cooldown, release, and NPC loot advance alerts"
        )
    }

    // MARK: - AlertSuppressionEvaluator.nextTransitionDate & AlertSuppressionSchedule

    func testNextTransitionDateAndSchedule_idleAndInactiveCasesEmitZeroFutureTicks() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let now = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)

        // Active alerts: no mute, quiet hours disabled.
        let active = AlertPreferences()
        XCTAssertNil(AlertSuppressionEvaluator.nextTransitionDate(for: active, after: now, calendar: utc))
        XCTAssertEqual(
            Array(AlertSuppressionSchedule(preferences: active, calendar: utc).entries(from: now, mode: .normal)),
            [now]
        )

        // Master disabled suppresses all transitions even if mute and quiet hours are configured.
        var masterDisabled = AlertPreferences()
        masterDisabled.masterEnabled = false
        masterDisabled.mutedUntil = now.addingTimeInterval(3600)
        masterDisabled.quietHoursEnabled = true
        masterDisabled.quietHoursStartMinutes = 23 * 60
        masterDisabled.quietHoursEndMinutes = 7 * 60
        XCTAssertNil(AlertSuppressionEvaluator.nextTransitionDate(for: masterDisabled, after: now, calendar: utc))
        XCTAssertEqual(
            Array(AlertSuppressionSchedule(preferences: masterDisabled, calendar: utc).entries(from: now, mode: .normal)),
            [now]
        )

        // Equal quiet-hours bounds are inactive and emit zero future ticks.
        var equalBounds = AlertPreferences()
        equalBounds.quietHoursEnabled = true
        equalBounds.quietHoursStartMinutes = 10 * 60
        equalBounds.quietHoursEndMinutes = 10 * 60
        XCTAssertNil(AlertSuppressionEvaluator.nextTransitionDate(for: equalBounds, after: now, calendar: utc))
        XCTAssertEqual(
            Array(AlertSuppressionSchedule(preferences: equalBounds, calendar: utc).entries(from: now, mode: .normal)),
            [now]
        )

        // Already-expired mute without quiet hours emits zero future ticks.
        var expiredMute = AlertPreferences()
        expiredMute.mutedUntil = now.addingTimeInterval(-60)
        XCTAssertNil(AlertSuppressionEvaluator.nextTransitionDate(for: expiredMute, after: now, calendar: utc))
        XCTAssertEqual(
            Array(AlertSuppressionSchedule(preferences: expiredMute, calendar: utc).entries(from: now, mode: .normal)),
            [now]
        )
    }

    func testNextTransitionDateAndSchedule_temporaryMuteExpiry() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let now = makeDate(year: 2026, month: 6, day: 10, hour: 14, minute: 0, calendar: utc)
        let mutedUntil = now.addingTimeInterval(30 * 60)

        // Temporary mute alone emits exactly one future tick at mutedUntil and then stops.
        var muteOnly = AlertPreferences()
        muteOnly.mutedUntil = mutedUntil
        XCTAssertEqual(
            AlertSuppressionEvaluator.nextTransitionDate(for: muteOnly, after: now, calendar: utc),
            mutedUntil
        )
        XCTAssertNil(
            AlertSuppressionEvaluator.nextTransitionDate(for: muteOnly, after: mutedUntil, calendar: utc)
        )
        XCTAssertEqual(
            Array(AlertSuppressionSchedule(preferences: muteOnly, calendar: utc).entries(from: now, mode: .normal)),
            [now, mutedUntil]
        )

        // Temporary mute expiring inside quiet hours skips the quiet-hours start while muted,
        // then transitions to quiet-hours end and subsequent daily quiet-hours start.
        var muteIntoQuiet = AlertPreferences()
        muteIntoQuiet.quietHoursEnabled = true
        muteIntoQuiet.quietHoursStartMinutes = 23 * 60
        muteIntoQuiet.quietHoursEndMinutes = 7 * 60
        let beforeQuiet = makeDate(year: 2026, month: 6, day: 10, hour: 22, minute: 30, calendar: utc)
        let muteEndsInsideQuiet = makeDate(year: 2026, month: 6, day: 10, hour: 23, minute: 30, calendar: utc)
        let quietEnd = makeDate(year: 2026, month: 6, day: 11, hour: 7, minute: 0, calendar: utc)
        let nextQuietStart = makeDate(year: 2026, month: 6, day: 11, hour: 23, minute: 0, calendar: utc)
        muteIntoQuiet.mutedUntil = muteEndsInsideQuiet

        let entries = Array(
            AlertSuppressionSchedule(preferences: muteIntoQuiet, calendar: utc)
                .entries(from: beforeQuiet, mode: .normal)
                .prefix(4)
        )
        XCTAssertEqual(entries, [beforeQuiet, muteEndsInsideQuiet, quietEnd, nextQuietStart])
    }

    func testNextTransitionDateAndSchedule_sameDayAndMidnightWrappingQuietHours() {
        let utc = makeCalendar(timeZoneID: "UTC")

        // Same-day quiet hours: 09:00-17:00
        var sameDay = AlertPreferences()
        sameDay.quietHoursEnabled = true
        sameDay.quietHoursStartMinutes = 9 * 60
        sameDay.quietHoursEndMinutes = 17 * 60

        let morning = makeDate(year: 2026, month: 6, day: 10, hour: 8, minute: 0, calendar: utc)
        let dayStart = makeDate(year: 2026, month: 6, day: 10, hour: 9, minute: 0, calendar: utc)
        let dayEnd = makeDate(year: 2026, month: 6, day: 10, hour: 17, minute: 0, calendar: utc)
        let nextDayStart = makeDate(year: 2026, month: 6, day: 11, hour: 9, minute: 0, calendar: utc)

        let sameDayEntries = Array(
            AlertSuppressionSchedule(preferences: sameDay, calendar: utc)
                .entries(from: morning, mode: .normal)
                .prefix(4)
        )
        XCTAssertEqual(sameDayEntries, [morning, dayStart, dayEnd, nextDayStart])

        // Midnight-wrapping quiet hours: 23:00-07:00
        var overnight = AlertPreferences()
        overnight.quietHoursEnabled = true
        overnight.quietHoursStartMinutes = 23 * 60
        overnight.quietHoursEndMinutes = 7 * 60

        let noon = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let nightStart = makeDate(year: 2026, month: 6, day: 10, hour: 23, minute: 0, calendar: utc)
        let morningEnd = makeDate(year: 2026, month: 6, day: 11, hour: 7, minute: 0, calendar: utc)
        let nextNightStart = makeDate(year: 2026, month: 6, day: 11, hour: 23, minute: 0, calendar: utc)

        let overnightEntries = Array(
            AlertSuppressionSchedule(preferences: overnight, calendar: utc)
                .entries(from: noon, mode: .normal)
                .prefix(4)
        )
        XCTAssertEqual(overnightEntries, [noon, nightStart, morningEnd, nextNightStart])

        // Starting exactly on the quiet-hours start boundary advances to the end boundary.
        let atStartEntries = Array(
            AlertSuppressionSchedule(preferences: overnight, calendar: utc)
                .entries(from: nightStart, mode: .normal)
                .prefix(3)
        )
        XCTAssertEqual(atStartEntries, [nightStart, morningEnd, nextNightStart])

        // Starting exactly on the quiet-hours end boundary advances to the next start boundary.
        let atEndEntries = Array(
            AlertSuppressionSchedule(preferences: overnight, calendar: utc)
                .entries(from: morningEnd, mode: .normal)
                .prefix(2)
        )
        XCTAssertEqual(atEndEntries, [morningEnd, nextNightStart])
    }

    func testAlertSuppressionSchedule_handlesDSTSpringForwardAndFallBack() {
        let ny = makeCalendar(timeZoneID: "America/New_York")
        var prefs = AlertPreferences()
        prefs.quietHoursEnabled = true
        prefs.quietHoursStartMinutes = 23 * 60
        prefs.quietHoursEndMinutes = 7 * 60

        // Spring-forward: 2026-03-07 23:00 EST -> 2026-03-08 07:00 EDT (7 real hours).
        let springAnchor = makeDate(year: 2026, month: 3, day: 7, hour: 20, minute: 0, calendar: ny)
        let springStart = makeDate(year: 2026, month: 3, day: 7, hour: 23, minute: 0, calendar: ny)
        let springEnd = makeDate(year: 2026, month: 3, day: 8, hour: 7, minute: 0, calendar: ny)
        let springNextStart = makeDate(year: 2026, month: 3, day: 8, hour: 23, minute: 0, calendar: ny)

        let springEntries = Array(
            AlertSuppressionSchedule(preferences: prefs, calendar: ny)
                .entries(from: springAnchor, mode: .normal)
                .prefix(4)
        )
        XCTAssertEqual(springEntries, [springAnchor, springStart, springEnd, springNextStart])
        XCTAssertEqual(springEnd.timeIntervalSince(springStart), 7 * 3600, accuracy: 1)

        // Fall-back: 2026-10-31 23:00 EDT -> 2026-11-01 07:00 EST (9 real hours).
        let fallAnchor = makeDate(year: 2026, month: 10, day: 31, hour: 20, minute: 0, calendar: ny)
        let fallStart = makeDate(year: 2026, month: 10, day: 31, hour: 23, minute: 0, calendar: ny)
        let fallEnd = makeDate(year: 2026, month: 11, day: 1, hour: 7, minute: 0, calendar: ny)
        let fallNextStart = makeDate(year: 2026, month: 11, day: 1, hour: 23, minute: 0, calendar: ny)

        let fallEntries = Array(
            AlertSuppressionSchedule(preferences: prefs, calendar: ny)
                .entries(from: fallAnchor, mode: .normal)
                .prefix(4)
        )
        XCTAssertEqual(fallEntries, [fallAnchor, fallStart, fallEnd, fallNextStart])
        XCTAssertEqual(fallEnd.timeIntervalSince(fallStart), 9 * 3600, accuracy: 1)

        // Incrementing clockRevision changes schedule equality so SwiftUI rebuilds entries
        // on time-zone changes, wall-clock adjustments, and system wake/resume.
        let rev0 = AlertSuppressionSchedule(preferences: prefs, calendar: ny, clockRevision: 0)
        let rev1 = AlertSuppressionSchedule(preferences: prefs, calendar: ny, clockRevision: 1)
        XCTAssertNotEqual(rev0, rev1)
    }

    func testAlertSuppressionSchedule_handlesDSTFallBackRepeatedHour() {
        let ny = makeCalendar(timeZoneID: "America/New_York")
        let utc = makeCalendar(timeZoneID: "UTC")

        // Quiet hours 00:30–01:30 across America/New_York fall-back on 2026-11-01
        // (02:00 EDT rolls back to 01:00 EST at 06:00 UTC).
        var endsInRepeatedHour = AlertPreferences()
        endsInRepeatedHour.quietHoursEnabled = true
        endsInRepeatedHour.quietHoursStartMinutes = 30
        endsInRepeatedHour.quietHoursEndMinutes = 90

        let anchor = makeDate(year: 2026, month: 11, day: 1, hour: 4, minute: 0, calendar: utc) // 00:00 EDT
        let firstStart = makeDate(year: 2026, month: 11, day: 1, hour: 4, minute: 30, calendar: utc) // 00:30 EDT
        let firstEnd = makeDate(year: 2026, month: 11, day: 1, hour: 5, minute: 30, calendar: utc) // 01:30 EDT
        let fallBackRollback = makeDate(year: 2026, month: 11, day: 1, hour: 6, minute: 0, calendar: utc) // 01:00 EST
        let secondEnd = makeDate(year: 2026, month: 11, day: 1, hour: 6, minute: 30, calendar: utc) // 01:30 EST
        let nextDayStart = makeDate(year: 2026, month: 11, day: 2, hour: 5, minute: 30, calendar: utc) // 2026-11-02 00:30 EST

        XCTAssertEqual(
            AlertSuppressionEvaluator.suppressionState(preferences: endsInRepeatedHour, at: firstStart, calendar: ny),
            .quietHours(until: firstEnd)
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.nextTransitionDate(for: endsInRepeatedHour, after: firstStart, calendar: ny),
            firstEnd
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.suppressionState(preferences: endsInRepeatedHour, at: firstEnd, calendar: ny),
            .active
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.nextTransitionDate(for: endsInRepeatedHour, after: firstEnd, calendar: ny),
            fallBackRollback
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.suppressionState(preferences: endsInRepeatedHour, at: fallBackRollback, calendar: ny),
            .quietHours(until: secondEnd)
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.nextTransitionDate(for: endsInRepeatedHour, after: fallBackRollback, calendar: ny),
            secondEnd
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.suppressionState(preferences: endsInRepeatedHour, at: secondEnd, calendar: ny),
            .active
        )
        XCTAssertEqual(
            AlertSuppressionEvaluator.nextTransitionDate(for: endsInRepeatedHour, after: secondEnd, calendar: ny),
            nextDayStart
        )

        let repeatedEndEntries = Array(
            AlertSuppressionSchedule(preferences: endsInRepeatedHour, calendar: ny)
                .entries(from: anchor, mode: .normal)
                .prefix(6)
        )
        XCTAssertEqual(
            repeatedEndEntries,
            [anchor, firstStart, firstEnd, fallBackRollback, secondEnd, nextDayStart]
        )

        // Quiet hours 01:30–03:00 start inside the repeated hour: active at 01:30 EDT, exits
        // when clocks roll back to 01:00 EST, re-enters at 01:30 EST, and ends at 03:00 EST.
        var startsInRepeatedHour = AlertPreferences()
        startsInRepeatedHour.quietHoursEnabled = true
        startsInRepeatedHour.quietHoursStartMinutes = 90
        startsInRepeatedHour.quietHoursEndMinutes = 180

        let firstRepeatedStart = makeDate(year: 2026, month: 11, day: 1, hour: 5, minute: 30, calendar: utc) // 01:30 EDT
        let secondRepeatedStart = makeDate(year: 2026, month: 11, day: 1, hour: 6, minute: 30, calendar: utc) // 01:30 EST
        let finalEnd = makeDate(year: 2026, month: 11, day: 1, hour: 8, minute: 0, calendar: utc) // 03:00 EST

        let repeatedStartEntries = Array(
            AlertSuppressionSchedule(preferences: startsInRepeatedHour, calendar: ny)
                .entries(from: firstRepeatedStart, mode: .normal)
                .prefix(4)
        )
        XCTAssertEqual(
            repeatedStartEntries,
            [firstRepeatedStart, fallBackRollback, secondRepeatedStart, finalEnd]
        )
    }

    func testAlertSuppressionSchedule_wakeupBudgetRegression() {
        let utc = makeCalendar(timeZoneID: "UTC")
        let start = makeDate(year: 2026, month: 6, day: 10, hour: 12, minute: 0, calendar: utc)
        let endOfDay = start.addingTimeInterval(24 * 3600)

        // Idle: 0 future ticks (down from 240/hr across two 30s header timers, 360/hr with Settings open).
        let idlePrefs = AlertPreferences()
        let idleFutureTicks = Array(
            AlertSuppressionSchedule(preferences: idlePrefs, calendar: utc)
                .entries(from: start, mode: .normal)
                .dropFirst()
        )
        XCTAssertEqual(idleFutureTicks.count, 0)

        // Daily quiet hours: at most 2 future ticks per 24 hours (start and end).
        var quietPrefs = AlertPreferences()
        quietPrefs.quietHoursEnabled = true
        quietPrefs.quietHoursStartMinutes = 23 * 60
        quietPrefs.quietHoursEndMinutes = 7 * 60

        var futureTicksIn24Hours: [Date] = []
        for date in AlertSuppressionSchedule(preferences: quietPrefs, calendar: utc)
            .entries(from: start, mode: .normal)
            .dropFirst()
        {
            if date > endOfDay { break }
            futureTicksIn24Hours.append(date)
        }
        XCTAssertLessThanOrEqual(futureTicksIn24Hours.count, 2)
        XCTAssertEqual(futureTicksIn24Hours.count, 2)
    }

    func testFormattedTimeCache_concurrentAccessAndLocaleConsistency() async {
        let utc = makeCalendar(timeZoneID: "UTC")
        let morning = makeDate(year: 2026, month: 6, day: 10, hour: 8, minute: 0, calendar: utc)
        let evening = makeDate(year: 2026, month: 6, day: 10, hour: 22, minute: 30, calendar: utc)

        let usLocale = Locale(identifier: "en_US")
        let gbLocale = Locale(identifier: "en_GB")
        let deLocale = Locale(identifier: "de_DE")
        let autoLocale = Locale.autoupdatingCurrent
        let autoTimeZone = TimeZone.autoupdatingCurrent

        let expectedAutoMorning = AlertSuppressionEvaluator.formattedTime(
            morning,
            locale: autoLocale,
            timeZone: autoTimeZone
        )
        let expectedAutoEvening = AlertSuppressionEvaluator.formattedTime(
            evening,
            locale: autoLocale,
            timeZone: autoTimeZone
        )

        let cases: [(Date, Locale, TimeZone, String)] = [
            (morning, usLocale, utc.timeZone, "8:00 AM"),
            (evening, usLocale, utc.timeZone, "10:30 PM"),
            (morning, gbLocale, utc.timeZone, "08:00"),
            (evening, gbLocale, utc.timeZone, "22:30"),
            (morning, deLocale, utc.timeZone, "08:00"),
            (evening, deLocale, utc.timeZone, "22:30"),
        ]

        let allMatched = await withTaskGroup(of: Bool.self) { group in
            for iteration in 0..<64 {
                group.addTask {
                    let (date, locale, timeZone, expected) = cases[iteration % cases.count]
                    let formatted = AlertSuppressionEvaluator.formattedTime(
                        date,
                        locale: locale,
                        timeZone: timeZone
                    )
                    let normalized = formatted
                        .replacingOccurrences(of: "\u{202F}", with: " ")
                        .replacingOccurrences(of: "\u{00A0}", with: " ")
                    let autoMorning = AlertSuppressionEvaluator.formattedTime(
                        morning,
                        locale: autoLocale,
                        timeZone: autoTimeZone
                    )
                    let autoEvening = AlertSuppressionEvaluator.formattedTime(
                        evening,
                        locale: autoLocale,
                        timeZone: autoTimeZone
                    )
                    return normalized == expected
                        && autoMorning == expectedAutoMorning
                        && autoEvening == expectedAutoEvening
                }
            }

            var ok = true
            for await matched in group {
                ok = ok && matched
            }
            return ok
        }

        XCTAssertTrue(allMatched)
    }
}

private final class HeldAPIKeyStore: APIKeyStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?
    private var continuation: CheckedContinuation<String?, Never>?
    private var isReleased = false

    init(_ value: String?) {
        self.value = value
    }

    func get() -> String? { lock.withLock { value } }

    @discardableResult
    func set(_ value: String) -> Bool {
        lock.withLock { self.value = value.isEmpty ? nil : value }
        return true
    }

    @discardableResult
    func delete() -> Bool {
        lock.withLock { self.value = nil }
        return true
    }

    func getAsync() async -> String? {
        await withCheckedContinuation { continuation in
            let immediate: (Bool, String?) = lock.withLock {
                if isReleased {
                    return (true, value)
                }
                self.continuation = continuation
                return (false, nil)
            }
            if immediate.0 {
                continuation.resume(returning: immediate.1)
            }
        }
    }

    func release() {
        let pending: (CheckedContinuation<String?, Never>?, String?) = lock.withLock {
            isReleased = true
            let cont = continuation
            continuation = nil
            return (cont, value)
        }
        pending.0?.resume(returning: pending.1)
    }
}

private final class DelayedPendingSnoozeCenter: @unchecked Sendable {
    private var pendingByID: [String: UNNotificationRequest] = [:]
    var removedBatches: [[String]] = []
    var queuedCallbacks: [(snapshot: [UNNotificationRequest], completion: ([UNNotificationRequest]) -> Void)] = []

    var pendingIdentifiers: [String] {
        pendingByID.keys.sorted()
    }

    func pendingRequest(for identifier: String) -> UNNotificationRequest? {
        pendingByID[identifier]
    }

    var center: PendingSnoozeCenter {
        PendingSnoozeCenter(
            getPendingRequests: { [weak self] completion in
                guard let self else { return }
                let snapshot = Array(self.pendingByID.values)
                self.queuedCallbacks.append((snapshot: snapshot, completion: completion))
            },
            removePendingRequests: { [weak self] identifiers in
                guard let self else { return }
                self.removedBatches.append(identifiers)
                for id in identifiers {
                    self.pendingByID.removeValue(forKey: id)
                }
            },
            addRequest: { [weak self] request, completion in
                self?.pendingByID[request.identifier] = request
                completion?(nil)
            }
        )
    }

    func completeCallback(at index: Int) {
        let entry = queuedCallbacks.remove(at: index)
        entry.completion(entry.snapshot)
    }
}
