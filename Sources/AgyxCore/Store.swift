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
        let pin = try PendingPin.prepare(email)
        defer { pin.discard() }
        try pin.commit()
    }

    /// A choice of account written beside the pin, then moved over it in one step
    /// (rename(2)). A switch prepares it before touching agy's slot, so a config
    /// directory that cannot be written fails the switch while nothing has changed.
    struct PendingPin {
        /// The temporary file.
        let url: URL

        /// Writes `email` to a new temporary file in the config directory and flushes
        /// it to disk. Throws, leaving no file behind, when that is not possible.
        static func prepare(_ email: String) throws -> PendingPin {
            let pin = PendingPin(url: Store.configDir.appendingPathComponent(".pin-\(UUID().uuidString).tmp"))
            do {
                try FileManager.default.createDirectory(at: Store.configDir, withIntermediateDirectories: true)
                try Data((email + "\n").utf8).write(to: pin.url, options: .withoutOverwriting)
                let h = try FileHandle(forWritingTo: pin.url)
                defer { try? h.close() }
                try h.synchronize()
            } catch {
                pin.discard()
                throw AgyxError.failed("cannot save the chosen account in \(Store.configDir.path): \(error.localizedDescription)")
            }
            return pin
        }

        /// Replaces the pin with the prepared choice, all or nothing.
        func commit() throws {
            guard rename(url.path, Store.pinURL.path) == 0 else {
                let code = errno
                throw AgyxError.failed("cannot replace \(Store.pinURL.path): \(String(cString: strerror(code)))")
            }
        }

        /// Removes the temporary file if it is still there (not committed).
        func discard() {
            try? Store.removeIfPresent(url)
        }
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
    /// the standard one. Throws `AgyxError.notFound` only when that slot is
    /// confirmed absent; any other error means it could not be read.
    public static func readSlot() throws -> AgySlot {
        try readSlot(unified: isUnifiedSessionActive)
    }

    static func readSlot(unified: Bool) throws -> AgySlot {
        guard unified else { return try readStandardSlot() }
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

    /// What agy will find in the slot it reads on its next start.
    public enum SlotState: Equatable, Sendable {
        /// agy starts as `email`; `unified` says it reads the unified-session slot.
        case signedIn(email: String, unified: Bool)
        /// The slot agy reads is confirmed absent (the keychain said "not found"), so
        /// agy will ask to sign in. `unifiedFlag`: under the unified-session marker.
        case missing(unifiedFlag: Bool)
        /// The slot could not be read (keychain error, unexpected format, no email).
        /// agy may well be signed in, so nothing may repair or remove it.
        case unreadable(reason: String, unifiedFlag: Bool)

        public var email: String? {
            if case .signedIn(let e, _) = self { return e }
            return nil
        }
    }

    /// Probes agy's slot. Only a confirmed absence reads as `.missing`; every other
    /// failure is `.unreadable`, which automatic repairs must leave alone.
    public static func slotState() -> SlotState {
        let unified = isUnifiedSessionActive
        do {
            let s = try readSlot(unified: unified)
            guard let e = s.idTokenEmail, !e.isEmpty else {
                return .unreadable(reason: "agy's keychain item \(agyService)/\(unified ? agyUnifiedAccount : agyAccount) has no email",
                                   unifiedFlag: unified)
            }
            return .signedIn(email: e, unified: unified)
        } catch AgyxError.notFound {
            return .missing(unifiedFlag: unified)
        } catch {
            return .unreadable(reason: "\(error)", unifiedFlag: unified)
        }
    }

    /// The account agy will start as, or nil when it will ask to sign in (or its
    /// slot cannot be read).
    public static func slotEmail() -> String? {
        slotState().email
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

        /// Whether agy signed in since `old` in the slot it reads now: the unified marker
        /// appeared, or the item of the slot agy reads was (re)created. A new item in the
        /// slot agy does not read (an older agy session signing in again in the standard
        /// slot under the unified marker) does not count, even when the slot agy reads
        /// was refreshed too.
        public func isNewSignIn(since old: SlotStamps?) -> Bool {
            if unifiedSession {
                if old?.unifiedSession != true { return true }
                guard let c = unified?.created else { return false }
                return c != old?.unified?.created
            }
            guard let c = standard?.created else { return false }
            return c != old?.standard?.created
        }

        /// Whether the item agy reads changed since `previous`, or agy moved to the
        /// other slot. A change to the item of the slot agy does not read (an older agy
        /// session refreshing the standard slot under the unified marker) does not count.
        public func activeSlotChanged(from previous: SlotStamps?) -> Bool {
            guard let previous, previous.unifiedSession == unifiedSession else { return true }
            return unifiedSession ? previous.unified != unified : previous.standard != standard
        }

        /// The unified marker exists without its keychain item, as far as the stamps
        /// tell (a keychain error also reads as no item): worth probing with `slotState()`.
        public var suggestsDanglingMarker: Bool { unifiedSession && unified == nil }

        /// The creation time of the item agy reads in `state`, as these stamps saw it:
        /// nil unless `state` is signed in, these stamps saw agy read the same slot
        /// (the unified marker as `state` saw it) and include that item. Signing in
        /// again with the same account recreates the item and changes only this.
        public func created(of state: SlotState) -> String? {
            guard case .signedIn(_, let unified) = state, unified == unifiedSession else { return nil }
            return unified ? self.unified?.created : standard?.created
        }
    }

    public static func slotStamps() -> SlotStamps {
        let active = isUnifiedSessionActive
        return SlotStamps(
            standard: keychain.stamps(service: agyService, account: agyAccount),
            unifiedSession: active,
            unified: active ? keychain.stamps(service: agyService, account: agyUnifiedAccount) : nil)
    }

    /// Removes agy's unified-session state so agy goes back to the standard slot.
    ///
    /// The marker goes first: failing to remove it throws, as agy then still reads the
    /// unified slot. Once it is gone agy no longer reads the rest (keychain item, file
    /// mirrors), so failing to remove those does not throw; they are returned as
    /// leftovers for the caller to report. Missing pieces are fine.
    public static func clearUnifiedSlot() throws -> [String] {
        try removeIfPresent(agyUnifiedFlagURL)
        var leftovers: [String] = []
        do {
            try keychain.delete(service: agyService, account: agyUnifiedAccount)
        } catch {
            leftovers.append("could not remove agy's old unified-session keychain item \(agyService)/\(agyUnifiedAccount): \(error)")
        }
        for url in [agyUnifiedFileURL, agyLegacyFileURL] {
            do {
                try removeIfPresent(url)
            } catch {
                leftovers.append("could not remove agy's old unified-session file \(url.path): \(error.localizedDescription)")
            }
        }
        return leftovers
    }

    /// What to tell the user about leftovers from `clearUnifiedSlot`, if any.
    public static func leftoverWarning(_ leftovers: [String]) -> String? {
        guard !leftovers.isEmpty else { return nil }
        return "agy no longer uses its old unified session, but " + leftovers.joined(separator: "; ")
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

    /// A switch that took effect: agy starts as `email`.
    public struct SwitchOutcome: Equatable, Sendable {
        public var email: String
        /// What failed after agy had already moved to `email`: pieces of agy's old
        /// unified session that could not be removed (see `clearUnifiedSlot`), then
        /// the choice of `email` when it could not be saved (see `commitSwitch`).
        public var leftovers: [String]

        public init(email: String, leftovers: [String] = []) {
            self.email = email
            self.leftovers = leftovers
        }

        /// What to tell the user about `leftovers`, if anything.
        public var warning: String? {
            guard !leftovers.isEmpty else { return nil }
            return "agy now starts as \(email), but " + leftovers.joined(separator: "; ")
        }
    }

    /// Writes the standard slot, then clears the unified one, so agy (1.5.30+
    /// included) starts as `email`. Throws when agy would not start as `email`
    /// (writing the standard slot or removing the unified marker failed); leftovers
    /// that could not be cleaned up after that are returned instead.
    public static func writeSlot(email: String, token: OAuthToken) throws -> SwitchOutcome {
        var id = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, id.count, &id)
        let slot = AgySlot(token: token, authMethod: "consumer", idTokenEmail: email, writerID: base64URL(Data(id)))
        let data = try JSONEncoder().encode(slot)
        try keychain.set(service: agyService, account: agyAccount, value: String(decoding: data, as: UTF8.self))
        return SwitchOutcome(email: email, leftovers: try clearUnifiedSlot())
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

    /// Makes `email` agy's account for its next launch and remembers the choice (a
    /// switch the user asked for: it overrides whatever agy uses now).
    ///
    /// Throws when agy would not start as `email`, or the choice cannot be saved (checked
    /// before agy is touched); the choice then stays as it was. Once agy does start as
    /// `email`, the switch stands: leftovers of the old unified session, and a choice
    /// that could still not be saved, come back in `SwitchOutcome.warning`.
    public static func switchTo(email: String) async throws -> SwitchOutcome {
        try commitSwitch(email: email, token: try await refreshedToken(for: email))
    }

    static func refreshedToken(for email: String) async throws -> OAuthToken {
        if let f = freshTokenOverride { return try await f(email) }
        return try await OAuth.freshToken(for: email)
    }

    /// Writes the slot and the choice together, so they never point at different accounts.
    ///
    /// The choice is written beside the pin first: when that fails, so does the switch,
    /// before agy's slot is touched. Once agy starts as `email` the switch stands, so a
    /// failure to move the choice over the pin is returned as a leftover, after those
    /// of `writeSlot`, unless the pin already names `email`.
    static func commitSwitch(email: String, token: OAuthToken) throws -> SwitchOutcome {
        let pin = try PendingPin.prepare(email)
        defer { pin.discard() }
        var outcome = try writeSlot(email: email, token: token)
        do {
            try pin.commit()
        } catch {
            let still = pinned()
            if still != email {
                outcome.leftovers.append("could not save \(email) as the chosen account (agyx still has \(still ?? "no account") chosen): \(error)")
            }
        }
        return outcome
    }

    // MARK: automatic repairs

    /// The saved account the pin names, if any.
    static func savedAccount(matching pin: String?) -> String? {
        guard let pin else { return nil }
        return ((try? accounts()) ?? []).first { $0.email.caseInsensitiveCompare(pin) == .orderedSame }?.email
    }

    /// Whether agy's slot and the choice are still as they were seen before a repair.
    ///
    /// With `created` (the creation time of the item agy read, taken before `observed`
    /// was read), that item must also still be the same one: signing in again with the
    /// same account recreates it without changing what `slotState()` reads. Here the
    /// stamp is read after the slot, so a sign-in that completes between the two reads
    /// shows either way; a stamp that cannot be read counts as changed.
    static func isUnchanged(slot observed: SlotState, created: String?, pin pinWas: String?) -> Bool {
        guard slotState() == observed, pinned() == pinWas else { return false }
        guard let created else { return true }
        return slotStamps().created(of: observed) == created
    }

    /// How an automatic restore of the chosen account ended.
    public enum RestoreOutcome: Equatable, Sendable {
        /// agy starts as the chosen account again.
        case restored(SwitchOutcome)
        /// agy's slot or the choice changed while the token was refreshed (a sign-in
        /// in agy, a switch elsewhere): left the newer state alone.
        case superseded
        /// The refresh or the write failed with nothing else changed; try again later.
        case failed(String)
    }

    /// Puts the chosen account `pin` back without overriding anything newer: after the
    /// token refresh (which may take a while) and before writing anything, it checks
    /// that agy's slot still reads as `observed`, the item it was read from is still
    /// the one created at `observedCreated` (when given), and the choice is still
    /// `pinWas`, and otherwise gives up. A failed refresh is only reported as `.failed`
    /// while nothing changed either.
    ///
    /// `observedCreated` must be read before `observed` (see `isUnchanged`). It may only
    /// be nil when `observed` is not signed in: a sign-in then changes `observed` itself.
    public static func restorePinnedIfUnchanged(_ pin: String, observed: SlotState, observedCreated: String?,
                                                pinWas: String?) async -> RestoreOutcome {
        let token: OAuthToken
        do {
            token = try await refreshedToken(for: pin)
        } catch {
            return isUnchanged(slot: observed, created: observedCreated, pin: pinWas) ? .failed("\(error)") : .superseded
        }
        guard isUnchanged(slot: observed, created: observedCreated, pin: pinWas) else { return .superseded }
        do {
            return .restored(try commitSwitch(email: pin, token: token))
        } catch {
            return .failed("\(error)")
        }
    }

    /// For the menu bar, after a running agy session refreshed another account's token
    /// into agy's slot: puts the chosen account `pin` (the choice as read now) back,
    /// unless agy signs in again meanwhile, even as the account it uses now.
    ///
    /// `stamps` must be read before `observed`. When they lack the item `observed` was
    /// read from (it appeared in between, or its stamps could not be read), nothing
    /// shows that agy did not just sign in, so the slot is left alone (`.superseded`).
    public static func restorePinnedAfterDrift(_ pin: String, observed: SlotState, stamps: SlotStamps) async -> RestoreOutcome {
        guard let created = stamps.created(of: observed) else { return .superseded }
        return await restorePinnedIfUnchanged(pin, observed: observed, observedCreated: created, pinWas: pin)
    }

    /// What `autoRepairPinnedIfMissing` found or did.
    public enum AutoRepair: Equatable, Sendable {
        /// agy has a usable account, or is plainly signed out (no unified marker).
        case notNeeded
        /// agy's slot could not be read; left as it is.
        case unreadable(String)
        /// The marker points at nothing, but no saved account is chosen to put back.
        case noPin
        /// Tried to put the chosen account back.
        case attempted(RestoreOutcome)
    }

    /// For the menu bar app: when agy's unified-session marker is confirmed to point at
    /// nothing (`.missing(unifiedFlag: true)`), puts the chosen account back. An
    /// unreadable slot is never touched.
    public static func autoRepairPinnedIfMissing() async -> AutoRepair {
        let observed = slotState()
        switch observed {
        case .signedIn, .missing(unifiedFlag: false):
            return .notNeeded
        case .unreadable(let reason, _):
            return .unreadable(reason)
        case .missing(unifiedFlag: true):
            break
        }
        let pinWas = pinned()
        guard let pin = savedAccount(matching: pinWas) else { return .noPin }
        return .attempted(await restorePinnedIfUnchanged(pin, observed: observed, observedCreated: nil, pinWas: pinWas))
    }

    /// What `ensureSlotReadyForLaunch` changed.
    public enum LaunchRepair: Equatable, Sendable {
        /// agy already had a usable account.
        case none
        /// Switched to the chosen (pinned) account.
        case switchedToPin(SwitchOutcome)
        /// Removed a unified-session marker that pointed at nothing; agy goes back to
        /// the standard slot's account. `pinError` says why the pinned account was not
        /// used; `leftovers` as in `clearUnifiedSlot`.
        case restoredStandardSlot(email: String, pinError: String?, leftovers: [String])
        /// Nothing to switch to; agy will ask to sign in.
        case unresolved
        /// agy's slot could not be read (the reason); left as it is.
        case leftUnreadable(String)
        /// agy's slot or the choice changed during the repair; left the newer state alone.
        case superseded
    }

    /// Before starting agy: when agy would ask to sign in (its slot is confirmed
    /// missing, e.g. a unified-session marker left without its keychain item), switch
    /// to the chosen account, or else bring back a usable standard slot. Leaves a
    /// usable or unreadable slot alone, and gives up when the slot or the choice
    /// changes meanwhile.
    public static func ensureSlotReadyForLaunch() async throws -> LaunchRepair {
        let observed = slotState()
        switch observed {
        case .signedIn:
            return .none
        case .unreadable(let reason, _):
            return .leftUnreadable(reason)
        case .missing:
            break
        }
        let pinWas = pinned()
        var pinError: String?
        if let pin = savedAccount(matching: pinWas) {
            switch await restorePinnedIfUnchanged(pin, observed: observed, observedCreated: nil, pinWas: pinWas) {
            case .restored(let outcome): return .switchedToPin(outcome)
            case .superseded: return .superseded
            case .failed(let e): pinError = e
            }
        }
        // Last resort under a dangling marker: hand agy back its standard slot. Checked
        // again right before removing anything, as a sign-in may have just completed.
        guard isUnchanged(slot: observed, created: nil, pin: pinWas) else { return .superseded }
        if case .missing(unifiedFlag: true) = observed,
           let e = (try? readStandardSlot())?.idTokenEmail, !e.isEmpty {
            let leftovers = try clearUnifiedSlot()
            return .restoredStandardSlot(email: e, pinError: pinError, leftovers: leftovers)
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
