import AgyxCore
import Darwin
import Foundation

/// Runs agy as a child in the same terminal and restarts it on request.
///
/// agy passes its environment to the commands its agent runs, so a command inside
/// the session sees AGYX_SUPERVISOR and can ask for a restart (`agyx restart`): it
/// writes a request file and sends SIGUSR1. The supervisor waits a moment so the
/// agent can finish its reply, stops agy, switches the account and starts agy again
/// on the same conversation.
enum Supervisor {
    static let envKey = "AGYX_SUPERVISOR"

    struct RunInfo: Codable {
        var pid: Int32
        var child: Int32
        var email: String?
        var cwd: String
    }

    struct Request: Codable {
        var email: String
        var conversation: String?
        /// Fixed wait before stopping agy. Nil: wait until agy finishes its reply.
        var delay: Double?
    }

    static var logDir: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/log")
    }

    /// agy names its log cli-YYYYMMDD_HHMMSS.log after its start time; pick the first
    /// one created at or after the child started.
    static func logFile(startedAt: Date) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "'cli-'yyyyMMdd_HHmmss'.log'"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: logDir.path)) ?? []
        let hits = names.compactMap { n -> (Date, String)? in
            guard let d = f.date(from: n), d >= startedAt.addingTimeInterval(-1),
                  d <= startedAt.addingTimeInterval(30) else { return nil }
            return (d, n)
        }
        return hits.min { $0.0 < $1.0 }.map { logDir.appendingPathComponent($0.1) }
    }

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

    static var runDir: URL { Store.configDir.appendingPathComponent("run") }
    static func infoURL(_ pid: Int32) -> URL { runDir.appendingPathComponent("\(pid).json") }
    static func requestURL(_ pid: Int32) -> URL { runDir.appendingPathComponent("\(pid).restart.json") }

    /// Flags that would make a restarted agy open a different conversation or
    /// replay an initial prompt.
    static func stripSessionFlags(_ args: [String]) -> [String] {
        let withValue: Set<String> = ["-r", "--conversation", "--resume", "-i", "--prompt-interactive", "--project"]
        let bare: Set<String> = ["-c", "--continue", "--new-project"]
        var out: [String] = []
        var skip = false
        for a in args {
            if skip { skip = false; continue }
            if bare.contains(a) { continue }
            if withValue.contains(a) { skip = true; continue }
            if withValue.contains(where: { a.hasPrefix($0 + "=") }) { continue }
            out.append(a)
        }
        return out
    }

    static func warn(_ msg: String) {
        FileHandle.standardError.write(Data("agyx: \(msg)\n".utf8))
    }

    static func run(agyArgs initial: [String]) async -> Never {
        let bin: String
        do { bin = try Agy.path() } catch { fail("\(error)") }
        let me = getpid()
        try? FileManager.default.createDirectory(at: runDir, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: requestURL(me))

        // The terminal delivers Ctrl-C and Ctrl-\ to the whole foreground group; only agy should act on them.
        signal(SIGINT, SIG_IGN)
        signal(SIGQUIT, SIG_IGN)
        signal(SIGUSR1, SIG_IGN)

        var saved = termios()
        let haveTTY = tcgetattr(STDIN_FILENO, &saved) == 0

        let state = ChildState()
        let usr1 = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .global())
        usr1.setEventHandler {
            guard let data = try? Data(contentsOf: requestURL(me)),
                  let req = try? JSONDecoder().decode(Request.self, from: data) else { return }
            let pid = state.pid
            guard pid > 0 else { return }
            let log = logFile(startedAt: state.startedAt)
            let offset = log.map(fileSize) ?? 0
            DispatchQueue.global().async {
                if let d = req.delay {
                    Thread.sleep(forTimeInterval: max(0, d))
                } else {
                    waitForReply(log: log, offset: offset, timeout: 90)
                }
                guard state.pid == pid else { return }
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
        env[envKey] = String(me)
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
            state.startedAt = Date()
            state.pid = pid

            let info = RunInfo(pid: me, child: pid, email: email, cwd: FileManager.default.currentDirectoryPath)
            try? JSONEncoder().encode(info).write(to: infoURL(me), options: .atomic)

            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            state.pid = 0

            guard let data = try? Data(contentsOf: requestURL(me)),
                  let req = try? JSONDecoder().decode(Request.self, from: data) else {
                try? FileManager.default.removeItem(at: infoURL(me))
                let code = (status & 0x7f) == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
                exit(code)
            }
            try? FileManager.default.removeItem(at: requestURL(me))

            // agy was stopped from outside; put the terminal back before starting it again.
            if haveTTY { tcsetattr(STDIN_FILENO, TCSANOW, &saved) }
            FileHandle.standardError.write(Data("\u{1b}[?1049l\u{1b}[?25h\u{1b}[?2004l\u{1b}[?1000l\u{1b}[?1002l\u{1b}[?1003l\u{1b}[?1006l\r\n".utf8))
            do {
                if let w = try await Store.switchTo(email: req.email).warning { warn(w) }
            } catch {
                FileHandle.standardError.write(Data("agyx: switching to \(req.email) failed: \(error)\n".utf8))
            }
            args = stripSessionFlags(args)
            if let c = req.conversation, !c.isEmpty { args.append("--conversation=\(c)") }
            FileHandle.standardError.write(Data("agyx: restarting agy as \(req.email)…\n".utf8))
        }
    }

    /// Called from inside an agy session: switch the account and have the session's
    /// supervisor restart agy on the same conversation.
    static func requestRestart(selector: String, delay: Double?, force: Bool) async throws {
        if ["next", "other"].contains(selector.lowercased()), try await askWhenAmbiguous() { return }
        let a = try Store.account(selector)
        let env = ProcessInfo.processInfo.environment
        let conversation = env["ANTIGRAVITY_CONVERSATION_ID"]

        guard let sup = env[envKey].flatMap(Int32.init), kill(sup, 0) == 0,
              let infoData = try? Data(contentsOf: infoURL(sup)),
              let info = try? JSONDecoder().decode(RunInfo.self, from: infoData) else {
            if let w = try await Store.switchTo(email: a.email).warning { warn(w) }
            var msg = "Switched agy's account to \(a.email) for new sessions. This session was not started through agyx, so it cannot restart itself."
            if let conversation {
                msg += " To continue this conversation as \(a.email): exit agy, then run `agy --conversation=\(conversation)`."
            }
            msg += " Tip: start agy with `agyx start` (or alias agy to it) to get automatic restarts."
            print(msg)
            return
        }
        if !force, let cur = info.email, cur.caseInsensitiveCompare(a.email) == .orderedSame {
            print("This session already runs as \(a.email); nothing to do.")
            return
        }
        // Switch now as well, so the account is in place even if the restart is interrupted.
        if let w = try await Store.switchTo(email: a.email).warning { warn(w) }
        let req = Request(email: a.email, conversation: conversation, delay: delay)
        try JSONEncoder().encode(req).write(to: requestURL(sup), options: .atomic)
        guard kill(sup, SIGUSR1) == 0 else { throw AgyxError.failed("could not signal the agyx supervisor (pid \(sup))") }
        let when = delay.map { "in about \(Int($0.rounded())) seconds" } ?? "as soon as you finish this reply"
        print("Switched to \(a.email). agy will restart \(when) and resume this conversation"
              + (conversation.map { " (\($0))" } ?? "")
              + ". Reply with one short line and do not call any more tools; work after that line is interrupted.")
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

final class ChildState: @unchecked Sendable {
    private let lock = NSLock()
    private var _pid: pid_t = 0
    private var _startedAt = Date()
    var startedAt: Date {
        get { lock.withLock { _startedAt } }
        set { lock.withLock { _startedAt = newValue } }
    }
    var pid: pid_t {
        get { lock.withLock { _pid } }
        set { lock.withLock { _pid = newValue } }
    }
}
