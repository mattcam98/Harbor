import Foundation

/// Orders the version strings apps and sources publish.
///
/// Sources write versions however their developers do: `1.2`, `1.2.0`,
/// `2.0b3`, `454.0.0 (123)`. A version is read as runs of digits and runs of
/// letters; anything else separates them. Runs are compared in turn: numbers
/// as numbers, letters alphabetically ignoring case, and a number is newer
/// than letters in the same place (`1.0.1` is newer than `1.0b1`).
///
/// When one version runs out first, what the other has left decides:
/// numbers make it newer unless they are all zero (`1.2.1` is newer than
/// `1.2`; `1.2.0` is the same), and letters make it older, as a pre-release
/// is (`1.2b1` is older than `1.2`).
public enum VersionOrder {
    /// `nil` when either has no digits at all, so the two can't be told apart
    /// by number. Callers must not guess which is newer then.
    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        let left = tokens(lhs)
        let right = tokens(rhs)
        guard left.contains(where: \.isNumber), right.contains(where: \.isNumber) else { return nil }

        for index in 0..<max(left.count, right.count) {
            switch (left[safe: index], right[safe: index]) {
            case let (l?, r?):
                let order = l.compare(r)
                if order != .orderedSame { return order }
            case (_?, nil):
                return remainderOrder(left[index...])
            case (nil, _?):
                return remainderOrder(right[index...]).flipped
            case (nil, nil):
                return .orderedSame
            }
        }
        return .orderedSame
    }

    /// Whether `candidate` is newer than `installed`, or `nil` when that
    /// can't be told.
    public static func isNewer(_ candidate: String, than installed: String) -> Bool? {
        compare(candidate, installed).map { $0 == .orderedDescending }
    }

    /// How a version compares with a shorter one that ran out where
    /// `remainder` starts.
    ///
    /// Zeros are skipped ("1.2.0" is 1.2); after them, letters mean a
    /// pre-release of the shorter version ("1.2.0b1" is before 1.2) and a
    /// number a later version.
    private static func remainderOrder(_ remainder: ArraySlice<Token>) -> ComparisonResult {
        let rest = remainder.drop { token in
            if case .number(0) = token { return true }
            return false
        }
        switch rest.first {
        case nil: return .orderedSame
        case .letters: return .orderedAscending
        case .number: return .orderedDescending
        }
    }

    enum Token: Equatable {
        case number(UInt64)
        case letters(String)

        var isNumber: Bool {
            if case .number = self { return true }
            return false
        }

        func compare(_ other: Token) -> ComparisonResult {
            switch (self, other) {
            case let (.number(a), .number(b)):
                a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
            case let (.letters(a), .letters(b)):
                a.caseInsensitiveCompare(b)
            case (.number, .letters):
                .orderedDescending
            case (.letters, .number):
                .orderedAscending
            }
        }
    }

    static func tokens(_ version: String) -> [Token] {
        var tokens: [Token] = []
        var digits = ""
        var letters = ""

        func flush() {
            if !digits.isEmpty {
                // A run too long for 64 bits is still a number; its last
                // digits are enough to tell builds apart.
                tokens.append(.number(UInt64(digits.suffix(18)) ?? 0))
                digits = ""
            }
            if !letters.isEmpty {
                tokens.append(.letters(letters))
                letters = ""
            }
        }

        for character in version {
            if character.isASCII, character.isNumber {
                if !letters.isEmpty { flush() }
                digits.append(character)
            } else if character.isASCII, character.isLetter {
                if !digits.isEmpty { flush() }
                letters.append(character)
            } else {
                flush()
            }
        }
        flush()
        // A prefix such as the `v` of `v1.3` is not part of the version.
        return Array(tokens.drop { !$0.isNumber })
    }
}

private extension ComparisonResult {
    var flipped: ComparisonResult {
        switch self {
        case .orderedAscending: .orderedDescending
        case .orderedDescending: .orderedAscending
        case .orderedSame: .orderedSame
        }
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
