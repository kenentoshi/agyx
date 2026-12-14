import Foundation
@testable import AgyxCore

/// In-memory stand-in for the macOS keychain, with creation/modification stamps
/// that behave like `security`'s cdat/mdat.
final class MemoryKeychain: SecretStore, @unchecked Sendable {
    struct Key: Hashable { var service: String; var account: String }
    struct Item { var value: String; var created: Int; var modified: Int }

    private let lock = NSLock()
    private var items: [Key: Item] = [:]
    private var clock = 0
    private(set) var mutations = 0

    func get(service: String, account: String) throws -> String {
        try lock.withLock {
            guard let i = items[Key(service: service, account: account)] else {
                throw AgyxError.notFound("keychain item \(service)/\(account) not found")
            }
            return i.value
        }
    }

    func set(service: String, account: String, value: String) throws {
        lock.withLock {
            clock += 1
            mutations += 1
            let k = Key(service: service, account: account)
            if var i = items[k] {
                i.value = value
                i.modified = clock
                items[k] = i
            } else {
                items[k] = Item(value: value, created: clock, modified: clock)
            }
        }
    }

    func delete(service: String, account: String) throws {
        lock.withLock {
            if items.removeValue(forKey: Key(service: service, account: account)) != nil { mutations += 1 }
        }
    }

    func stamps(service: String, account: String) -> Keychain.Stamps? {
        lock.withLock {
            items[Key(service: service, account: account)].map {
                Keychain.Stamps(created: "cdat \($0.created)", modified: "mdat \($0.modified)")
            }
        }
    }

    func has(service: String, account: String) -> Bool {
        lock.withLock { items[Key(service: service, account: account)] != nil }
    }
}

/// Points Store at a temporary ~/.gemini and ~/.config/agyx and an in-memory
/// keychain for the duration of `body`, then restores the real ones.
struct Sandbox {
    let root: URL
    let keychain = MemoryKeychain()
    var gemini: URL { root.appendingPathComponent("gemini") }
    var config: URL { root.appendingPathComponent("config") }

    static func run(_ body: (Sandbox) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agyx-tests-\(UUID().uuidString)")
        let sb = Sandbox(root: root)
        try FileManager.default.createDirectory(at: sb.gemini, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sb.config, withIntermediateDirectories: true)
        Store.keychain = sb.keychain
        Store.geminiDirOverride = sb.gemini
        Store.configDirOverride = sb.config
        Store.freshTokenOverride = nil
        defer {
            Store.keychain = SystemKeychain()
            Store.geminiDirOverride = nil
            Store.configDirOverride = nil
            Store.freshTokenOverride = nil
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sb.gemini.path)
            try? FileManager.default.removeItem(at: root)
        }
        try await body(sb)
    }

    // MARK: fixtures

    static func token(_ tag: String, freshFor seconds: TimeInterval = 3600) -> OAuthToken {
        OAuthToken(accessToken: "at-\(tag)", tokenType: "Bearer", refreshToken: "rt-\(tag)",
                   expiry: Date().addingTimeInterval(seconds))
    }

    func putStandard(_ email: String) throws {
        let slot = AgySlot(token: Sandbox.token(email), authMethod: "consumer", idTokenEmail: email, writerID: "w-std")
        try keychain.set(service: Store.agyService, account: Store.agyAccount,
                         value: String(decoding: try JSONEncoder().encode(slot), as: UTF8.self))
    }

    func putUnified(_ email: String) throws {
        let slot = AgySlot(token: Sandbox.token(email), authMethod: "consumer", idTokenEmail: email,
                           writerID: "w-uni", unified: true, userTier: "free-tier")
        try keychain.set(service: Store.agyService, account: Store.agyUnifiedAccount,
                         value: String(decoding: try JSONEncoder().encode(slot), as: UTF8.self))
    }

    func touch(_ url: URL, _ content: String = "") throws {
        try Data(content.utf8).write(to: url)
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Full unified-session state as agy 1.5.30 leaves it.
    func putUnifiedSession(_ email: String) throws {
        try touch(Store.agyUnifiedFlagURL)
        try putUnified(email)
        try touch(Store.agyUnifiedFileURL, "{\"unified\":true}")
        try touch(Store.agyLegacyFileURL, "{}")
    }

    /// A saved agyx account with a token that needs no refresh.
    func saveAccount(_ email: String) throws {
        try Store.saveToken(Sandbox.token("saved-\(email)"), for: email)
        try Store.upsert(email: email, alias: nil)
    }

    var hasStandard: Bool { keychain.has(service: Store.agyService, account: Store.agyAccount) }
    var hasUnified: Bool { keychain.has(service: Store.agyService, account: Store.agyUnifiedAccount) }
}
