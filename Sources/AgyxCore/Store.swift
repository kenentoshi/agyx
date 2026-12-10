import Foundation

/// Saved accounts and agy's credential slot.
///
/// - Account index (non-secret): ~/.config/agyx/accounts.json
/// - Last chosen account: ~/.config/agyx/pin
/// - Per-account tokens: keychain service "agyx", account = email
/// - agy's own credential: keychain service "gemini", account "antigravity"
public enum Store {
    public static let agyService = "gemini"
    public static let agyAccount = "antigravity"
    public static let service = "agyx"

    public static var configDir: URL {
        if let x = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"], !x.isEmpty {
            return URL(fileURLWithPath: x).appendingPathComponent("agyx")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/agyx")
    }

    static var indexURL: URL { configDir.appendingPathComponent("accounts.json") }
    static var pinURL: URL { configDir.appendingPathComponent("pin") }

    // MARK: accounts

    public static func accounts() throws -> [Account] {
        let data: Data
        do {
            data = try Data(contentsOf: indexURL)
        } catch let e as CocoaError where e.code == .fileReadNoSuchFile {
            return []
        } catch {
            // Most often agy's terminal sandbox, which hides ~/.config from commands.
            throw AgyxError.failed("cannot read \(indexURL.path) (blocked by a sandbox? inside agy, run agyx with BypassSandbox): \(error.localizedDescription)")
        }
        return try JSONDecoder().decode([Account].self, from: data)
    }

    public static func save(_ accounts: [Account]) throws {
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        var data = try enc.encode(accounts)
        data.append(0x0A)
        try data.write(to: indexURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: indexURL.path)
    }

    /// Resolves a selector: 1-based number, exact email or alias, or a unique prefix.
    public static func find(_ selector: String, in accounts: [Account]) throws -> Int {
        guard !accounts.isEmpty else { throw AgyxError.notFound("no accounts yet; run `agyx add` or `agyx import`") }
        if let n = Int(selector) {
            guard n >= 1 && n <= accounts.count else { throw AgyxError.notFound("no account #\(n) (have \(accounts.count))") }
            return n - 1
        }
        let s = selector.lowercased()
        if let i = accounts.firstIndex(where: { $0.email.lowercased() == s || $0.alias?.lowercased() == s }) {
            return i
        }
        if s == "next" || s == "other" {
            // The account after the one agy uses now, wrapping around.
            let current = slotEmail()?.lowercased()
            let i = accounts.firstIndex { $0.email.lowercased() == current } ?? -1
            return (i + 1) % accounts.count
        }
        let hits = accounts.indices.filter {
            accounts[$0].email.lowercased().hasPrefix(s) || (accounts[$0].alias?.lowercased().hasPrefix(s) ?? false)
        }
        if hits.count > 1 { throw AgyxError.failed("\"\(selector)\" matches more than one account") }
        guard let i = hits.first else { throw AgyxError.notFound("no account matches \"\(selector)\"") }
        return i
    }

    public static func account(_ selector: String) throws -> Account {
        let accs = try accounts()
        return accs[try find(selector, in: accs)]
    }

    public static func upsert(email: String, alias: String?) throws {
        var accs = try accounts()
        let alias = alias?.isEmpty == true ? nil : alias
        if let i = accs.firstIndex(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame }) {
            if let alias { accs[i].alias = alias }
        } else {
            accs.append(Account(email: email, alias: alias, added: RFC3339.format(Date())))
        }
        try save(accs)
    }

    public static func setAlias(_ alias: String?, for email: String) throws {
        var accs = try accounts()
        let alias = alias?.trimmingCharacters(in: .whitespaces)
        if let alias, !alias.isEmpty,
           let other = accs.first(where: { $0.alias?.lowercased() == alias.lowercased() && $0.email != email }) {
            throw AgyxError.failed("alias \"\(alias)\" is already used by \(other.email)")
        }
        guard let i = accs.firstIndex(where: { $0.email == email }) else { throw AgyxError.notFound("no account \(email)") }
        accs[i].alias = (alias?.isEmpty ?? true) ? nil : alias
        try save(accs)
    }

    public static func remove(email: String) throws {
        try Keychain.delete(service: service, account: email)
        try save(try accounts().filter { $0.email != email })
        if pinned() == email { try? FileManager.default.removeItem(at: pinURL) }
    }

    // MARK: pin

    public static func pinned() -> String? {
        guard let s = try? String(contentsOf: pinURL, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }

    public static func setPinned(_ email: String) throws {
        try FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        try Data((email + "\n").utf8).write(to: pinURL, options: .atomic)
    }

    // MARK: tokens

    public static func token(for email: String) throws -> OAuthToken {
        let v: String
        do {
            v = try Keychain.get(service: service, account: email)
        } catch AgyxError.notFound {
            throw AgyxError.notFound("No saved sign-in for this account. Add it again.")
        }
        return try JSONDecoder().decode(OAuthToken.self, from: Data(v.utf8))
    }

    public static func saveToken(_ t: OAuthToken, for email: String) throws {
        let data = try JSONEncoder().encode(t)
        try Keychain.set(service: service, account: email, value: String(decoding: data, as: UTF8.self))
    }

    // MARK: agy slot

    public static func readSlot() throws -> AgySlot {
        let v = try Keychain.get(service: agyService, account: agyAccount)
        do {
            return try JSONDecoder().decode(AgySlot.self, from: Data(v.utf8))
        } catch {
            throw AgyxError.failed("unexpected format in agy's keychain item: \(error)")
        }
    }

    public static func slotEmail() -> String? { (try? readSlot())?.idTokenEmail }

    public static func slotStamps() -> Keychain.Stamps? { Keychain.stamps(service: agyService, account: agyAccount) }

    public static func writeSlot(email: String, token: OAuthToken) throws {
        var id = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, id.count, &id)
        let slot = AgySlot(token: token, authMethod: "consumer", idTokenEmail: email, writerID: base64URL(Data(id)))
        let data = try JSONEncoder().encode(slot)
        try Keychain.set(service: agyService, account: agyAccount, value: String(decoding: data, as: UTF8.self))
    }

    /// Saves the account agy is signed in with right now.
    @discardableResult
    public static func importSlot(alias: String?) throws -> String {
        let s = try readSlot()
        guard let email = s.idTokenEmail, !email.isEmpty, s.token.refreshToken?.isEmpty == false else {
            throw AgyxError.failed("agy's keychain item has no refresh token or email")
        }
        if let m = s.authMethod, !m.isEmpty, m != "consumer" {
            throw AgyxError.failed("agy is signed in with auth method \"\(m)\"; only personal Google accounts are supported")
        }
        try saveToken(s.token, for: email)
        try upsert(email: email, alias: alias)
        return email
    }

    /// Makes `email` agy's account for its next launch and remembers the choice.
    public static func switchTo(email: String) async throws {
        let t = try await OAuth.freshToken(for: email)
        try writeSlot(email: email, token: t)
        try setPinned(email)
    }
}

func base64URL(_ d: Data) -> String {
    d.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
