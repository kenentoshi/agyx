import Foundation

/// Saved accounts and agy's credential slot.
///
/// - Account index (non-secret): ~/.config/agyx/accounts.json
/// - Last chosen account: ~/.config/agyx/pin
/// - Per-account tokens: keychain service "agyx", account = email
/// - agy's own credential: keychain service "gemini", account "antigravity"
///
/// agy 1.5.30+ also has a unified-session slot (keychain "gemini"/"antigravity-unified",
/// file mirror ~/.gemini/jetski-standalone-oauth-token-unified). While the empty marker
/// file ~/.gemini/antigravity-unified-session exists, agy reads only that slot and
/// ignores "gemini"/"antigravity" entirely.
public enum Store {
    public static let agyService = "gemini"
    public static let agyAccount = "antigravity"
    public static let agyUnifiedAccount = "antigravity-unified"
    public static let service = "agyx"

    // MARK: injection (tests)

    /// Secret storage; tests replace it with an in-memory store.
    nonisolated(unsafe) static var keychain: any SecretStore = SystemKeychain()
    /// Replaces ~/.gemini (tests).
    nonisolated(unsafe) static var geminiDirOverride: URL?
    /// Replaces ~/.config/agyx (tests).
    nonisolated(unsafe) static var configDirOverride: URL?
    /// Replaces the OAuth refresh in `switchTo` (tests).
    nonisolated(unsafe) static var freshTokenOverride: (@Sendable (String) async throws -> OAuthToken)?

    // MARK: agy paths

    /// agy's state directory, ~/.gemini.
    public static var agyGeminiDir: URL {
        geminiDirOverride ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini")
    }
    /// Empty marker: while it exists agy 1.5.30+ reads only the unified slot.
    public static var agyUnifiedFlagURL: URL { agyGeminiDir.appendingPathComponent("antigravity-unified-session") }
    /// File mirror of the unified slot (used by agy when the keychain is unavailable).
    public static var agyUnifiedFileURL: URL { agyGeminiDir.appendingPathComponent("jetski-standalone-oauth-token-unified") }
    /// File mirror of the standard slot.
    public static var agyLegacyFileURL: URL { agyGeminiDir.appendingPathComponent("jetski-standalone-oauth-token") }

    public static var configDir: URL {
        if let o = configDirOverride { return o }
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
        try keychain.delete(service: service, account: email)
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
            v = try keychain.get(service: service, account: email)
        } catch AgyxError.notFound {
            throw AgyxError.notFound("No saved sign-in for this account. Add it again.")
        }
        return try JSONDecoder().decode(OAuthToken.self, from: Data(v.utf8))
    }

    public static func saveToken(_ t: OAuthToken, for email: String) throws {
        let data = try JSONEncoder().encode(t)
        try keychain.set(service: service, account: email, value: String(decoding: data, as: UTF8.self))
    }

    // MARK: agy slot

    /// True while agy 1.5.30+ reads only its unified-session slot.
    public static var isUnifiedSessionActive: Bool {
        FileManager.default.fileExists(atPath: agyUnifiedFlagURL.path)
    }

    /// The slot agy will use on its next start: the unified one while the marker
    /// exists (even when that slot is missing, as agy then asks to sign in), else
    /// the standard one.
    public static func readSlot() throws -> AgySlot {
        guard isUnifiedSessionActive else { return try readStandardSlot() }
        let v: String
        do {
            v = try keychain.get(service: agyService, account: agyUnifiedAccount)
        } catch AgyxError.notFound {
            throw AgyxError.notFound("agy's unified-session marker \(agyUnifiedFlagURL.path) is set but keychain item \(agyService)/\(agyUnifiedAccount) is missing, so agy will ask to sign in; switch accounts with agyx to fix it")
        }
        return try decodeSlot(v, account: agyUnifiedAccount)
    }

    /// The standard slot ("gemini"/"antigravity"), whatever the unified marker says.
    public static func readStandardSlot() throws -> AgySlot {
        try decodeSlot(try keychain.get(service: agyService, account: agyAccount), account: agyAccount)
    }

    static func decodeSlot(_ v: String, account: String) throws -> AgySlot {
        do {
            return try JSONDecoder().decode(AgySlot.self, from: Data(v.utf8))
        } catch {
            throw AgyxError.failed("unexpected format in agy's keychain item \(agyService)/\(account): \(error)")
        }
    }

    /// The account agy will start as, or nil when it will ask to sign in.
    public static func slotEmail() -> String? {
        guard let e = (try? readSlot())?.idTokenEmail, !e.isEmpty else { return nil }
        return e
    }

    /// What `watchLoop` compares to notice sign-ins and refreshes in either slot.
    public struct SlotStamps: Equatable, Sendable {
        /// The standard slot's item.
        public var standard: Keychain.Stamps?
        /// Whether the unified-session marker exists.
        public var unifiedSession: Bool
        /// The unified slot's item; only read while the marker exists.
        public var unified: Keychain.Stamps?

        public init(standard: Keychain.Stamps?, unifiedSession: Bool, unified: Keychain.Stamps?) {
            self.standard = standard
            self.unifiedSession = unifiedSession
            self.unified = unified
        }

        /// A slot was (re)created or the unified marker appeared since `old`.
        public func isNewSignIn(since old: SlotStamps?) -> Bool {
            if let c = standard?.created, c != old?.standard?.created { return true }
            if unifiedSession {
                if old?.unifiedSession != true { return true }
                if let c = unified?.created, c != old?.unified?.created { return true }
            }
            return false
        }
    }

    public static func slotStamps() -> SlotStamps {
        let active = isUnifiedSessionActive
        return SlotStamps(
            standard: keychain.stamps(service: agyService, account: agyAccount),
            unifiedSession: active,
            unified: active ? keychain.stamps(service: agyService, account: agyUnifiedAccount) : nil)
    }

    /// Removes agy's unified-session state (marker, keychain item, file mirrors) so
    /// agy goes back to the standard slot. Missing pieces are fine; other errors are not.
    public static func clearUnifiedSlot() throws {
        try removeIfPresent(agyUnifiedFlagURL)
        try keychain.delete(service: agyService, account: agyUnifiedAccount)
        try removeIfPresent(agyUnifiedFileURL)
        try removeIfPresent(agyLegacyFileURL)
    }

    static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let e as CocoaError where e.code == .fileNoSuchFile {
            // Already gone.
        } catch let e as NSError where e.domain == NSPOSIXErrorDomain && e.code == Int(ENOENT) {
            // Already gone.
        }
    }

    /// Writes the standard slot and clears the unified one, so agy (1.5.30+ included)
    /// starts as `email`.
    public static func writeSlot(email: String, token: OAuthToken) throws {
        var id = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, id.count, &id)
        let slot = AgySlot(token: token, authMethod: "consumer", idTokenEmail: email, writerID: base64URL(Data(id)))
        let data = try JSONEncoder().encode(slot)
        try keychain.set(service: agyService, account: agyAccount, value: String(decoding: data, as: UTF8.self))
        try clearUnifiedSlot()
    }

    /// Saves the account agy is signed in with right now.
    @discardableResult
    public static func importSlot(alias: String?) throws -> String {
        let s = try readSlot()
        if s.unified == true || isUnifiedSessionActive {
            // agy 1.5.30+ signs unified sessions in with another OAuth client, whose
            // refresh token agyx cannot refresh with the client it finds in agy.
            let target = s.idTokenEmail.flatMap { $0.isEmpty ? nil : $0 }
            let cmd = target.map { "agyx add --hint \($0)" } ?? "agyx add"
            throw AgyxError.failed("agy is signed in\(target.map { " as \($0)" } ?? "") through its unified session, whose sign-in agyx cannot refresh; run `\(cmd)` to add the account instead")
        }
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
        let t: OAuthToken
        if let f = freshTokenOverride {
            t = try await f(email)
        } else {
            t = try await OAuth.freshToken(for: email)
        }
        try writeSlot(email: email, token: t)
        try setPinned(email)
    }

    /// What `ensureSlotReadyForLaunch` changed.
    public enum LaunchRepair: Equatable, Sendable {
        /// agy already had a usable account.
        case none
        /// Switched to the chosen (pinned) account.
        case switchedToPin(String)
        /// Removed a unified-session marker that pointed at nothing; agy goes back to
        /// the standard slot's account. `pinError` says why the pinned account was not used.
        case restoredStandardSlot(email: String?, pinError: String?)
        /// Nothing to switch to; agy will ask to sign in.
        case unresolved
    }

    /// Before starting agy: when agy would ask to sign in (no usable slot, e.g. a
    /// unified-session marker left without its keychain item), switch to the chosen
    /// account, or else bring back a usable standard slot. Leaves a usable slot alone.
    @discardableResult
    public static func ensureSlotReadyForLaunch() async throws -> LaunchRepair {
        if slotEmail() != nil { return .none }
        var pinError: String?
        if let pin = pinned(),
           let acc = ((try? accounts()) ?? []).first(where: { $0.email.caseInsensitiveCompare(pin) == .orderedSame }) {
            do {
                try await switchTo(email: acc.email)
                return .switchedToPin(acc.email)
            } catch {
                pinError = "\(error)"
            }
        }
        if isUnifiedSessionActive, let s = try? readStandardSlot(), let e = s.idTokenEmail, !e.isEmpty {
            try clearUnifiedSlot()
            return .restoredStandardSlot(email: e, pinError: pinError)
        }
        if let pinError { throw AgyxError.failed(pinError) }
        return .unresolved
    }
}

func base64URL(_ d: Data) -> String {
    d.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
