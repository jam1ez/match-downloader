import Foundation

/// Matches web/mac/app.js canonical/matchesQuery, including exact labels and inclusive ranges.
public enum MatchQuery {
    public static func canonical(_ input: String) -> String {
        var s = input.uppercased().replacingOccurrences(of: "[\\s#_()]", with: "", options: .regularExpression)
            .replacingOccurrences(of: "[–—]", with: "-", options: .regularExpression)
        for (pattern, replacement) in [("^QUALIFICATIONS?|^QUALIFIER|^QUAL", "Q"), ("^QUARTERFINALS?", "QF"),
            ("^SEMIFINALS?", "SF"), ("^ROUNDOF16", "R16"), ("^FINALS?", "F"), ("^PRACTICE", "P")] {
            s = s.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        return s
    }
    public struct SearchFields: Sendable {
        let label: String
        let qualifier: Int?
        let name: String
        let teams: [String]

        public init(_ match: Match) {
            let label = match.label
            self.label = label
            qualifier = label.range(of: "^Q[0-9]+$", options: .regularExpression).flatMap { _ in Int(label.dropFirst()) }
            name = MatchQuery.canonical(match.name)
            teams = match.teams.map { $0.uppercased() }
        }
    }

    public struct Prepared: Sendable {
        private enum Token: Sendable {
            case range(Int, Int)
            case label(String)
            case text(String)
        }

        private let tokens: [Token]
        public let isEmpty: Bool

        public init(_ query: String) {
            isEmpty = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            tokens = query.components(separatedBy: CharacterSet(charactersIn: ",;\n")).compactMap { part in
                let t = MatchQuery.canonical(part)
                guard !t.isEmpty else { return nil }
                if t.range(of: "^Q[0-9]+-Q?[0-9]+$", options: .regularExpression) == t.startIndex..<t.endIndex {
                    let ends = t.split(separator: "-").compactMap { Int($0.replacingOccurrences(of: "Q", with: "")) }
                    return ends.count == 2 ? .range(ends[0], ends[1]) : nil
                }
                if t.range(of: "^(?:Q[0-9]+|QF[0-9]+-[0-9]+|SF[0-9]+-[0-9]+|F[0-9]+-[0-9]+|R16[0-9]+-[0-9]+|P[0-9]+)$", options: .regularExpression) != nil {
                    return .label(t)
                }
                return .text(t)
            }
        }

        public func matches(_ fields: SearchFields) -> Bool {
            isEmpty || tokens.contains { token in
                switch token {
                case let .range(lo, hi): fields.qualifier.map { lo <= $0 && $0 <= hi } ?? false
                case let .label(label): fields.label == label
                case let .text(text): fields.name.contains(text) || fields.teams.contains { $0.contains(text) }
                }
            }
        }
    }

    public static func matches(_ match: Match, query: String) -> Bool {
        let prepared = Prepared(query)
        return prepared.isEmpty || prepared.matches(SearchFields(match))
    }
}

/// Nil and empty values stay last even when descending; callers retain original order for ties.
public enum EmptyLast {
    public static func compare<T: Comparable>(_ a: T?, _ b: T?, order: SortOrder = .forward) -> ComparisonResult {
        switch (a, b) {
        case (nil, nil): return .orderedSame
        case (nil, _): return .orderedDescending
        case (_, nil): return .orderedAscending
        case (.some(let x), .some(let y)):
            if x == y { return .orderedSame }
            return (x < y) == (order == .forward) ? .orderedAscending : .orderedDescending
        }
    }
}

public struct OptionalLastComparator<Value: Comparable & Sendable>: SortComparator, Sendable {
    public var order: SortOrder
    public init(order: SortOrder = .forward) { self.order = order }
    public func compare(_ lhs: Value?, _ rhs: Value?) -> ComparisonResult { EmptyLast.compare(lhs, rhs, order: order) }
}
