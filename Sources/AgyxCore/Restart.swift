import Foundation

/// `agyx restart`: switch the account of an `agyx start` session and have its
/// supervisor restart agy on the same conversation, from inside the session (the
/// agent's command) or from outside it (`--pid`, `--terminal`).
public enum Restart {
    /// When the supervisor stops agy.
    public enum Timing: Sendable, Equatable {
        /// Once agy has finished its current reply (the agent's own restart command).
        case afterReply
        /// After a fixed number of seconds; zero is right away.
        case after(seconds: Double)

        public static let now = Timing.after(seconds: 0)

        /// `RestartRequest.delay`.
        public var delay: Double? {
            switch self {
            case .afterReply: return nil
            case .after(let s): return s
            }
        }
    }

    public struct Options: Sendable, Equatable {
        public var selector: String
        /// Nil: the session this command runs in.
        public var target: SessionTarget?
        public var timing: Timing
        public var force: Bool
        public var json: Bool

        public init(selector: String, target: SessionTarget? = nil, timing: Timing = .afterReply,
                    force: Bool = false, json: Bool = false) {
            self.selector = selector
            self.target = target
            self.timing = timing
            self.force = force
            self.json = json
        }

        public static let usage = "usage: agyx restart ACCOUNT [--delay SECONDS | --now] [--force] [--pid PID] [--terminal ID] [--json]"

        /// The longest `--delay`: a day.
        public static let maxDelay: Double = 86_400

        /// Parses `agyx restart`'s arguments.
        public static func parse(_ args: [String]) throws -> Options {
            var selectors: [String] = []
            var delay: Double?
            var now = false, force = false, json = false
            var pid: Int32?
            var terminal: String?
            var i = 0
            func value(_ flag: String) throws -> String {
                guard i + 1 < args.count else { throw AgyxError.failed("\(flag) needs a value") }
                i += 1
                return args[i]
            }
            func once<T>(_ flag: String, _ current: T?) throws {
                if current != nil { throw AgyxError.failed("\(flag) given more than once") }
            }
            while i < args.count {
                let a = args[i]
                switch a {
                case "--delay":
                    try once(a, delay)
                    let v = try value(a)
                    guard let d = Double(v), d.isFinite, d >= 0, d <= maxDelay, Int(exactly: d.rounded()) != nil else {
                        throw AgyxError.failed("--delay needs a number of seconds from 0 to \(Int(maxDelay)), not \"\(v)\"")
                    }
                    delay = d
                case "--now": now = true
                case "--force": force = true
                case "--json": json = true
                case "--pid":
                    try once(a, pid)
                    let v = try value(a)
                    guard let p = Int32(v), p > 0 else { throw AgyxError.failed("--pid needs a process id, not \"\(v)\"") }
                    pid = p
                case "--terminal":
                    try once(a, terminal)
                    let v = try value(a)
                    guard !v.isEmpty else { throw AgyxError.failed("--terminal needs a Herdr terminal id") }
                    terminal = v
                default:
                    if a.hasPrefix("-") { throw AgyxError.failed("unknown flag \(a)\n\(usage)") }
                    selectors.append(a)
                }
                i += 1
            }
            if now, delay != nil { throw AgyxError.failed("--now and --delay cannot be used together") }
            guard selectors.count == 1 else { throw AgyxError.failed(usage) }
            let target: SessionTarget? = switch (pid, terminal) {
            case (nil, nil): nil
            case (let p?, nil): .pid(p)
            case (nil, let t?): .terminal(t)
            case (let p?, let t?): .pidAndTerminal(pid: p, terminal: t)
            }
            let timing: Timing = now ? .now : delay.map { .after(seconds: $0) } ?? .afterReply
            return Options(selector: selectors[0], target: target, timing: timing, force: force, json: json)
        }
    }

    public struct Outcome: Encodable, Sendable, Equatable {
        public enum Status: String, Encodable, Sendable {
            /// The account is switched and the supervisor asked to restart agy.
            case requested
            /// The session already runs as the account: nothing changed.
            case alreadyRunning
            /// Run from an agy not started by `agyx start`: only the account for new
            /// sessions was switched.
            case switchedOnly
        }

        public var status: Status
        public var email: String
        public var alias: String?
        /// The supervisor's pid.
        public var pid: Int32?
        public var hcTerminalId: String?
        /// The conversation agy restarts on.
        public var conversationId: String?
        public var timing: Timing
        public var warning: String?

        public var restarted: Bool { status == .requested }

        enum CodingKeys: String, CodingKey {
            case status, email, alias, pid, hcTerminalId, conversationId, restarted, warning
        }

        /// Every key is always present (null when unknown).
        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: CodingKeys.self)
            try c.encode(status, forKey: .status)
            try c.encode(email, forKey: .email)
            try c.encode(alias, forKey: .alias)
            try c.encode(pid, forKey: .pid)
            try c.encode(hcTerminalId, forKey: .hcTerminalId)
            try c.encode(conversationId, forKey: .conversationId)
            try c.encode(restarted, forKey: .restarted)
            try c.encode(warning, forKey: .warning)
        }
    }

    /// Switches the account and asks the session's supervisor to restart agy.
    ///
    /// With a target, the conversation is the one the target's agy is on (from its
    /// log); the caller's own ANTIGRAVITY_CONVERSATION_ID belongs to another session
    /// and is never read. Without one, `environment` names this session's supervisor
    /// and conversation. Unless `force`, a session that already runs as the account is
    /// left alone: no switch, no request, no signal.
    ///
    /// A target must run a supervisor of this agyx (`RunInfo.supportsExternalRestart`),
    /// and every session a supervisor whose identity can be checked (its start time
    /// can be read) and a running agy; otherwise nothing is done at all.
    ///
    /// The session is stamped as it is found and checked again after each wait: a
    /// session that restarted agy, ended, whose agy is no longer running, or whose pid
    /// now belongs to another process is never switched for (before the switch) or
    /// signalled (after it). Once the switch took effect, a failure to restart the
    /// session says so, with the switch's own warning, instead of hiding it.
    public static func perform(_ o: Options, environment: [String: String],
                               usage: @Sendable ([String]) async -> [UsageResult] = { await API.usage(for: $0) }) async throws -> Outcome {
        let accounts = try Store.accounts()
        let info: RunInfo?
        let conversation: String?
        let current: String?
        if let target = o.target {
            let found = try Sessions.locate(target)
            guard found.supportsExternalRestart else {
                throw AgyxError.failed("the session in \(found.label) uses an older agyx supervisor; restart it once with the updated `agyx start` to enable external restarts; nothing was switched or restarted")
            }
            info = found
            conversation = ConversationResolver.resolve(found)
            current = found.email
        } else {
            let own = try ownSession(environment)
            info = own.info
            conversation = own.conversation
            current = own.current
        }
        let stamp: SessionStamp?
        do {
            stamp = try info.map(Sessions.stamp)
        } catch {
            throw AgyxError.failed("\(error); nothing was switched or restarted")
        }
        let account = try await choose(o.selector, from: accounts, current: current, force: o.force, usage: usage)
        var outcome = Outcome(status: .switchedOnly, email: account.email, alias: account.alias, pid: info?.pid,
                              hcTerminalId: info?.hcTerminalId, conversationId: conversation, timing: o.timing, warning: nil)
        guard let info, let stamp else {
            outcome.warning = try await Store.switchTo(email: account.email).warning
            return outcome
        }
        do {
            _ = try Sessions.verifyIdle(stamp)
        } catch {
            throw AgyxError.failed("\(error); nothing was switched or restarted")
        }
        if !o.force, let running = info.email, running.caseInsensitiveCompare(account.email) == .orderedSame {
            outcome.status = .alreadyRunning
            return outcome
        }
        // Switch now as well, so the account is in place even if the restart is interrupted.
        let switched = try await Store.switchTo(email: account.email)
        outcome.warning = switched.warning
        do {
            try Sessions.submit(email: account.email, conversation: conversation, delay: o.timing.delay, to: stamp)
        } catch {
            var msg = "agy is switched to \(account.email) for new sessions, but the session in \(stamp.label) was not restarted: \(error)"
            if let w = switched.warning { msg += "\n\(w)" }
            throw AgyxError.failed(msg)
        }
        outcome.status = .requested
        return outcome
    }

    /// The session this command runs in, from agy's environment: its supervisor's
    /// record (nil outside `agyx start` or once that supervisor is gone), its
    /// conversation, and the account it runs as (agy's slot when no record names one).
    /// Throws, before anything is done, when the supervisor's pid was reused.
    static func ownSession(_ environment: [String: String]) throws -> (info: RunInfo?, conversation: String?, current: String?) {
        var info: RunInfo?
        if let pid = environment[Sessions.supervisorEnvKey].flatMap({ Int32($0) }) {
            switch Sessions.state(ofRecord: pid) {
            case .live(let found): info = found
            case .reused(let stale): throw AgyxError.failed("\(Sessions.reused(pid, stale.label)); nothing was switched or restarted")
            case .gone, .skipped: break
            }
        }
        let conversation = environment["ANTIGRAVITY_CONVERSATION_ID"].flatMap(nonEmpty)
        return (info, conversation, info?.email ?? Store.slotEmail())
    }

    /// An account with its number in `agyx ls`.
    public struct NumberedAccount: Sendable, Equatable {
        public var number: Int
        public var account: Account
    }

    /// The accounts a session running as `current` could switch to.
    static func otherAccounts(_ accounts: [Account], current: String?) -> [NumberedAccount] {
        accounts.enumerated()
            .filter { _, a in current.map { a.email.caseInsensitiveCompare($0) != .orderedSame } ?? true }
            .map { NumberedAccount(number: $0.offset + 1, account: $0.element) }
    }

    /// `next`/`other` with more than one account to switch to.
    public struct Ambiguity: Sendable, Equatable {
        /// The account the session runs as.
        public var current: String?
        public var others: [NumberedAccount]
    }

    /// From inside a session (no target) and without --json: when the selector means
    /// "the other account" and the session (by the account it runs as) could switch to
    /// more than one, those accounts, for the agent to ask the user which. Nil
    /// otherwise, including for an account whose alias or email is `next` or `other`
    /// (the selector names it, as with --json).
    public static func ambiguousOther(_ o: Options, environment: [String: String]) throws -> Ambiguity? {
        guard o.target == nil, !o.json else { return nil }
        let accounts = try Store.accounts()
        guard AccountChoice.parse(o.selector, accounts: accounts) == .other else { return nil }
        let current = try ownSession(environment).current
        let others = otherAccounts(accounts, current: current)
        return others.count > 1 ? Ambiguity(current: current, others: others) : nil
    }

    /// The account `selector` names for a session running as `current`. `best` checks
    /// the quota of every account; `next`/`other` is the session's one other account,
    /// and an error with more than one (the CLI lists them for the agent first).
    static func choose(_ selector: String, from accounts: [Account], current: String?, force: Bool,
                       usage: @Sendable ([String]) async -> [UsageResult]) async throws -> Account {
        guard !accounts.isEmpty else { throw AgyxError.notFound("no accounts yet; run `agyx add` or `agyx import`") }
        switch AccountChoice.parse(selector, accounts: accounts) {
        case .best:
            let results = await usage(accounts.map(\.email))
            return try BestAccount.pick(accounts: accounts, usage: results, excluding: force ? nil : current)
        case .other:
            let others = otherAccounts(accounts, current: current)
            guard others.count == 1 else {
                if others.isEmpty { throw AgyxError.failed("there is no other account to switch this session to") }
                throw AgyxError.failed("this session could switch to any of \(others.count) other accounts; name one (see `agyx ls`) or use `best`")
            }
            return others[0].account
        case .named:
            return accounts[try Store.find(selector, in: accounts)]
        }
    }
}
