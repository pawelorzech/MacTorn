import XCTest
@testable import MacTorn

final class TornFormatterTests: XCTestCase {
    func testFormatMoney_standardAmounts() {
        XCTAssertEqual(TornFormatter.formatMoney(0), "$0")
        XCTAssertEqual(TornFormatter.formatMoney(100), "$100")
        XCTAssertEqual(TornFormatter.formatMoney(1_000), "$1,000")
        XCTAssertEqual(TornFormatter.formatMoney(1_250_000), "$1,250,000")
        XCTAssertEqual(TornFormatter.formatMoney(50_000_000), "$50,000,000")
    }

    func testFormatMoney_negativeAmounts() {
        XCTAssertEqual(TornFormatter.formatMoney(-500), "-$500")
    }

    func testFormatSignedMoney() {
        XCTAssertEqual(TornFormatter.formatSignedMoney(42_180_000), "+$42,180,000")
        XCTAssertEqual(TornFormatter.formatSignedMoney(-50_000_000), "-$50,000,000")
        XCTAssertEqual(TornFormatter.formatSignedMoney(0), "$0")
    }

    func testFormatSignedPercent() {
        XCTAssertEqual(TornFormatter.formatSignedPercent(0.88), "+0.88%")
        XCTAssertEqual(TornFormatter.formatSignedPercent(-1.25), "-1.25%")
        XCTAssertEqual(TornFormatter.formatSignedPercent(0), "0.00%")
        XCTAssertEqual(TornFormatter.formatSignedPercent(-0.001), "0.00%")
        XCTAssertNil(TornFormatter.formatSignedPercent(.nan))
        XCTAssertNil(TornFormatter.formatSignedPercent(.infinity))
    }

    func testFormatNumber_standardNumbers() {
        XCTAssertEqual(TornFormatter.formatNumber(0), "0")
        XCTAssertEqual(TornFormatter.formatNumber(42), "42")
        XCTAssertEqual(TornFormatter.formatNumber(1_000), "1,000")
        XCTAssertEqual(TornFormatter.formatNumber(5_056_869), "5,056,869")
    }

    // MARK: - HTML stripping & entity decoding

    func testStrippedHTMLAndDecodedEntities_edgeCases() {
        XCTAssertEqual("  Plain ASCII text  ".strippedHTMLAndDecodedEntities, "Plain ASCII text")
        XCTAssertEqual(
            "You were mugged by <a href=\"profiles.php?XID=1\">Player</a> for $500 &amp; hospitalized.".strippedHTMLAndDecodedEntities,
            "You were mugged by Player for $500 & hospitalized."
        )
        XCTAssertEqual(
            "<b>&quot;Hi&quot;</b> &apos;a&#039; &lt;b&gt; &amp;lt;".strippedHTMLAndDecodedEntities,
            "\"Hi\" 'a' <b> <"
        )
        XCTAssertEqual("keep <> empty brackets".strippedHTMLAndDecodedEntities, "keep <> empty brackets")
        XCTAssertEqual("unclosed < tag stays".strippedHTMLAndDecodedEntities, "unclosed < tag stays")
        XCTAssertEqual("unknown &nbsp; entity stays".strippedHTMLAndDecodedEntities, "unknown &nbsp; entity stays")
        XCTAssertEqual("🎉 <b>Emoji &amp; UTF-8 café</b> 🚀".strippedHTMLAndDecodedEntities, "🎉 Emoji & UTF-8 café 🚀")
    }

    // MARK: - Display sanitization

    func testSanitizedForDisplay_fastPathAndUnicodeEdgeCases() {
        XCTAssertEqual("Clean ASCII".sanitizedForDisplay(limit: 50), "Clean ASCII")
        XCTAssertEqual("Clean ASCII".sanitizedForDisplay(limit: 5), "Clean")
        XCTAssertEqual("Clean ASCII".sanitizedForDisplay(limit: 0), "")
        XCTAssertEqual("Clean ASCII".sanitizedForDisplay(limit: -5), "")
        // Emoji ZWJ sequence is 1 grapheme cluster even though it spans multiple UTF-8 bytes & scalars.
        let family = "👨‍👩‍👧‍👦"
        XCTAssertEqual("\(family)abc".sanitizedForDisplay(limit: 2), "\(family)a")
        XCTAssertEqual("a\u{202E}b\u{2028}c\u{200B}\(family)\nd".sanitizedForDisplay(limit: 20), "abc\(family)d")
        XCTAssertEqual("a\u{0000}b\u{007F}c".sanitizedForDisplay(limit: 20), "abc")
    }

    // MARK: - Quantized spoken durations

    func testSpokenDuration_standardCadenceAndBoundaries() {
        XCTAssertEqual(TornFormatter.spokenDuration(-30), "0 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(0), "0 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(1), "less than 1 minute")
        XCTAssertEqual(TornFormatter.spokenDuration(10), "less than 1 minute")
        XCTAssertEqual(TornFormatter.spokenDuration(59), "less than 1 minute")
        XCTAssertEqual(TornFormatter.spokenDuration(60), "1 minute")
        XCTAssertEqual(TornFormatter.spokenDuration(119), "1 minute")
        XCTAssertEqual(TornFormatter.spokenDuration(120), "2 minutes")
        XCTAssertEqual(TornFormatter.spokenDuration(3_599), "59 minutes")
        XCTAssertEqual(TornFormatter.spokenDuration(3_600), "1 hour")
        XCTAssertEqual(TornFormatter.spokenDuration(3_659), "1 hour")
        XCTAssertEqual(TornFormatter.spokenDuration(3_660), "1 hour 1 minute")
        XCTAssertEqual(TornFormatter.spokenDuration(3_840), "1 hour 4 minutes")
        XCTAssertEqual(TornFormatter.spokenDuration(7_200), "2 hours")
        XCTAssertEqual(TornFormatter.spokenDuration(7_260), "2 hours 1 minute")
    }

    func testSpokenDuration_urgentCadenceAndBoundaries() {
        XCTAssertEqual(TornFormatter.spokenDuration(-5, cadence: .urgent), "0 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(0, cadence: .urgent), "0 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(1, cadence: .urgent), "less than 10 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(9, cadence: .urgent), "less than 10 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(10, cadence: .urgent), "10 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(19, cadence: .urgent), "10 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(20, cadence: .urgent), "20 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(50, cadence: .urgent), "50 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(59, cadence: .urgent), "50 seconds")
        XCTAssertEqual(TornFormatter.spokenDuration(60, cadence: .urgent), "1 minute")
        XCTAssertEqual(TornFormatter.spokenDuration(179, cadence: .urgent), "2 minutes")
        XCTAssertEqual(TornFormatter.spokenDuration(3_599, cadence: .urgent), "59 minutes")
        XCTAssertEqual(TornFormatter.spokenDuration(3_600, cadence: .urgent), "1 hour")
    }

    func testSpokenDuration_stabilityWithinBucketsAndNaturalUnits() {
        // Standard cadence stays constant across the entire sub-minute range and each 60s bucket.
        for seconds in 1...59 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds), "less than 1 minute")
        }
        for seconds in 60...119 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds), "1 minute")
        }
        for seconds in 3_540...3_599 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds), "59 minutes")
        }
        for seconds in 3_600...3_659 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds), "1 hour")
        }
        for seconds in 3_840...3_899 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds), "1 hour 4 minutes")
        }

        // Urgent cadence stays constant across each 10s sub-minute bucket and each 60s bucket above 1 minute.
        for seconds in 1...9 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds, cadence: .urgent), "less than 10 seconds")
        }
        for seconds in 10...19 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds, cadence: .urgent), "10 seconds")
        }
        for seconds in 50...59 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds, cadence: .urgent), "50 seconds")
        }
        for seconds in 120...179 {
            XCTAssertEqual(TornFormatter.spokenDuration(seconds, cadence: .urgent), "2 minutes")
        }

        // Spoken durations never emit colon notation or bare "s" fragments.
        for sample in [0, 1, 9, 10, 45, 59, 60, 155, 3_599, 3_600, 3_840] {
            for cadence in [TornFormatter.SpokenDurationCadence.standard, .urgent] {
                let spoken = TornFormatter.spokenDuration(sample, cadence: cadence)
                XCTAssertFalse(spoken.contains(":"), "Unexpected colon notation for \(sample): \(spoken)")
                XCTAssertFalse(spoken.hasSuffix("s") && spoken.dropLast().last?.isNumber == true,
                               "Unexpected bare second suffix for \(sample): \(spoken)")
            }
        }
    }

    // MARK: - NextUpSection.when

    @MainActor
    func testNextUpSectionWhen_matchesExpectedDayBuckets() {
        let calendar = Calendar.current
        let todayNoon = calendar.date(bySettingHour: 12, minute: 0, second: 0, of: Date(timeIntervalSince1970: 1_780_000_000))!
        let laterToday = todayNoon.addingTimeInterval(3600)
        let tomorrow = todayNoon.addingTimeInterval(86_400)
        let inThreeDays = todayNoon.addingTimeInterval(86_400 * 3)

        let expectedTodayTime = laterToday.formatted(date: .omitted, time: .shortened)
        let expectedTomorrowTime = tomorrow.formatted(date: .omitted, time: .shortened)
        let expectedLaterTime = inThreeDays.formatted(date: .omitted, time: .shortened)
        let expectedWeekday = inThreeDays.formatted(.dateTime.weekday(.wide))

        XCTAssertEqual(NextUpSection.when(laterToday, from: todayNoon), "at \(expectedTodayTime)")
        XCTAssertEqual(NextUpSection.when(tomorrow, from: todayNoon), "tomorrow at \(expectedTomorrowTime)")
        XCTAssertEqual(NextUpSection.when(inThreeDays, from: todayNoon), "\(expectedWeekday) at \(expectedLaterTime)")

        // Crossing midnight invalidates the cached day window cleanly.
        let nextDayNoon = tomorrow
        XCTAssertEqual(NextUpSection.when(nextDayNoon.addingTimeInterval(600), from: nextDayNoon),
                       "at \(nextDayNoon.addingTimeInterval(600).formatted(date: .omitted, time: .shortened))")
    }
}
