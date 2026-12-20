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
