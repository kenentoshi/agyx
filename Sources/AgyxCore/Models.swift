import Foundation

/// Mirrors Go's oauth2.Token JSON, which is what agy stores.
public struct OAuthToken: Codable, Sendable {
    public var accessToken: String
    public var tokenType: String?
    public var refreshToken: String?
    public var expiry: Date?
    public var expiresIn: Int?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case refreshToken = "refresh_token"
        case expiry
        case expiresIn = "expires_in"
    }

    public init(accessToken: String, tokenType: String?, refreshToken: String?, expiry: Date?) {
        self.accessToken = accessToken
        self.tokenType = tokenType
        self.refreshToken = refreshToken
        self.expiry = expiry
        self.expiresIn = expiry.map { max(0, Int($0.timeIntervalSinceNow)) }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        accessToken = try c.decodeIfPresent(String.self, forKey: .accessToken) ?? ""
        tokenType = try c.decodeIfPresent(String.self, forKey: .tokenType)
        refreshToken = try c.decodeIfPresent(String.self, forKey: .refreshToken)
        expiresIn = try c.decodeIfPresent(Int.self, forKey: .expiresIn)
        expiry = try c.decodeIfPresent(String.self, forKey: .expiry).flatMap(RFC3339.parse)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(accessToken, forKey: .accessToken)
        try c.encodeIfPresent(tokenType, forKey: .tokenType)
        try c.encodeIfPresent(refreshToken, forKey: .refreshToken)
        try c.encodeIfPresent(expiry.map(RFC3339.format), forKey: .expiry)
        try c.encodeIfPresent(expiresIn, forKey: .expiresIn)
    }

    /// Valid for at least ten more minutes.
    public var isFresh: Bool {
        guard !accessToken.isEmpty, let e = expiry else { return false }
        return e.timeIntervalSinceNow > 600
    }
}

/// The JSON agy keeps in its keychain item: service "gemini", account "antigravity"
/// (standard slot), or account "antigravity-unified" (agy 1.5.30+ unified session).
public struct AgySlot: Codable, Sendable {
    public var token: OAuthToken
    public var authMethod: String?
    public var idTokenEmail: String?
    public var writerID: String?
    /// Set (true) by agy 1.5.30+ in the unified-session slot; nil in the standard slot.
    public var unified: Bool?
    public var userTier: String?

    enum CodingKeys: String, CodingKey {
        case token
        case authMethod = "auth_method"
        case idTokenEmail = "id_token_email"
        case writerID = "writer_id"
        case unified
        case userTier = "user_tier"
    }

    public init(token: OAuthToken, authMethod: String?, idTokenEmail: String?, writerID: String?,
                unified: Bool? = nil, userTier: String? = nil) {
        self.token = token
        self.authMethod = authMethod
        self.idTokenEmail = idTokenEmail
        self.writerID = writerID
        self.unified = unified
        self.userTier = userTier
    }
}

public struct Account: Codable, Sendable, Hashable {
    public var email: String
    public var alias: String?
    public var added: String?

    public init(email: String, alias: String?, added: String?) {
        self.email = email
        self.alias = alias
        self.added = added
    }

    /// Short label: the alias, or the part of the email before the @.
    public var label: String {
        if let alias, !alias.isEmpty { return alias }
        return email.split(separator: "@").first.map(String.init) ?? email
    }
}

public struct QuotaBucket: Codable, Sendable, Hashable {
    public var id: String
    public var name: String?
    public var window: String
    public var resetTime: String?
    public var remaining: Double

    enum CodingKeys: String, CodingKey {
        case id = "bucketId"
        case name = "displayName"
        case window
        case resetTime
        case remaining = "remainingFraction"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(String.self, forKey: .id) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name)
        window = try c.decodeIfPresent(String.self, forKey: .window) ?? ""
        resetTime = try c.decodeIfPresent(String.self, forKey: .resetTime)
        remaining = try c.decodeIfPresent(Double.self, forKey: .remaining) ?? 0
    }

    public var resetDate: Date? { resetTime.flatMap(RFC3339.parse) }
}

public struct QuotaGroup: Codable, Sendable, Hashable {
    public var name: String
    public var buckets: [QuotaBucket]

    enum CodingKeys: String, CodingKey {
        case name = "displayName"
        case buckets
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        buckets = try c.decodeIfPresent([QuotaBucket].self, forKey: .buckets) ?? []
    }

    /// "Gemini Models" -> "Gemini", "Claude and GPT models" -> "Claude/GPT".
    public var shortName: String {
        var s = name
        for suffix in [" Models", " models"] where s.hasSuffix(suffix) {
            s = String(s.dropLast(suffix.count))
        }
        return s.replacingOccurrences(of: " and ", with: "/")
    }
}

public struct UsageResult: Codable, Sendable {
    public var email: String
    public var tier: String?
    public var groups: [QuotaGroup]
    public var error: String?

    /// Lowest remaining fraction across every bucket.
    public var lowest: Double? { groups.flatMap(\.buckets).map(\.remaining).min() }
}

public enum RFC3339 {
    /// Parses RFC 3339 with any number of fractional-second digits (Go writes up to nine).
    public static func parse(_ s: String) -> Date? {
        var main = s
        var fraction = 0.0
        if let dot = s.firstIndex(of: ".") {
            var end = s.index(after: dot)
            while end < s.endIndex, s[end].isNumber { end = s.index(after: end) }
            fraction = Double("0" + s[dot..<end]) ?? 0
            main = String(s[..<dot]) + String(s[end...])
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: main).map { $0.addingTimeInterval(fraction) }
    }

    public static func format(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f.string(from: d)
    }
}

public enum Durations {
    /// "5d 2h", "3h 12m", "42m".
    public static func short(until date: Date, now: Date = Date()) -> String {
        let secs = Int(date.timeIntervalSince(now).rounded())
        if secs < 60 { return "<1m" }
        let mins = (secs + 30) / 60
        let d = mins / 1440, h = (mins % 1440) / 60, m = mins % 60
        if d > 0 { return "\(d)d \(h)h" }
        if h > 0 { return "\(h)h \(m)m" }
        return "\(m)m"
    }
}

/// "someone@gmail.com" -> "so*****ne@gmail.com": keeps the ends of the local part
/// and the domain, hides the middle (and the length) behind five asterisks.
public func maskEmail(_ email: String) -> String {
    guard let at = email.lastIndex(of: "@") else { return email }
    let local = Array(email[..<at]), domain = email[at...]
    let stars = "*****"
    switch local.count {
    case 0: return email
    case 1...2: return String(local.prefix(1)) + stars + domain
    case 3...4: return String(local.prefix(1)) + stars + String(local.suffix(1)) + domain
    default: return String(local.prefix(2)) + stars + String(local.suffix(2)) + domain
    }
}
