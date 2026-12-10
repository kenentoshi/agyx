import Foundation

public enum API {
    static let base = "https://daily-cloudcode-pa.googleapis.com/v1internal:"

    static func call<T: Decodable>(_ method: String, token: String, body: [String: Any], as: T.Type) async throws -> T {
        var req = URLRequest(url: URL(string: base + method)!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(Agy.userAgent, forHTTPHeaderField: "User-Agent")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            var msg = String(decoding: data, as: UTF8.self)
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let err = obj["error"] as? [String: Any], let m = err["message"] as? String {
                msg = m
            }
            if let r = msg.range(of: ". ") { msg = String(msg[..<r.lowerBound]) }
            throw AgyxError.failed("\(method): HTTP \(code): \(msg.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    struct Tier: Decodable { var id: String?; var name: String? }
    struct LoadCodeAssist: Decodable { var currentTier: Tier?; var paidTier: Tier? }
    struct QuotaSummary: Decodable { var groups: [QuotaGroup]? }

    /// Quota left for one account, the same numbers `agy usage` shows.
    public static func usage(for email: String) async -> UsageResult {
        var r = UsageResult(email: email, tier: nil, groups: [], error: nil)
        let token: OAuthToken
        do {
            token = try await OAuth.freshToken(for: email)
        } catch {
            r.error = "\(error)"
            return r
        }
        async let lca = try? call("loadCodeAssist", token: token.accessToken,
                                  body: ["metadata": ["ideType": "ANTIGRAVITY"]], as: LoadCodeAssist.self)
        do {
            let q = try await call("retrieveUserQuotaSummary", token: token.accessToken,
                                   body: ["project": "aicode-consumers"], as: QuotaSummary.self)
            r.groups = q.groups ?? []
        } catch {
            r.error = "\(error)"
        }
        if let l = await lca {
            r.tier = l.paidTier?.name ?? l.currentTier?.name
        }
        return r
    }

    public static func usage(for emails: [String]) async -> [UsageResult] {
        await withTaskGroup(of: (Int, UsageResult).self) { group in
            for (i, e) in emails.enumerated() {
                group.addTask { (i, await usage(for: e)) }
            }
            var out = [UsageResult?](repeating: nil, count: emails.count)
            for await (i, r) in group { out[i] = r }
            return out.compactMap { $0 }
        }
    }

    public struct Profile: Codable, Sendable {
        public var name: String?
        public var picture: String?
    }

    /// Google profile name and photo URL for an account (needs the profile scope, which agy's sign-in grants).
    public static func profile(for email: String) async throws -> Profile {
        let t = try await OAuth.freshToken(for: email)
        var req = URLRequest(url: URL(string: "https://www.googleapis.com/oauth2/v3/userinfo")!)
        req.timeoutInterval = 15
        req.setValue("Bearer \(t.accessToken)", forHTTPHeaderField: "Authorization")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw AgyxError.failed("userinfo: HTTP \((resp as? HTTPURLResponse)?.statusCode ?? 0)")
        }
        return try JSONDecoder().decode(Profile.self, from: data)
    }
}
