import Foundation

/// Spacing between retries after failures along a configurable ladder (defaulting to
/// one minute, five, then thirty for every further failure). A success clears it.
struct RetryBackoff: Equatable, Sendable {
    static let defaultLadder: [TimeInterval] = [60, 300, 1_800]

    let ladder: [TimeInterval]
    private(set) var failures = 0
    private(set) var retryAfter: Date?

    init(ladder: [TimeInterval] = RetryBackoff.defaultLadder) {
        self.ladder = ladder.isEmpty ? Self.defaultLadder : ladder
    }

    func allows(at now: Date) -> Bool {
        retryAfter.map { now >= $0 } ?? true
    }

    mutating func fail(at now: Date, minimumDelay: TimeInterval? = nil) {
        failures += 1
        let ladderDelay = ladder[min(failures, ladder.count) - 1]
        let floorDelay = minimumDelay.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 0
        retryAfter = now.addingTimeInterval(max(ladderDelay, floorDelay))
    }

    mutating func succeed() {
        failures = 0
        retryAfter = nil
    }
}
