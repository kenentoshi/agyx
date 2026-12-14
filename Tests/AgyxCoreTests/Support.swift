import Foundation
@testable import AgyxCore

/// In-memory stand-in for the macOS keychain, with creation/modification stamps
/// that behave like `security`'s cdat/mdat, a log of attempted writes and deletes,
/// and fault injection.
final class MemoryKeychain: SecretStore, @unchecked Sendable {
    struct Key: Hashable { var service: String; var account: String }
    struct Item { var value: String; var created: Int; var modified: Int }
    /// Operations a fault can be injected into.
    enum Op: Hashable { case get, set, delete, stamps }

    private let lock = NSLock()
    private var items: [Key: Item] = [:]
    private var clock = 0
    private var faults: [Op: Set<Key>] = [:]
    private var afterGet: [Key: @Sendable () -> Void] = [:]
    private(set) var mutations = 0
    /// Every set/delete attempted, failed ones included ("set s/a", "delete s/a").
    private var _attempts: [String] = []
    var attempts: [String] { lock.withLock { _attempts } }

    /// From now on `op` on service/account fails like a keychain error (`get`/`set`/
    /// `delete` throw `AgyxError.failed`; `stamps` returns nil, as `security` failing does).
    func inject(_ op: Op, service: String, account: String) {
        lock.withLock { _ = faults[op, default: []].insert(Key(service: service, account: account)) }
    }

    func clearFaults() {
        lock.withLock { faults = [:] }
    }

    /// Runs `body` once, right after the next successful `get` of service/account has
    /// read the item (outside the lock, so `body` may use this keychain): something
    /// else writing between that read and whatever the caller reads next.
    func afterNextGet(service: String, account: String, _ body: @escaping @Sendable () -> Void) {
        lock.withLock { afterGet[Key(service: service, account: account)] = body }
    }

    private func faulty(_ op: Op, _ k: Key) -> Bool { faults[op]?.contains(k) ?? false }

    func get(service: String, account: String) throws -> String {
        let k = Key(service: service, account: account)
        let (value, hook): (String, (@Sendable () -> Void)?) = try lock.withLock {
            if faulty(.get, k) { throw AgyxError.failed("injected: keychain read of \(service)/\(account) failed") }
            guard let i = items[k] else {
                throw AgyxError.notFound("keychain item \(service)/\(account) not found")
            }
            return (i.value, afterGet.removeValue(forKey: k))
        }
        hook?()
        return value
    }

    func set(service: String, account: String, value: String) throws {
        try lock.withLock {
            let k = Key(service: service, account: account)
            _attempts.append("set \(service)/\(account)")
            if faulty(.set, k) { throw AgyxError.failed("injected: keychain write of \(service)/\(account) failed") }
            clock += 1
            mutations += 1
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
        try lock.withLock {
            let k = Key(service: service, account: account)
            _attempts.append("delete \(service)/\(account)")
            if faulty(.delete, k) { throw AgyxError.failed("injected: keychain delete of \(service)/\(account) failed") }
            if items.removeValue(forKey: k) != nil { mutations += 1 }
        }
    }

    func stamps(service: String, account: String) -> Keychain.Stamps? {
        lock.withLock {
            let k = Key(service: service, account: account)
            if faulty(.stamps, k) { return nil }
            return items[k].map {
                Keychain.Stamps(created: "cdat \($0.created)", modified: "mdat \($0.modified)")
            }
        }
    }

    func has(service: String, account: String) -> Bool {
        lock.withLock { items[Key(service: service, account: account)] != nil }
    }

    /// The stored value, bypassing injected faults.
    func raw(service: String, account: String) -> String? {
        lock.withLock { items[Key(service: service, account: account)]?.value }
    }
}

/// Points Store at a temporary ~/.gemini and ~/.config/agyx and an in-memory
/// keychain for the duration of `body`, then restores the real ones.
struct Sandbox: Sendable {
    let root: URL
    let keychain = MemoryKeychain()
    /// Stands in for every other process: nothing real is looked at or signalled.
    let processes = FakeProcesses()
    var gemini: URL { root.appendingPathComponent("gemini") }
    var config: URL { root.appendingPathComponent("config") }

    /// `body` runs on the caller's actor (main-actor tests included). Sandboxes never
    /// overlap, whatever suite they come from, as Store's injection points are
    /// process-wide.
    static func run(isolation: isolated (any Actor)? = #isolation,
                    _ body: (Sandbox) async throws -> Void) async throws {
        await SandboxLock.shared.acquire()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("agyx-tests-\(UUID().uuidString)")
        let sb = Sandbox(root: root)
        Store.keychain = sb.keychain
        Store.geminiDirOverride = sb.gemini
        Store.configDirOverride = sb.config
        Store.freshTokenOverride = nil
        Sessions.processes = sb.processes
        let result: Result<Void, any Error>
        do {
            try FileManager.default.createDirectory(at: sb.gemini, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: sb.config, withIntermediateDirectories: true)
            try await body(sb)
            result = .success(())
        } catch {
            result = .failure(error)
        }
        Store.keychain = SystemKeychain()
        Store.geminiDirOverride = nil
        Store.configDirOverride = nil
        Store.freshTokenOverride = nil
        Sessions.processes = SystemProcesses()
        sb.removeRoot()
        await SandboxLock.shared.release()
        try result.get()
    }

    /// Removes the sandbox, first making read-only directories writable again.
    private func removeRoot() {
        let fm = FileManager.default
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        if let walk = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) {
            for case let url as URL in walk where (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            }
        }
        try? fm.removeItem(at: root)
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

    /// Makes `url` impossible to remove: a directory holding a file, with no write
    /// permission. Undo with `unlock(_:)` (Sandbox.run cleans up only ~/.gemini itself).
    func makeUndeletable(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try touch(url.appendingPathComponent("held"))
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: url.path)
    }

    func unlock(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    /// Everything that can tell agy's state apart, to check nothing changed.
    struct Snapshot: Equatable {
        var marker: Bool
        var unifiedFile: Bool
        var legacyFile: Bool
        var standard: String?
        var unified: String?
        var pin: String?
    }

    func snapshot() -> Snapshot {
        Snapshot(marker: exists(Store.agyUnifiedFlagURL),
                 unifiedFile: exists(Store.agyUnifiedFileURL),
                 legacyFile: exists(Store.agyLegacyFileURL),
                 standard: keychain.raw(service: Store.agyService, account: Store.agyAccount),
                 unified: keychain.raw(service: Store.agyService, account: Store.agyUnifiedAccount),
                 pin: Store.pinned())
    }
}

/// One sandbox at a time across the whole test process.
actor SandboxLock {
    static let shared = SandboxLock()
    private var held = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard held else {
            held = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            held = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

/// Made-up processes: who is alive, when they started, the files they hold open, and
/// a log of the signals sent. A pid nobody set up is gone; its files cannot be read.
final class FakeProcesses: ProcessProbe, @unchecked Sendable {
    struct Sent: Equatable { var signal: Int32; var pid: Int32 }

    private let lock = NSLock()
    private var states: [Int32: Liveness] = [:]
    private var starts: [Int32: Date] = [:]
    private var files: [Int32: [OpenFile]] = [:]
    private var refuse = false
    private var _sent: [Sent] = []
    var sent: [Sent] { lock.withLock { _sent } }

    func set(_ pid: Int32, _ state: Liveness, started: Date? = nil) {
        lock.withLock {
            states[pid] = state
            starts[pid] = started
        }
    }

    func setOpenFiles(_ pid: Int32, _ open: [OpenFile]?) {
        lock.withLock { files[pid] = open }
    }

    /// From now on every signal fails, like kill(2) returning EPERM.
    func refuseSignals() {
        lock.withLock { refuse = true }
    }

    func liveness(of pid: Int32) -> Liveness { lock.withLock { states[pid] ?? .gone } }
    func startTime(of pid: Int32) -> Date? { lock.withLock { starts[pid] } }
    func openFiles(of pid: Int32) -> [OpenFile]? { lock.withLock { files[pid] } }

    func send(_ signal: Int32, to pid: Int32) throws {
        try lock.withLock {
            _sent.append(Sent(signal: signal, pid: pid))
            if refuse || states[pid] != .alive { throw AgyxError.failed("injected: kill(\(pid), \(signal)) failed") }
        }
    }
}

/// Counts calls to a test's `freshTokenOverride`.
final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var count: Int { lock.withLock { n } }
    func hit() { lock.withLock { n += 1 } }
}
