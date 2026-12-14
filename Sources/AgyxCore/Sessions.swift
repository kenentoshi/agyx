import Darwin
import Foundation

/// What `agyx start` records about itself while it runs: ~/.config/agyx/run/<pid>.json.
///
/// Every field added after 0.1.1 is optional, so files written by an older agyx
/// still decode, and an older agyx ignores the new keys.
public struct RunInfo: Codable, Sendable, Equatable {
    /// The supervisor, `agyx start`.
    public var pid: Int32
    /// The agy process it runs now.
    public var child: Int32
    /// The account agy was started as.
    public var email: String?
    public var cwd: String
    /// The Herdr terminal the session runs in (HC_TERMINAL_ID), when there is one.
    public var hcTerminalId: String?
    /// When the current agy process started.
    public var startedAt: Date?
    /// The conversation agy was started on: an explicit flag, or the one a restart resumed.
    public var conversation: String?

    public init(pid: Int32, child: Int32, email: String?, cwd: String, hcTerminalId: String? = nil,
                startedAt: Date? = nil, conversation: String? = nil) {
        self.pid = pid
        self.child = child
        self.email = email
        self.cwd = cwd
        self.hcTerminalId = hcTerminalId
        self.startedAt = startedAt
        self.conversation = conversation
    }

    enum CodingKeys: String, CodingKey {
        case pid, child, email, cwd, hcTerminalId, startedAt, conversation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        child = try c.decode(Int32.self, forKey: .child)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        hcTerminalId = try c.decodeIfPresent(String.self, forKey: .hcTerminalId).flatMap(nonEmpty)
        // Only a hint for finding agy's log: a value that does not parse is dropped,
        // not a reason to lose the record.
        startedAt = (try? c.decodeIfPresent(String.self, forKey: .startedAt))?.flatMap(RFC3339.parse)
        conversation = try c.decodeIfPresent(String.self, forKey: .conversation).flatMap(nonEmpty)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pid, forKey: .pid)
        try c.encode(child, forKey: .child)
        try c.encodeIfPresent(email, forKey: .email)
        try c.encode(cwd, forKey: .cwd)
        try c.encodeIfPresent(hcTerminalId, forKey: .hcTerminalId)
        try c.encodeIfPresent(startedAt.map(RFC3339.format), forKey: .startedAt)
        try c.encodeIfPresent(conversation, forKey: .conversation)
    }
}

/// What `agyx restart` asks a supervisor to do: ~/.config/agyx/run/<pid>.restart.json.
public struct RestartRequest: Codable, Sendable, Equatable {
    public var email: String
    public var conversation: String?
    /// Fixed wait before stopping agy; zero or less stops it right away. Nil: wait
    /// until agy finishes its reply.
    public var delay: Double?

    public init(email: String, conversation: String?, delay: Double?) {
        self.email = email
        self.conversation = conversation
        self.delay = delay
    }
}

/// A running `agyx start` session, as `agyx ps` shows it.
public struct Session: Encodable, Sendable, Equatable {
    public var pid: Int32
    public var child: Int32
    public var email: String?
    public var alias: String?
    public var hcTerminalId: String?
    public var conversationId: String?
    public var cwd: String
    public var startedAt: Date?

    public init(pid: Int32, child: Int32, email: String?, alias: String?, hcTerminalId: String?,
                conversationId: String?, cwd: String, startedAt: Date?) {
        self.pid = pid
        self.child = child
        self.email = email
        self.alias = alias
        self.hcTerminalId = hcTerminalId
        self.conversationId = conversationId
        self.cwd = cwd
        self.startedAt = startedAt
    }

    enum CodingKeys: String, CodingKey {
        case pid, child, email, alias, hcTerminalId, conversationId, cwd, startedAt
    }

    /// Every key is always present (null when unknown), so callers need no guessing.
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(pid, forKey: .pid)
        try c.encode(child, forKey: .child)
        try c.encode(email, forKey: .email)
        try c.encode(alias, forKey: .alias)
        try c.encode(hcTerminalId, forKey: .hcTerminalId)
        try c.encode(conversationId, forKey: .conversationId)
        try c.encode(cwd, forKey: .cwd)
        try c.encode(startedAt.map(RFC3339.format), forKey: .startedAt)
    }
}

/// Which `agyx start` session a command from outside it is about.
public enum SessionTarget: Sendable, Equatable {
    /// The supervisor with this pid.
    case pid(Int32)
    /// The one supervisor running in this Herdr terminal.
    case terminal(String)
    /// Both given: they must name the same supervisor.
    case pidAndTerminal(pid: Int32, terminal: String)
}

/// The `agyx start` sessions running on this Mac.
public enum Sessions {
    /// Set for agy (and so for the commands its agent runs) to the supervisor's pid.
    public static let supervisorEnvKey = "AGYX_SUPERVISOR"
    /// Herdr's address for the terminal a process runs in.
    public static let terminalEnvKey = "HC_TERMINAL_ID"

    /// The real processes; tests replace it.
    nonisolated(unsafe) public internal(set) static var processes: any ProcessProbe = SystemProcesses()

    public static var runDir: URL { Store.configDir.appendingPathComponent("run") }
    /// Where agy writes its logs, cli-YYYYMMDD_HHMMSS.log.
    public static var logDir: URL { Store.agyGeminiDir.appendingPathComponent("antigravity-cli/log") }
    public static func infoURL(_ pid: Int32) -> URL { runDir.appendingPathComponent("\(pid).json") }
    public static func requestURL(_ pid: Int32) -> URL { runDir.appendingPathComponent("\(pid).restart.json") }

    // MARK: records

    public static func write(_ info: RunInfo) throws {
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(info).write(to: infoURL(info.pid), options: .atomic)
    }

    public static func readRequest(for pid: Int32) -> RestartRequest? {
        guard let data = try? Data(contentsOf: requestURL(pid)) else { return nil }
        return try? JSONDecoder().decode(RestartRequest.self, from: data)
    }

    /// Writes the request, then signals the supervisor to act on it. A request that
    /// could not be delivered is removed again, so it cannot fire later by surprise.
    public static func submit(_ request: RestartRequest, to pid: Int32) throws {
        try JSONEncoder().encode(request).write(to: requestURL(pid), options: .atomic)
        do {
            try processes.send(SIGUSR1, to: pid)
        } catch {
            try? FileManager.default.removeItem(at: requestURL(pid))
            throw AgyxError.failed("could not signal the agyx supervisor (pid \(pid)): \(error)")
        }
    }

    /// The pid a run directory entry is named after: "<pid>.json" only.
    static func recordPID(_ name: String) -> Int32? {
        guard name.hasSuffix(".json") else { return nil }
        let stem = name.dropLast(5)
        guard !stem.isEmpty, stem.allSatisfy(\.isASCII), stem.allSatisfy(\.isNumber),
              let pid = Int32(stem), pid > 0 else { return nil }
        return pid
    }

    enum RecordState: Equatable {
        case live(RunInfo)
        /// The supervisor is gone (ESRCH): its files can go.
        case gone
        /// Unreadable, not signallable, or the pid now belongs to a newer process:
        /// not listed, but left alone.
        case skipped
    }

    static func state(ofRecord pid: Int32) -> RecordState {
        let url = infoURL(pid)
        guard let data = try? Data(contentsOf: url),
              let info = try? JSONDecoder().decode(RunInfo.self, from: data), info.pid == pid else { return .skipped }
        switch processes.liveness(of: pid) {
        case .gone:
            return .gone
        case .unreachable:
            return .skipped
        case .alive:
            // A supervisor killed with its terminal leaves its file behind, and its pid
            // can be reused. The supervisor started before it last wrote the file; a
            // process that started later is someone else.
            if let started = processes.startTime(of: pid),
               let written = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
               started > written.addingTimeInterval(1) {
                return .skipped
            }
            return .live(info)
        }
    }

    static func removeRecord(_ pid: Int32) {
        try? FileManager.default.removeItem(at: infoURL(pid))
        try? FileManager.default.removeItem(at: requestURL(pid))
    }

    /// The record of a running supervisor, if `pid` is one.
    public static func liveInfo(pid: Int32) -> RunInfo? {
        if case .live(let info) = state(ofRecord: pid) { return info }
        return nil
    }

    /// Every running supervisor, by pid. Removes the files of supervisors that are
    /// confirmed gone (and only those).
    public static func live() -> [RunInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: runDir.path)) ?? []
        var out: [RunInfo] = []
        for pid in names.compactMap(recordPID).sorted() {
            switch state(ofRecord: pid) {
            case .live(let info): out.append(info)
            case .gone: removeRecord(pid)
            case .skipped: break
            }
        }
        return out
    }

    /// Running sessions with their account alias and current conversation.
    public static func list() -> [Session] {
        let accounts = (try? Store.accounts()) ?? []
        return live().map { info in
            let alias = info.email.flatMap { e in
                accounts.first { $0.email.caseInsensitiveCompare(e) == .orderedSame }?.alias
            }
            return Session(pid: info.pid, child: info.child, email: info.email, alias: alias,
                           hcTerminalId: info.hcTerminalId, conversationId: ConversationResolver.resolve(info),
                           cwd: info.cwd, startedAt: info.startedAt)
        }
    }

    /// The running supervisor `target` names; throws when there is none, or when a
    /// terminal matches more than one.
    public static func locate(_ target: SessionTarget) throws -> RunInfo {
        switch target {
        case .pid(let pid):
            guard let info = liveInfo(pid: pid) else {
                throw AgyxError.notFound("no session started by `agyx start` runs as pid \(pid) (see `agyx ps`)")
            }
            return info
        case .terminal(let terminal):
            let hits = live().filter { $0.hcTerminalId == terminal }
            guard let first = hits.first else {
                throw AgyxError.notFound("terminal \(terminal) has no agy started by `agyx start` (see `agyx ps`)")
            }
            guard hits.count == 1 else {
                let pids = hits.map { String($0.pid) }.joined(separator: ", ")
                throw AgyxError.failed("terminal \(terminal) has more than one agyx session (pids \(pids)); pick one with --pid")
            }
            return first
        case .pidAndTerminal(let pid, let terminal):
            let info = try locate(.pid(pid))
            guard info.hcTerminalId == terminal else {
                let actual = info.hcTerminalId.map { "terminal \($0)" } ?? "no Herdr terminal"
                throw AgyxError.failed("--pid \(pid) and --terminal \(terminal) name different sessions (pid \(pid) runs in \(actual))")
            }
            return info
        }
    }

    // MARK: agy arguments

    static let valueFlags: Set<String> = ["-r", "--conversation", "--resume", "-i", "--prompt-interactive", "--project"]
    static let bareFlags: Set<String> = ["-c", "--continue", "--new-project"]
    static let conversationFlags = ["--conversation", "--resume", "-r"]

    /// Without the flags that would make a restarted agy open a different
    /// conversation or replay an initial prompt.
    public static func stripSessionFlags(_ args: [String]) -> [String] {
        var out: [String] = []
        var skip = false
        for a in args {
            if skip { skip = false; continue }
            if bareFlags.contains(a) { continue }
            if valueFlags.contains(a) { skip = true; continue }
            if valueFlags.contains(where: { a.hasPrefix($0 + "=") }) { continue }
            out.append(a)
        }
        return out
    }

    /// agy's arguments for a restart onto `conversation` (a new one when nil).
    public static func restartArguments(_ args: [String], conversation: String?) -> [String] {
        var out = stripSessionFlags(args)
        if let conversation { out.append("--conversation=\(conversation)") }
        return out
    }

    /// The conversation agy's arguments open (`--conversation`, `--resume` or `-r`,
    /// with `=` or as the next argument); the last one wins, and only a conversation
    /// id counts.
    public static func conversationArgument(_ args: [String]) -> String? {
        var found: String?
        var i = 0
        while i < args.count {
            let a = args[i]
            if conversationFlags.contains(a) {
                if i + 1 < args.count, ConversationResolver.isConversationID(args[i + 1]) {
                    found = args[i + 1]
                    i += 1
                }
            } else if let flag = conversationFlags.first(where: { a.hasPrefix($0 + "=") }) {
                let value = String(a.dropFirst(flag.count + 1))
                if ConversationResolver.isConversationID(value) { found = value }
            }
            i += 1
        }
        return found
    }
}

func nonEmpty(_ s: String) -> String? { s.isEmpty ? nil : s }
