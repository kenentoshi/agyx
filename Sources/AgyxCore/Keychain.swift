import Foundation

public enum AgyxError: Error, CustomStringConvertible, LocalizedError {
    case notFound(String)
    case failed(String)

    public var description: String {
        switch self {
        case .notFound(let s), .failed(let s): return s
        }
    }
    public var errorDescription: String? { description }
}

/// Where Store keeps secrets. The system keychain in the app and CLI; tests swap in
/// an in-memory store so they never touch the real keychain.
public protocol SecretStore: Sendable {
    /// Throws `AgyxError.notFound` when the item does not exist.
    func get(service: String, account: String) throws -> String
    func set(service: String, account: String, value: String) throws
    /// A missing item is not an error.
    func delete(service: String, account: String) throws
    func stamps(service: String, account: String) -> Keychain.Stamps?
}

/// The macOS login keychain, through `security`.
public struct SystemKeychain: SecretStore {
    public init() {}
    public func get(service: String, account: String) throws -> String { try Keychain.get(service: service, account: account) }
    public func set(service: String, account: String, value: String) throws { try Keychain.set(service: service, account: account, value: value) }
    public func delete(service: String, account: String) throws { try Keychain.delete(service: service, account: account) }
    public func stamps(service: String, account: String) -> Keychain.Stamps? { Keychain.stamps(service: service, account: account) }
}

/// Keychain access through /usr/bin/security, the same way agy (go-keyring) does it.
/// Items created this way trust the `security` tool, so neither agy nor this app
/// ever triggers a keychain permission prompt, whatever the app's signature.
public enum Keychain {
    static let tool = "/usr/bin/security"
    static let base64Prefix = "go-keyring-base64:"
    static let hexPrefix = "go-keyring-encoded:"

    struct Output {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    static func run(_ args: [String], stdin: String? = nil) throws -> Output {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        let inPipe = Pipe()
        p.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
        try p.run()
        if let stdin {
            inPipe.fileHandleForWriting.write(Data(stdin.utf8))
            try? inPipe.fileHandleForWriting.close()
        }
        let o = out.fileHandleForReading.readDataToEndOfFile()
        let e = err.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Output(status: p.terminationStatus, stdout: o, stderr: e)
    }

    /// Returns the stored value, decoding go-keyring's encodings.
    public static func get(service: String, account: String) throws -> String {
        let r = try run(["find-generic-password", "-s", service, "-a", account, "-w"])
        guard r.status == 0 else {
            if r.status == 44 { throw AgyxError.notFound("keychain item \(service)/\(account) not found") }
            throw AgyxError.failed("security: \(String(decoding: r.stderr, as: UTF8.self))")
        }
        let raw = String(decoding: r.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.hasPrefix(base64Prefix) {
            guard let d = Data(base64Encoded: String(raw.dropFirst(base64Prefix.count))) else {
                throw AgyxError.failed("bad base64 in \(service)/\(account)")
            }
            return String(decoding: d, as: UTF8.self)
        }
        if raw.hasPrefix(hexPrefix) {
            let hex = Array(raw.dropFirst(hexPrefix.count).utf8)
            var bytes = [UInt8]()
            var i = 0
            while i + 1 < hex.count {
                guard let b = UInt8(String(decoding: hex[i...i + 1], as: UTF8.self), radix: 16) else { break }
                bytes.append(b)
                i += 2
            }
            return String(decoding: bytes, as: UTF8.self)
        }
        return raw
    }

    /// Stores a value in go-keyring's base64 form, passing it on stdin so it never
    /// shows up in a process listing.
    public static func set(service: String, account: String, value: String) throws {
        for s in [service, account] where s.contains("'") || s.contains("\n") {
            throw AgyxError.failed("unsupported character in keychain name \(s)")
        }
        let enc = base64Prefix + Data(value.utf8).base64EncodedString()
        let cmd = "add-generic-password -U -s '\(service)' -a '\(account)' -w '\(enc)'\n"
        let r = try run(["-i"], stdin: cmd)
        let errText = String(decoding: r.stderr, as: UTF8.self)
        if r.status != 0 || !errText.isEmpty {
            throw AgyxError.failed("security: \(errText.isEmpty ? "exit \(r.status)" : errText)")
        }
    }

    public static func delete(service: String, account: String) throws {
        let r = try run(["delete-generic-password", "-s", service, "-a", account])
        if r.status != 0 && r.status != 44 {
            throw AgyxError.failed("security: \(String(decoding: r.stderr, as: UTF8.self))")
        }
    }

    public struct Stamps: Equatable, Sendable {
        /// Creation time: changes when the item is deleted and made again (a new sign-in).
        public var created: String?
        /// Modification time: changes on every write (token refreshes included).
        public var modified: String?

        public init(created: String? = nil, modified: String? = nil) {
            self.created = created
            self.modified = modified
        }
    }

    /// The item's creation and modification times, read without touching the secret.
    public static func stamps(service: String, account: String) -> Stamps? {
        guard let r = try? run(["find-generic-password", "-s", service, "-a", account]), r.status == 0 else { return nil }
        var s = Stamps()
        for line in String(decoding: r.stdout, as: UTF8.self).split(separator: "\n") {
            if line.contains("\"cdat\"") { s.created = String(line) }
            if line.contains("\"mdat\"") { s.modified = String(line) }
        }
        return s
    }
}
