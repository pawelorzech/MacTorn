import Foundation
import SwiftUI

/// Centralized, high-performance formatters for numbers and currency.
///
/// Replaces repeated instantiations of `NumberFormatter` across SwiftUI views
/// to eliminate main-thread allocations during rendering and scrolling.
/// Uses `en_US` locale to match Torn's standard currency and integer formatting.
enum TornFormatter {
    private static let currencyFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencySymbol = "$"
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    private static let decimalFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .decimal
        return formatter
    }()

    private static let stockPriceFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencySymbol = "$"
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    /// Formats an integer amount as currency (e.g. "$1,250,000").
    static func formatMoney(_ amount: Int) -> String {
        currencyFormatter.string(from: NSNumber(value: amount)) ?? "$\(amount)"
    }

    /// Currency for an optional amount: `nil` renders as "Unavailable".
    static func formatMoney(_ amount: Int?) -> String {
        guard let amount else { return "Unavailable" }
        return formatMoney(amount)
    }

    /// Formats a signed currency delta (e.g. "+$42,180,000", "-$5,000,000", "$0").
    static func formatSignedMoney(_ amount: Int) -> String {
        if amount > 0 {
            return "+\(formatMoney(amount))"
        }
        return formatMoney(amount)
    }

    /// Formats a signed percentage with two decimal places (e.g. "+0.88%", "-1.25%", "0.00%").
    static func formatSignedPercent(_ percent: Double) -> String? {
        guard percent.isFinite else { return nil }
        let rounded = (percent * 100).rounded() / 100
        if rounded == 0 {
            return "0.00%"
        }
        let locale = Locale(identifier: "en_US")
        if rounded > 0 {
            return String(format: "+%.2f%%", locale: locale, rounded)
        }
        return String(format: "%.2f%%", locale: locale, rounded)
    }

    /// Formats a per-share stock price with two decimal places (e.g. "$684.20").
    static func formatStockPrice(_ price: Double) -> String {
        guard price.isFinite, price >= 0 else { return "Unavailable" }
        return stockPriceFormatter.string(from: NSNumber(value: price)) ?? String(format: "$%.2f", price)
    }

    /// Formats a compact stock alert target (e.g. "$700" for whole dollars, "$690.50" otherwise).
    static func formatStockTarget(_ price: Double) -> String {
        guard price.isFinite, price >= 0 else { return "Unavailable" }
        let rounded = (price * 100).rounded() / 100
        if rounded.truncatingRemainder(dividingBy: 1) == 0,
           let whole = NumericSafety.integerAmount(rounded) {
            return formatMoney(whole)
        }
        return formatStockPrice(rounded)
    }

    /// Formats an integer with decimal grouping separators (e.g. "1,250,000").
    static func formatNumber(_ number: Int) -> String {
        decimalFormatter.string(from: NSNumber(value: number)) ?? "\(number)"
    }

    /// Formats a decimal amount with grouping separators, for totals that can exceed
    /// `Int` (e.g. summed API rewards).
    static func formatNumber(_ number: Decimal) -> String {
        decimalFormatter.string(from: NSDecimalNumber(decimal: number)) ?? "\(number)"
    }

    // MARK: - Durations

    /// `H:MM:SS` above an hour, else `M:SS`. Negative input clamps to zero.
    static func clock(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let hours = s / 3600
        let minutes = (s % 3600) / 60
        let secs = s % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    /// `clock`, with a caller-supplied label for the non-positive case ("Ready",
    /// "Arrived!", …).
    static func clock(_ seconds: Int, zeroText: String) -> String {
        seconds <= 0 ? zeroText : clock(seconds)
    }

    /// Always `M:SS`, even past an hour (e.g. a 90-minute chain timeout reads "90:00").
    static func minutesSeconds(_ seconds: Int) -> String {
        let s = max(0, seconds)
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// Day-aware duration for long timers (education, rent): "2d 3h", "3h 5m", "12m".
    static func coarseDuration(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let days = s / 86_400
        let hours = (s % 86_400) / 3600
        let minutes = (s % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return "\(minutes)m"
    }

    /// A duration written out for a sentence: "1 hour", "2 hours", "90 minutes".
    static func spelledDuration(_ seconds: Int) -> String {
        let minutes = max(1, Int((Double(seconds) / 60).rounded()))
        if minutes % 60 == 0 {
            let hours = minutes / 60
            return hours == 1 ? "1 hour" : "\(hours) hours"
        }
        return minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }

    /// Quantization cadence for VoiceOver countdown speech.
    enum SpokenDurationCadence: Equatable {
        /// Hours and minutes at 1 hour or more, whole minutes between 1 and 59 minutes,
        /// and "less than 1 minute" under 1 minute (with "0 seconds" at zero).
        case standard
        /// Same minute/hour buckets at 1 minute or more, plus 10-second steps down to
        /// 10 seconds, "less than 10 seconds" under 10 seconds, and "0 seconds" at zero.
        case urgent
    }

    /// Natural-language quantized duration for VoiceOver so 1 Hz visual countdowns do not
    /// interrupt speech every second.
    static func spokenDuration(_ seconds: Int, cadence: SpokenDurationCadence = .standard) -> String {
        guard seconds > 0 else { return "0 seconds" }

        func unit(_ value: Int, _ name: String) -> String {
            "\(value) \(name)\(value == 1 ? "" : "s")"
        }

        if seconds >= 3600 {
            let hours = seconds / 3600
            let minutes = (seconds % 3600) / 60
            return minutes > 0
                ? "\(unit(hours, "hour")) \(unit(minutes, "minute"))"
                : unit(hours, "hour")
        }

        if seconds >= 60 {
            return unit(seconds / 60, "minute")
        }

        switch cadence {
        case .standard:
            return "less than 1 minute"
        case .urgent:
            if seconds < 10 {
                return "less than 10 seconds"
            }
            let bucket = (seconds / 10) * 10
            return unit(bucket, "second")
        }
    }

    /// "now" under a minute, then "5m" / "3h" / "2d". `nil` for a timestamp that cannot be
    /// trusted (see `NumericSafety.elapsed`), so each caller picks its own placeholder.
    static func timeAgo(since timestamp: Int, now: Int) -> String? {
        guard let diff = NumericSafety.elapsed(since: timestamp, now: now) else { return nil }
        if diff < 60 { return "now" }
        if diff < 3600 { return "\(diff / 60)m" }
        if diff < 86400 { return "\(diff / 3600)h" }
        return "\(diff / 86400)d"
    }

    // MARK: - Relative dates

    private static let shortRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    private static let abbreviatedRelativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()

    /// "2 min ago" / "in 3 hours". `abbreviated` gives "2m ago". The formatters are cached
    /// because this runs inside view bodies.
    static func relativeDate(_ date: Date, relativeTo now: Date = Date(), abbreviated: Bool = false) -> String {
        let formatter = abbreviated ? abbreviatedRelativeFormatter : shortRelativeFormatter
        return formatter.localizedString(for: date, relativeTo: now)
    }
}

extension View {
    /// Opens a Torn web URL in the user's preferred browser.
    /// `BrowserManager.open` rejects non-web schemes.
    func openTorn(_ url: URL) {
        BrowserManager.shared.open(url)
    }
}

extension String {
    /// Strips HTML tags and decodes common HTML entities returned by the Torn API.
    var strippedHTMLAndDecodedEntities: String {
        let hasTag = utf8.contains(0x3C) // '<'
        let hasEntity = utf8.contains(0x26) // '&'
        if !hasTag && !hasEntity {
            return trimmingCharacters(in: .whitespacesAndNewlines)
        }

        var result = hasTag ? Self.stripHTMLTags(self) : self
        if result.utf8.contains(0x26) {
            result = Self.decodeCommonHTMLEntities(result)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Single-pass UTF-8 equivalent of `replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)`.
    private static func stripHTMLTags(_ input: String) -> String {
        var copy = input
        return copy.withUTF8 { buf in
            var out: [UInt8] = []
            out.reserveCapacity(buf.count)
            var i = 0
            var chunkStart = 0
            let n = buf.count
            while i < n {
                if buf[i] == 0x3C { // '<'
                    var j = i + 1
                    while j < n && buf[j] != 0x3E { j += 1 }
                    if j < n {
                        if j > i + 1 {
                            if chunkStart < i {
                                out.append(contentsOf: buf[chunkStart..<i])
                            }
                            i = j + 1
                            chunkStart = i
                            continue
                        } else {
                            // `<>` has zero interior bytes so `<[^>]+>` leaves it literal.
                            i = j + 1
                            continue
                        }
                    } else {
                        break
                    }
                }
                i += 1
            }
            if chunkStart == 0 {
                return input
            }
            if chunkStart < n {
                out.append(contentsOf: buf[chunkStart..<n])
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// Decodes `&amp;`, `&#039;`, `&apos;`, `&quot;`, `&lt;`, `&gt;` in UTF-8 without NSString bridging,
    /// preserving the original sequential order (`&amp;` decoded before secondary entities).
    private static func decodeCommonHTMLEntities(_ input: String) -> String {
        var copy = input
        return copy.withUTF8 { buf in
            let n = buf.count
            var out: [UInt8] = []
            out.reserveCapacity(n)
            var i = 0
            var chunkStart = 0

            func match(_ index: Int, _ target: StaticString) -> Bool {
                let len = target.utf8CodeUnitCount
                guard index + len <= n else { return false }
                let ptr = target.utf8Start
                for k in 0..<len {
                    if buf[index + k] != ptr[k] { return false }
                }
                return true
            }

            // First resolve `&amp;` -> `&`, and if followed by a known entity suffix (e.g. `&amp;lt;`),
            // resolve that too to stay 100% identical to sequential `.replacingOccurrences`.
            func secondaryReplacement(afterAmp index: Int) -> (byte: UInt8, advance: Int)? {
                if match(index, "#039;") { return (0x27, 5) } // '
                if match(index, "apos;") { return (0x27, 5) } // '
                if match(index, "quot;") { return (0x22, 5) } // "
                if match(index, "lt;")   { return (0x3C, 3) } // <
                if match(index, "gt;")   { return (0x3E, 3) } // >
                return nil
            }

            while i < n {
                if buf[i] == 0x26 { // '&'
                    let next = i + 1
                    if match(next, "amp;") {
                        if chunkStart < i { out.append(contentsOf: buf[chunkStart..<i]) }
                        let afterAmp = i + 5
                        if let chained = secondaryReplacement(afterAmp: afterAmp) {
                            out.append(chained.byte)
                            i = afterAmp + chained.advance
                        } else {
                            out.append(0x26)
                            i = afterAmp
                        }
                        chunkStart = i
                        continue
                    } else if let rep = secondaryReplacement(afterAmp: next) {
                        if chunkStart < i { out.append(contentsOf: buf[chunkStart..<i]) }
                        out.append(rep.byte)
                        i = next + rep.advance
                        chunkStart = i
                        continue
                    }
                }
                i += 1
            }

            if chunkStart == 0 {
                return input
            }
            if chunkStart < n {
                out.append(contentsOf: buf[chunkStart..<n])
            }
            return String(decoding: out, as: UTF8.self)
        }
    }
}
