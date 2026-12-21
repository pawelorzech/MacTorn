import Foundation

enum PositiveIntegerInput {
    static func value(from input: String) -> Int? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value > 0 else { return nil }
        return value
    }

    static func errorMessage(for input: String) -> String? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value(from: input) == nil else { return nil }
        if trimmed.isEmpty {
            return "Enter a price."
        }
        if let value = Int(trimmed), value <= 0 {
            return "Price must be greater than zero."
        }
        return "Enter a whole number."
    }
}

/// Parses Torn-formatted dollar prices such as "$1,500,000", "1,500,000", "1.5m", "500k",
/// or "2b" into exact positive integer dollar amounts.
enum TornPriceInput {
    private enum ParseResult {
        case valid(Int)
        case empty
        case nonPositive
        case invalid
    }

    static func value(from input: String) -> Int? {
        guard case .valid(let amount) = parse(input) else { return nil }
        return amount
    }

    static func errorMessage(for input: String) -> String? {
        switch parse(input) {
        case .valid:
            return nil
        case .empty:
            return "Enter a price."
        case .nonPositive:
            return "Price must be greater than zero."
        case .invalid:
            return "Enter a whole number or shorthand like 800k or 1.5m."
        }
    }

    /// Computes a relative price target `percentOff` percent below `currentPrice`, clamped to
    /// at least `$1`. Returns `nil` if `currentPrice <= 0` or `percentOff` is out of `1..<100`.
    static func discountedPrice(from currentPrice: Int, percentOff: Int) -> Int? {
        guard currentPrice > 0, (1..<100).contains(percentOff) else { return nil }
        let factor = 100 - percentOff
        let (product, overflow) = currentPrice.multipliedReportingOverflow(by: factor)
        let discounted = overflow
            ? Int((Double(currentPrice) * Double(factor) / 100.0).rounded(.down))
            : product / 100
        return max(1, discounted)
    }

    private static func parse(_ input: String) -> ParseResult {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .empty }

        // Remove internal spaces and commas so formats like "$ 1,500,000" or "1.5 m" normalize cleanly.
        var compact = String(trimmed.filter { !$0.isWhitespace && $0 != "," })
        guard !compact.isEmpty else { return .invalid }

        var isNegative = false
        if compact.hasPrefix("-") {
            isNegative = true
            compact.removeFirst()
        }
        if compact.hasPrefix("$") {
            compact.removeFirst()
        }
        if !isNegative && compact.hasPrefix("-") {
            isNegative = true
            compact.removeFirst()
        }
        guard !compact.isEmpty else { return .invalid }

        // Optional single trailing shorthand multiplier: k (10^3), m (10^6), b (10^9).
        let scale: Int
        if let last = compact.last {
            switch last.lowercased() {
            case "k":
                scale = 3
                compact.removeLast()
            case "m":
                scale = 6
                compact.removeLast()
            case "b":
                scale = 9
                compact.removeLast()
            default:
                scale = 0
            }
        } else {
            scale = 0
        }
        guard !compact.isEmpty else { return .invalid }

        let parts = compact.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return .invalid }

        let wholePart = String(parts[0])
        let fracPart = parts.count == 2 ? String(parts[1]) : ""

        // Without a shorthand suffix, decimal points are not whole numbers.
        if scale == 0 && parts.count == 2 {
            return .invalid
        }

        guard wholePart.allSatisfy({ $0.isASCII && $0.isNumber }),
              fracPart.allSatisfy({ $0.isASCII && $0.isNumber }),
              (!wholePart.isEmpty || !fracPart.isEmpty) else {
            return .invalid
        }

        // Trim trailing zeros from the fractional part so e.g. "1.5000m" stays exact.
        var trimmedFrac = fracPart
        while trimmedFrac.last == "0" {
            trimmedFrac.removeLast()
        }
        guard trimmedFrac.count <= scale else {
            return .invalid
        }

        let paddedFrac = trimmedFrac + String(repeating: "0", count: scale - trimmedFrac.count)
        let combinedDigits = (wholePart.isEmpty ? "0" : wholePart) + paddedFrac
        guard let magnitude = Int(combinedDigits) else {
            return .invalid
        }

        if isNegative || magnitude == 0 {
            return .nonPositive
        }
        return .valid(magnitude)
    }
}

enum BoundedIntegerInput {
    static func value(from input: String, in range: ClosedRange<Int>) -> Int? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.allSatisfy({ $0.isASCII && $0.isNumber }),
              let value = Int(trimmed),
              range.contains(value) else {
            return nil
        }
        return value
    }

    static func errorMessage(
        for input: String,
        in range: ClosedRange<Int>,
        noun: String = "Quantity"
    ) -> String? {
        guard value(from: input, in: range) == nil else { return nil }
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "Enter a \(noun.lowercased())."
        }
        if let signed = Int(trimmed) {
            if signed < range.lowerBound {
                return "\(noun) must be at least \(TornFormatter.formatNumber(range.lowerBound))."
            }
            if signed > range.upperBound {
                return "\(noun) must be \(TornFormatter.formatNumber(range.upperBound)) or less."
            }
        } else if trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return "\(noun) must be \(TornFormatter.formatNumber(range.upperBound)) or less."
        } else if trimmed.hasPrefix("-"),
                  trimmed.count > 1,
                  trimmed.dropFirst().allSatisfy({ $0.isASCII && $0.isNumber }) {
            return "\(noun) must be at least \(TornFormatter.formatNumber(range.lowerBound))."
        }
        return "Enter a whole number."
    }
}
