import AgyxCore
import Darwin
import Foundation

/// Runs agy as a child in the same terminal and restarts it on request.
///
/// agy passes its environment to the commands its agent runs, so a command inside
/// the session sees AGYX_SUPERVISOR and can ask for a restart (`agyx restart`): it
/// writes a request file and sends SIGUSR1. The supervisor waits a moment so the
/// agent can finish its reply, stops agy, switches the account and starts agy again
/// on the same conversation. `agyx restart --pid/--terminal` does the same from
/// outside the session, using what the supervisor records in `RunInfo`.
enum Supervisor {
    static func fileSize(_ url: URL) -> UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.uint64Value ?? 0
    }

    /// Waits until agy logs a finished model response after `offset`, i.e. the agent's
    /// reply following the restart command, then a short grace period.
    static func waitForReply(log: URL?, offset: UInt64, timeout: TimeInterval) {
        let deadline = Date().addingTimeInterval(timeout)
        guard let log else {
            Thread.sleep(forTimeInterval: 3)
            return
        }
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.5)
            guard let h = try? FileHandle(forReadingFrom: log) else { continue }
            try? h.seek(toOffset: offset)
            let data = (try? h.readToEnd()) ?? Data()
            try? h.close()
            if String(decoding: data, as: UTF8.self).contains("v1internal:streamGenerateContent") {
                Thread.sleep(forTimeInterval: 1.5)
                return
            }
        }
    }

    static func warn(_ msg: String) {
        FileHandle.standardError.write(Data("agyx: \(msg)\n".utf8))
    }

    static func run(agyArgs initial: [String]) async -> Never {
        let bin: String
        do { bin = try Agy.path() } catch { fail("\(error)") }
        let me = getpid()
        try? FileManager.default.createDirectory(at: Sessions.runDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: Sessions.requestURL(me))

        // The terminal delivers Ctrl-C and Ctrl-\ to the whole foreground group; only agy should act on them.
        signal(SIGINT, SIG_IGN)
        signal(SIGQUIT, SIG_IGN)
        signal(SIGUSR1, SIG_IGN)

        var saved = termios()
        let haveTTY = tcgetattr(STDIN_FILENO, &saved) == 0

        let state = ChildState()
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .global())
        usr1.setEventHandler {
            guard let req = Sessions.readRequest(for: me), let info = state.info else { return }
            let pid = info.child
            // Only a wait for the reply needs agy's log (the agent's own restart).
            let log = req.delay == nil
                ? ConversationResolver.logFile(for: info, in: Sessions.logDir, processes: Sessions.processes) : nil
            let offset = log.map(fileSize) ?? 0
            DispatchQueue.global().async {
                switch req.delay {
                case nil: waitForReply(log: log, offset: offset, timeout: 90)
                case let d? where d > 0: Thread.sleep(forTimeInterval: d)
                default: break  // --now: stop agy right away.
                }
                guard state.pid == pid else { return }
                // A request without a conversation takes the one agy is on, read while
                // agy still holds its log open.
                if req.conversation?.isEmpty ?? true {
                    state.note(conversation: ConversationResolver.resolve(info), of: pid)
                }
                kill(pid, SIGTERM)
                DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
                    if state.pid == pid { kill(pid, SIGKILL) }
                }
            }
        }
        usr1.resume()

        // agy 1.5.30+ asks to sign in when its slot is empty, e.g. under a leftover
        // unified-session marker; put the chosen account back first. Never blocks the
        // start (offline, expired sign-in): agy then shows its own sign-in.
        do {
            switch try await Store.ensureSlotReadyForLaunch() {
            case .none:
                break
            case .switchedToPin(let outcome):
                warn("agy had no usable sign-in; switched it to \(outcome.email)")
                if let w = outcome.warning { warn(w) }
            case .restoredStandardSlot(let e, let pinError, let leftovers):
                if let pinError { warn("switching to the chosen account failed: \(pinError)") }
                warn("removed agy's dangling unified-session marker; agy starts as \(e)")
                if let w = Store.leftoverWarning(leftovers) { warn(w) }
            case .unresolved:
                break  // Nothing chosen to switch to; agy shows its own sign-in.
            case .leftUnreadable(let reason):
                warn("could not read agy's sign-in, so left it as it is: \(reason)")
            case .superseded:
                warn("agy's sign-in changed while preparing it; left the new one as it is")
            }
        } catch {
            warn("could not prepare agy's sign-in: \(error)")
        }

        var args = initial
        var env = ProcessInfo.processInfo.environment
        let terminal = env[Sessions.terminalEnvKey].flatMap { $0.isEmpty ? nil : $0 }
        let cwd = FileManager.default.currentDirectoryPath
        var conversation = Sessions.conversationArgument(initial)
        env[Sessions.supervisorEnvKey] = String(me)
        let envp = env.map { strdup("\($0.key)=\($0.value)") } + [nil]

        while true {
            let email = Store.slotEmail()
            let argv = (["agy"] + args).map { strdup($0) } + [nil]
            var attr = posix_spawnattr_t(nil as OpaquePointer?)
            posix_spawnattr_init(&attr)
            var defaults = sigset_t()
            sigemptyset(&defaults)
            for s in [SIGINT, SIGQUIT, SIGUSR1, SIGTERM, SIGTSTP] { sigaddset(&defaults, s) }
            posix_spawnattr_setsigdefault(&attr, &defaults)
            var empty = sigset_t()
            sigemptyset(&empty)
            posix_spawnattr_setsigmask(&attr, &empty)
            posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
            var pid: pid_t = 0
            let rc = posix_spawn(&pid, bin, nil, &attr, argv, envp)
            posix_spawnattr_destroy(&attr)
            argv.forEach { free($0) }
            guard rc == 0 else { fail("start agy: \(String(cString: strerror(rc)))") }

            let info = RunInfo(pid: me, child: pid, email: email, cwd: cwd, hcTerminalId: terminal,
                               startedAt: Date(), conversation: conversation)
            state.info = info
            try? Sessions.write(info)

            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            let noted = state.childEnded()

            guard let req = Sessions.readRequest(for: me) else {
                try? FileManager.default.removeItem(at: Sessions.infoURL(me))
                let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                exit(code)
            }
            try? FileManager.default.removeItem(at: Sessions.requestURL(me))

            // agy was stopped from outside; put the terminal back before starting it again.
            if haveTTY { tcsetattr(STDIN_FILENO, TCSANOW, &saved) }
            FileHandle.standardError.write(Data("\u{1b}[?1049l\u{1b}[?25h\u{1b}[?2004l\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\r\n".utf8))
            do {
                if let w = try await Store.switchTo(email: req.email).warning { warn(w) }
            } catch {
                FileHandle.standardError.write(Data("agyx: switching to \(req.email) failed: \(error)\n".utf8))
            }
            // The request's conversation; else the one agy was on when it was stopped
            // (noted then), or failing that the last one its log shows.
            conversation = req.conversation.flatMap { $0.isEmpty ? nil : $0 }
                ?? noted.conversation ?? noted.info.flatMap { ConversationResolver.resolve($0) }
            args = Sessions.restartArguments(args, conversation: conversation)
            FileHandle.standardError.write(Data("agyx: restarting agy as \(req.email)…\n".utf8))
        }
    }

    /// `agyx restart`: switch the account and have an `agyx start` session's supervisor
    /// restart agy on the same conversation. Without --pid/--terminal, the session is
    /// the one this command runs in (the agent's own restart).
    static func requestRestart(_ o: Restart.Options) async throws {
        let own = o.target == nil
        if own, !o.json, ["next", "other"].contains(o.selector.lowercased()), try await askWhenAmbiguous() { return }
        let outcome = try await Restart.perform(o, environment: ProcessInfo.processInfo.environment)
        if o.json {
            print(try JSONOutput.string(outcome))
            return
        }
        if let w = outcome.warning { warn(w) }
        let email = outcome.email
        let session = outcome.pid.map { pid in
            (outcome.hcTerminalId.map { "terminal \($0) (pid \(pid))" } ?? "pid \(pid)")
        } ?? "this session"
        switch outcome.status {
        case .switchedOnly:
            var msg = "Switched agy's account to \(email) for new sessions. This session was not started through agyx, so it cannot restart itself."
            if let c = outcome.conversationId {
                msg += " To continue this conversation as \(email): exit agy, then run `agy --conversation=\(c)`."
            }
            msg += " Tip: start agy with `agyx start` (or alias agy to it) to get automatic restarts."
            print(msg)
        case .alreadyRunning:
            print(own ? "This session already runs as \(email); nothing to do."
                      : "The session in \(session) already runs as \(email); nothing to do (--force restarts it anyway).")
        case .requested where own:
            print("Switched to \(email). agy will restart \(when(outcome.timing, afterReply: "as soon as you finish this reply"))"
                  + " and resume this conversation" + (outcome.conversationId.map { " (\($0))" } ?? "")
                  + ". Reply with one short line and do not call any more tools; work after that line is interrupted.")
        case .requested:
            let resume = outcome.conversationId.map { "resuming conversation \($0)" }
                ?? "on a new conversation (none to resume was found)"
            print("Switched to \(email). agy in \(session) restarts \(when(outcome.timing, afterReply: "after its current reply")), \(resume).")
        }
    }

    static func when(_ timing: Restart.Timing, afterReply: String) -> String {
        switch timing {
        case .afterReply: return afterReply
        case .after(let s) where s <= 0: return "right away"
        case .after(let s): return "in about \(Int(s.rounded())) seconds"
        }
    }
}

extension Supervisor {
    /// "Switch to another account" is only unambiguous with one other account. With
    /// more, prints them with their quota for the agent to ask the user, and returns true.
    static func askWhenAmbiguous() async throws -> Bool {
        let accounts = try Store.accounts()
        let current = Store.slotEmail()
        let others = accounts.enumerated().filter {
            $0.element.email.caseInsensitiveCompare(current ?? "") != .orderedSame
        }
        guard others.count > 1 else { return false }
        let usage = await API.usage(for: others.map(\.element.email))
        print("There is more than one other account. Do not pick one yourself: show the user this list and ask which account to switch to, then run `agyx restart ACCOUNT` with the number or alias they choose.")
        if let current { print("agy uses \(current) now.") }
        print("")
        for ((i, a), u) in zip(others, usage) {
            var line = "\(i + 1). \(a.email)"
            if let alias = a.alias { line += " (\(alias))" }
            if let tier = u.tier { line += ", \(tier)" }
            print(line)
            if let error = u.error {
                print("   quota unknown: \(error)")
                continue
            }
            for g in u.groups {
                let parts = g.buckets.map { b -> String in
                    let window = b.window == "weekly" ? "week" : b.window
                    var s = "\(window) \(Int((b.remaining * 100).rounded()))%"
                    if b.remaining < 1, let reset = b.resetTime.flatMap(RFC3339.parse) {
                        s += " (resets in \(Durations.short(until: reset)))"
                    }
                    return s
                }
                print("   \(g.shortName): \(parts.joined(separator: ", "))")
            }
        }
        return true
    }
}

/// The agy process the supervisor runs now, shared with the SIGUSR1 handler.
final class ChildState: @unchecked Sendable {
    private let lock = NSLock()
    private var _info: RunInfo?
    private var noted: String?

    /// The running agy's record; nil between two agy processes.
    var info: RunInfo? {
        get { lock.withLock { _info } }
        set { lock.withLock { _info = newValue; noted = nil } }
    }

    var pid: pid_t { info?.child ?? 0 }

    /// Remembers the conversation agy `child` was on as it is being stopped.
    func note(conversation: String?, of child: pid_t) {
        lock.withLock { if _info?.child == child { noted = conversation } }
    }

    /// Forgets the agy that ended; returns its record and the conversation noted for it.
    func childEnded() -> (info: RunInfo?, conversation: String?) {
        lock.withLock {
            defer { _info = nil; noted = nil }
            return (_info, noted)
        }
    }
}
