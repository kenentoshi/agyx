import Foundation

/// `agyx ls --json`.
public struct AccountListing: Encodable, Sendable, Equatable {
    public struct Entry: Encodable, Sendable, Equatable {
        /// The number `agyx ls` shows, which also selects the account (1-based).
        public var index: Int
        public var email: String
        public var alias: String?
        /// agy uses this account now.
        public var current: Bool

        enum CodingKeys: String, CodingKey { case index, email, alias, current }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(index, forKey: .index)
            try c.encode(email, forKey: .email)
            try c.encode(alias, forKey: .alias)
            try c.encode(current, forKey: .current)
        }
    }

    /// The account agy uses now, saved or not.
    public var current: String?
    public var accounts: [Entry]

    public init(accounts: [Account], current: String?) {
        self.current = current
        self.accounts = accounts.enumerated().map { i, a in
            Entry(index: i + 1, email: a.email, alias: a.alias,
                  current: current.map { a.email.caseInsensitiveCompare($0) == .orderedSame } ?? false)
        }
    }

    enum CodingKeys: String, CodingKey { case current, accounts }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(current, forKey: .current)
        try c.encode(accounts, forKey: .accounts)
    }
}

public enum JSONOutput {
    /// Indented, with sorted keys, for scripts and people alike; empty arrays and
    /// objects as `[]` and `{}` (JSONEncoder puts a blank line inside them).
    public static func string<T: Encodable>(_ value: T) throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // A raw newline only occurs between tokens (strings escape theirs), so this
        // never touches a value.
        return String(decoding: try enc.encode(value), as: UTF8.self)
            .replacingOccurrences(of: "\\[\\n\\s*\\]", with: "[]", options: .regularExpression)
            .replacingOccurrences(of: "\\{\\n\\s*\\}", with: "{}", options: .regularExpression)
    }
}
