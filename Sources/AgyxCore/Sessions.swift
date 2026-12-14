import Darwin
import Foundation

/// What `agyx start` records about itself while it runs: ~/.config/agyx/run/<pid>.json.
///
/// Every field added after 0.1.1 is optional, so files written by an older agyx
/// still decode, and an older agyx ignores the new keys.
public struct RunInfo: Codable, Sendable, Equatable {
    /// The supervisor, `agyx start`.
    public var pid: Int32
    /// The agy process it runs now; 0 while it restarts agy (the old one has exited,
    /// the new one is not started yet).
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
    /// How the supervisor handles restart requests; nil from an agyx before 2.
    public var protocolVersion: Int?

    /// What this agyx's supervisor writes. 2: it shows the gap between two agy processes
    /// (child 0) and carries out a request only for the agy it names.
    public static let currentProtocolVersion = 2

    public init(pid: Int32, child: Int32, email: String?, cwd: String, hcTerminalId: String? = nil,
                startedAt: Date? = nil, conversation: String? = nil, protocolVersion: Int? = nil) {
        self.pid = pid
        self.child = child
        self.email = email
        self.cwd = cwd
        self.hcTerminalId = hcTerminalId
        self.startedAt = startedAt
        self.conversation = conversation
        self.protocolVersion = protocolVersion
    }

    enum CodingKeys: String, CodingKey {
        case pid, child, email, cwd, hcTerminalId, startedAt, conversation, protocolVersion
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        child = try c.decode(Int32.self, forKey: .child)
        email = try c.decodeIfPresent(String.self, forKey: .email)
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd) ?? ""
        hcTerminalId = try c.decodeIfPresent(String.self, forKey: .hcTerminalId).flatMap(nonEmpty)
        // Only shown by `agyx ps`: a value that does not parse is dropped, not a reason
        // to lose the record.
        startedAt = (try? c.decodeIfPresent(String.self, forKey: .startedAt))?.flatMap(RFC3339.parse)
        conversation = try c.decodeIfPresent(String.self, forKey: .conversation).flatMap(nonEmpty)
        // A value that does not parse counts as an older supervisor, not a lost record.
        protocolVersion = (try? c.decodeIfPresent(Int.self, forKey: .protocolVersion)) ?? nil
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
        try c.encodeIfPresent(protocolVersion, forKey: .protocolVersion)
    }

    /// Between two agy processes: the old one has exited, the new one is not started yet.
    public var isRestarting: Bool { child <= 0 }

    /// Whether `agyx restart --pid/--terminal` may ask this supervisor to restart agy.
    /// An older one keeps showing the agy it has stopped while it switches, and later
    /// carries out a request left for that agy on whichever agy runs then.
    public var supportsExternalRestart: Bool { (protocolVersion ?? 1) >= 2 }

    /// "terminal ID (pid PID)", or "pid PID" outside Herdr.
    public var label: String { Sessions.label(pid: pid, terminal: hcTerminalId) }
}

/// What `agyx restart` asks a supervisor to do: ~/.config/agyx/run/<pid>.restart.json.
///
/// `requestId` and `expectedChild` came after 0.1.1 and are optional, so requests
/// written by an older agyx still decode.
public struct RestartRequest: Codable, Sendable, Equatable {
    public var email: String
    public var conversation: String?
    /// Fixed wait before stopping agy; zero or less stops it right away. Nil: wait
    /// until agy finishes its reply.
    public var delay: Double?
    /// New for every request: tells a request already taken on from a later one.
    public var requestId: String?
    /// The agy process (RunInfo.child) the request is for; the supervisor drops it once
    /// that agy is gone. Nil (an older agyx): whichever agy runs.
    public var expectedChild: Int32?

    public init(email: String, conversation: String?, delay: Double?, requestId: String? = nil,
                expectedChild: Int32? = nil) {
        self.email = email
        self.conversation = conversation
        self.delay = delay
        self.requestId = requestId
        self.expectedChild = expectedChild
    }
}

/// A supervisor as `agyx restart` first found it: which process it is, and which agy
/// it ran. Checked again after every wait, so a session that restarted or ended
/// meanwhile, or a pid that now belongs to another process, is never acted on.
///
/// Only `Sessions.stamp` makes one, and only of a supervisor whose start time could be
/// read and that runs an agy: a session whose identity cannot be checked again is
/// never restarted.
public struct SessionStamp: Sendable, Equatable {
    public let pid: Int32
    /// When the supervisor process started.
    public let supervisorStarted: Date
    /// The agy process it ran (> 0).
    public let child: Int32
    /// When that agy process started; nil when that could not be read.
    public let childStarted: Date?
    public let hcTerminalId: String?

    fileprivate init(pid: Int32, supervisorStarted: Date, child: Int32, childStarted: Date?, hcTerminalId: String?) {
        self.pid = pid
        self.supervisorStarted = supervisorStarted
        self.child = child
        self.childStarted = childStarted
        self.hcTerminalId = hcTerminalId
    }

    /// "terminal ID (pid PID)", or "pid PID" outside Herdr.
    public var label: String { Sessions.label(pid: pid, terminal: hcTerminalId) }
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
    /// Whether `agyx restart --pid/--terminal` works for it; false for a session started
    /// by an older agyx, which has to be restarted once with this one first.
    public var externalRestartSupported: Bool

    public init(pid: Int32, child: Int32, email: String?, alias: String?, hcTerminalId: String?,
                conversationId: String?, cwd: String, startedAt: Date?, externalRestartSupported: Bool) {
        self.pid = pid
        self.child = child
        self.email = email
        self.alias = alias
        self.hcTerminalId = hcTerminalId
        self.conversationId = conversationId
        self.cwd = cwd
        self.startedAt = startedAt
        self.externalRestartSupported = externalRestartSupported
    }

    enum CodingKeys: String, CodingKey {
        case pid, child, email, alias, hcTerminalId, conversationId, cwd, startedAt, externalRestartSupported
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
        try c.encode(externalRestartSupported, forKey: .externalRestartSupported)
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
    /// Taken by everything that reads or writes a restart request (flock(2)).
    static var lockURL: URL { runDir.appendingPathComponent("restart.lock") }

    // MARK: records

    public static func write(_ info: RunInfo) throws {
        try FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        try JSONEncoder().encode(info).write(to: infoURL(info.pid), options: .atomic)
    }

    public static func readRequest(for pid: Int32) -> RestartRequest? {
        guard let data = try? Data(contentsOf: requestURL(pid)) else { return nil }
        return try? JSONDecoder().decode(RestartRequest.self, from: data)
    }

    // MARK: restart requests

    /// The run lock, held until `releaseRunLock`; nil when it cannot be taken.
    static func takeRunLock() -> Int32? {
        try? FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        let fd = open(lockURL.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else {
                close(fd)
                return nil
            }
        }
        return fd
    }

    static func releaseRunLock(_ fd: Int32?) {
        guard let fd else { return }
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// `body` under the run lock, so checking for a request and writing one, and the
    /// supervisor taking one on or dropping it, never interleave.
    static func withRunLock<T>(_ body: () throws -> T) throws -> T {
        guard let fd = takeRunLock() else { throw AgyxError.failed("could not lock \(lockURL.path)") }
        defer { releaseRunLock(fd) }
        return try body()
    }

    /// "terminal ID (pid PID)", or "pid PID" outside Herdr.
    static func label(pid: Int32, terminal: String?) -> String {
        terminal.map { "terminal \($0) (pid \(pid))" } ?? "pid \(pid)"
    }

    static func restarting(_ label: String) -> AgyxError {
        .failed("the session in \(label) is already restarting; wait until it has (see `agyx ps`)")
    }

    static func ended(_ label: String) -> AgyxError {
        .failed("the session in \(label) has ended")
    }

    static func reused(_ pid: Int32, _ label: String) -> AgyxError {
        .failed("pid \(pid) is no longer the session in \(label): it ended and its pid was reused")
    }

    /// Throws unless agy `child` still runs, and, when `started` is known, is still the
    /// process that started then (not a reused pid).
    static func requireRunning(child: Int32, started: Date?, in label: String) throws {
        guard processes.liveness(of: child) == .alive,
              started.map({ processes.startTime(of: child) == $0 }) ?? true else {
            throw AgyxError.failed("agy (pid \(child)) in the session in \(label) is no longer running; the session is restarting or has ended (see `agyx ps`)")
        }
    }

    /// Stamps a supervisor's record as `agyx restart` finds it. Throws when the
    /// supervisor's identity cannot be checked (its start time cannot be read, or it
    /// started after its record was last written: the pid was reused), while it is
    /// between two agy processes, and when the agy its record names no longer runs.
    public static func stamp(_ info: RunInfo) throws -> SessionStamp {
        let label = info.label
        guard let started = processes.startTime(of: info.pid) else {
            throw AgyxError.failed("cannot verify process identity for the agyx supervisor in \(label)")
        }
        guard let written = recordWritten(info.pid) else { throw ended(label) }
        guard !isNewer(started, than: written) else { throw reused(info.pid, label) }
        guard !info.isRestarting else { throw restarting(label) }
        try requireRunning(child: info.child, started: nil, in: label)
        return SessionStamp(pid: info.pid, supervisorStarted: started, child: info.child,
                            childStarted: processes.startTime(of: info.child), hcTerminalId: info.hcTerminalId)
    }

    /// The supervisor's record, when it still runs as the process `stamp` was taken of
    /// (same start time) and runs the same agy, which still runs; throws otherwise.
    public static func verify(_ stamp: SessionStamp) throws -> RunInfo {
        guard let info = liveInfo(pid: stamp.pid) else { throw ended(stamp.label) }
        guard processes.startTime(of: stamp.pid) == stamp.supervisorStarted else {
            throw reused(stamp.pid, stamp.label)
        }
        guard !info.isRestarting else { throw restarting(stamp.label) }
        guard info.child == stamp.child else {
            throw AgyxError.failed("agy in the session in \(stamp.label) restarted meanwhile (pid \(stamp.child), now \(info.child))")
        }
        try requireRunning(child: stamp.child, started: stamp.childStarted, in: stamp.label)
        return info
    }

    /// What supervisor `pid`'s request file holds for its agy `child`.
    enum Pending: Equatable {
        case none
        /// Unreadable, or for an agy that has exited: nothing is under way.
        case stale
        /// For `child`, or from an older agyx (for whichever agy runs).
        case underWay
    }

    static func pending(for pid: Int32, child: Int32) -> Pending {
        guard let data = try? Data(contentsOf: requestURL(pid)) else { return .none }
        guard let request = try? JSONDecoder().decode(RestartRequest.self, from: data) else { return .stale }
        return (request.expectedChild.map { $0 == child } ?? true) ? .underWay : .stale
    }

    /// `verify`, and refuses while a restart of the session's agy is already requested.
    public static func verifyIdle(_ stamp: SessionStamp) throws -> RunInfo {
        let info = try verify(stamp)
        guard pending(for: stamp.pid, child: info.child) != .underWay else { throw restarting(stamp.label) }
        return info
    }

    /// Asks the supervisor `stamp` was taken of to restart agy as `email` on
    /// `conversation`, and returns the request it was sent.
    ///
    /// Under the run lock: checks the supervisor is still that process and runs the same
    /// agy, refuses while a restart of that agy is already requested (a request is never
    /// replaced), writes a request for exactly that agy, then signals the supervisor. A
    /// request that could not be delivered is removed again, so it cannot fire later by
    /// surprise.
    @discardableResult
    public static func submit(email: String, conversation: String?, delay: Double?,
                              to stamp: SessionStamp) throws -> RestartRequest {
        try withRunLock {
            let info = try verify(stamp)
            let url = requestURL(stamp.pid)
            switch pending(for: stamp.pid, child: info.child) {
            case .none: break
            case .stale: try? FileManager.default.removeItem(at: url)
            case .underWay: throw restarting(stamp.label)
            }
            let request = RestartRequest(email: email, conversation: conversation, delay: delay,
                                         requestId: UUID().uuidString, expectedChild: info.child)
            try JSONEncoder().encode(request).write(to: url, options: .atomic)
            do {
                try processes.send(SIGUSR1, to: stamp.pid)
            } catch {
                try? FileManager.default.removeItem(at: url)
                throw AgyxError.failed("could not signal the agyx supervisor (pid \(stamp.pid)): \(error)")
            }
            return request
        }
    }

    // MARK: the supervisor's side

    /// The supervisor started agy: records it, and forgets any restart taken on before.
    public static func started(_ info: RunInfo, in coordinator: RestartCoordinator) {
        let lock = takeRunLock()
        defer { releaseRunLock(lock) }
        coordinator.started(info)
        try? write(info)
    }

    /// SIGUSR1: takes on the request in `supervisor`'s request file for the agy
    /// `coordinator` runs, when it is for that agy and none was taken on for it yet.
    ///
    /// A request that is not taken on goes (unreadable, for another agy, or between
    /// two agy processes). While one is taken on, the file shows it, so a later
    /// `submit` sees a restart under way; a different request found there (written by
    /// an older agyx, which does not check) is replaced by it again.
    public static func receive(for supervisor: Int32, into coordinator: RestartCoordinator,
                               now: Date = Date()) -> ClaimedRestart? {
        let lock = takeRunLock()
        defer { releaseRunLock(lock) }
        let url = requestURL(supervisor)
        guard let data = try? Data(contentsOf: url) else { return nil }
        guard let request = try? JSONDecoder().decode(RestartRequest.self, from: data) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        switch coordinator.offer(request, now: now) {
        case .claimed(let claim):
            return claim
        case .duplicate:
            return nil
        case .rejected(let keep):
            if let keep, let kept = try? JSONEncoder().encode(keep) {
                try? kept.write(to: url, options: .atomic)
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            return nil
        }
    }

    /// agy `child` exited. With a restart taken on for it, the record shows the session
    /// restarting (child 0) until the next agy starts; without one, the session ends
    /// and its record goes. The request file goes either way: only the restart taken on
    /// for `child` is ever acted on, never whatever else the file holds.
    public static func ended(child: Int32, of supervisor: Int32, in coordinator: RestartCoordinator)
        -> RestartCoordinator.Ending {
        let lock = takeRunLock()
        defer { releaseRunLock(lock) }
        let end = coordinator.ended(child)
        if let claim = end.claim {
            var info = claim.info
            info.child = 0
            try? write(info)
        } else {
            try? FileManager.default.removeItem(at: infoURL(supervisor))
        }
        try? FileManager.default.removeItem(at: requestURL(supervisor))
        return end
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
        /// The pid now belongs to a process that started after the record was last
        /// written: the supervisor ended and its pid was reused. Not listed, left alone.
        case reused(RunInfo)
        /// Unreadable or not signallable: not listed, but left alone.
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
            // can be reused. Listed when its start time cannot be read; `stamp` refuses
            // to restart it then.
            if let started = processes.startTime(of: pid), let written = recordWritten(pid),
               isNewer(started, than: written) {
                return .reused(info)
            }
            return .live(info)
        }
    }

    /// When supervisor `pid`'s record was last written.
    static func recordWritten(_ pid: Int32) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: infoURL(pid).path))?[.modificationDate] as? Date
    }

    /// A supervisor starts before it last writes its record; a process that started
    /// later (beyond the file system's one-second resolution) is someone else.
    static func isNewer(_ started: Date, than written: Date) -> Bool {
        started > written.addingTimeInterval(1)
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
            case .reused, .skipped: break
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
                           cwd: info.cwd, startedAt: info.startedAt,
                           externalRestartSupported: info.supportsExternalRestart)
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
