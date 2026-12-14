import Foundation

/// What an account argument asks for, before any account is looked up.
public enum AccountChoice: Sendable, Equatable {
    /// The account with the most quota left (`best`).
    case best
    /// The other account (`next` or `other`).
    case other
    /// A number, email, alias or prefix, for `Store.find`.
    case named(String)

    /// An alias or email spelled exactly like a keyword names that account, as in
    /// `Store.find`.
    public static func parse(_ selector: String, accounts: [Account]) -> AccountChoice {
        let s = selector.lowercased()
        if accounts.contains(where: { $0.email.lowercased() == s || $0.alias?.lowercased() == s }) {
            return .named(selector)
        }
        switch s {
        case "best": return .best
        case "next", "other": return .other
        default: return .named(selector)
        }
    }
}

/// Picks the account to switch to by quota left.
public enum BestAccount {
    /// Below this an account shows 0% and counts as used up.
    static let empty = 0.005

    /// How much quota an account has left, compared field by field, highest first.
    public struct Score: Sendable, Equatable, Comparable {
        /// The lowest 5h bucket over all model groups (the lowest bucket without any).
        public var min5h: Double
        /// The lowest weekly bucket over all model groups (the lowest bucket without any).
        public var minWeekly: Double
        /// The lowest bucket of all.
        public var lowest: Double

        public static func < (a: Score, b: Score) -> Bool {
            (a.min5h, a.minWeekly, a.lowest) < (b.min5h, b.minWeekly, b.lowest)
        }
    }

    public enum Assessment: Sendable, Equatable {
        case usable(Score)
        /// Why the account cannot take a switch.
        case unusable(String)
    }

    public static func assess(_ u: UsageResult) -> Assessment {
        if let error = u.error { return .unusable("quota unknown: \(error)") }
        let buckets = u.groups.flatMap(\.buckets)
        guard let lowest = buckets.map(\.remaining).min() else { return .unusable("no quota reported") }
        if buckets.allSatisfy({ $0.remaining < empty }) {
            let windows = u.groups.map { g in
                "\(g.shortName) " + g.buckets.map { "\($0.window) 0%" }.joined(separator: ", ")
            }
            return .unusable("no quota left (\(windows.joined(separator: "; ")))")
        }
        func minimum(_ window: String) -> Double {
            buckets.filter { $0.window == window }.map(\.remaining).min() ?? lowest
        }
        return .usable(Score(min5h: minimum("5h"), minWeekly: minimum("weekly"), lowest: lowest))
    }

    /// The account with the most quota left, never `excluding` (the account the
    /// session uses; nil to allow it), one whose quota could not be read, or one that
    /// is used up. Ties keep the order of `accounts`. Throws, listing why each account
    /// was passed over, when none is left.
    public static func pick(accounts: [Account], usage: [UsageResult], excluding: String?) throws -> Account {
        guard !accounts.isEmpty else { throw AgyxError.notFound("no accounts yet; run `agyx add` or `agyx import`") }
        var byEmail: [String: UsageResult] = [:]
        for u in usage where byEmail[u.email.lowercased()] == nil { byEmail[u.email.lowercased()] = u }
        var best: (account: Account, score: Score)?
        var passed: [String] = []
        for a in accounts {
            if let excluding, a.email.caseInsensitiveCompare(excluding) == .orderedSame {
                passed.append("\(a.email): in use by this session")
                continue
            }
            guard let u = byEmail[a.email.lowercased()] else {
                passed.append("\(a.email): quota not checked")
                continue
            }
            switch assess(u) {
            case .unusable(let why):
                passed.append("\(a.email): \(why)")
            case .usable(let score):
                if best.map({ score > $0.score }) ?? true { best = (a, score) }
            }
        }
        guard let best else {
            let which = excluding == nil ? "no account" : "no other account"
            throw AgyxError.failed("\(which) has quota left to switch to: " + passed.joined(separator: "; "))
        }
        return best.account
    }
}
