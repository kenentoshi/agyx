import Darwin
import Foundation
import Testing
@testable import AgyxCore

/// Second round of `agyx restart --pid/--terminal`: the conversation only from the
/// target's own log, one restart per agy, the target checked again after every wait,
/// `--delay` bounds, and `next`/`other` after an account named so. Sandboxed like
/// `ExternalRestartTests`: no real agy, keychain item or process is looked at.
@Suite(.serialized)
struct ExternalRestartR2Tests {
    typealias X = ExternalRestartTests
    typealias ID = ExternalRestartTests.ID
    static let ea = X.ea, eb = X.eb, ec = X.ec, ed = Acct.mail("delta")

    static func mkLogDir() throws -> URL {
        try FileManager.default.createDirectory(at: Sessions.logDir, withIntermediateDirectories: true)
        return Sessions.logDir
    }

    static func real(_ u: URL) -> String { ConversationResolver.canonicalPath(u.path) }

    // MARK: 1. never another agy's log

    /// A started at 12:00:00 on conversation A, B a second later. Matching logs by the
    /// time stamp in their names gave A B's log (and B A's).
    @Test func neverTakesAnotherAgysLogByItsTimeStamp() async throws {
        try await Sandbox.run { sb in
            let dir = try Self.mkLogDir()
            let aStart = X.logDate("20261214_120000").addingTimeInterval(0.2)
            let bStart = X.logDate("20261214_120001").addingTimeInterval(0.2)
            let a = RunInfo(pid: 100, child: 101, email: nil, cwd: "/", startedAt: aStart, conversation: ID.a)
            var b = RunInfo(pid: 200, child: 201, email: nil, cwd: "/", startedAt: bStart, conversation: nil)
            let bLog = dir.appendingPathComponent("cli-20261214_120001.log")
            try sb.touch(bLog, X.streaming(ID.b))

            // A has not opened its log yet, its descriptors cannot be read, or it only
            // reads B's log: A stays on A.
            let notOwn: [[OpenFile]?] = [nil, [], [OpenFile(fd: 13, path: Self.real(bLog), writable: false)]]
            for files in notOwn {
                sb.processes.setOpenFiles(101, files)
                #expect(ConversationResolver.logFile(of: 101, in: dir, processes: sb.processes) == nil, "\(String(describing: files))")
                #expect(ConversationResolver.resolve(a) == ID.a, "\(String(describing: files))")
            }

            // Both logs exist; B's descriptors cannot be read: never A's earlier log.
            let aLog = dir.appendingPathComponent("cli-20261214_120000.log")
            try sb.touch(aLog, X.streaming(ID.c))
            for files in [nil, []] as [[OpenFile]?] {
                sb.processes.setOpenFiles(201, files)
                #expect(ConversationResolver.resolve(b) == nil)
                b.conversation = ID.caller
                #expect(ConversationResolver.resolve(b) == ID.caller)
                b.conversation = nil
            }

            // Once each holds its own log open for writing, each reads its own.
            sb.processes.setOpenFiles(101, [OpenFile(fd: 1, path: Self.real(aLog), writable: true)])
            sb.processes.setOpenFiles(201, [OpenFile(fd: 1, path: Self.real(bLog), writable: true),
                                            OpenFile(fd: 9, path: Self.real(aLog), writable: false)])
            #expect(ConversationResolver.resolve(a) == ID.c)
            #expect(ConversationResolver.resolve(b) == ID.b)
        }
    }

    /// End to end: restarting A from outside asks for A's own conversation, not the
    /// one in B's log named a second later.
    @Test func externalRestartKeepsTheTargetsConversationWithoutItsLog() async throws {
        try await Sandbox.run { sb in
            try X.accountsSaved(sb, Self.ea, Self.eb)
            let dir = try Self.mkLogDir()
            let info = try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", conversation: ID.a)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "'cli-'yyyyMMdd_HHmmss'.log'"
            let next = dir.appendingPathComponent(f.string(from: try #require(info.startedAt).addingTimeInterval(1)))
            try sb.touch(next, X.streaming(ID.b))
            let same = dir.appendingPathComponent(f.string(from: try #require(info.startedAt)))
            try sb.touch(same, X.streaming(ID.c))

            let out = try await Restart.perform(try Restart.Options.parse(["--pid", "500", "--now", Self.eb]),
                                                environment: [:], usage: X.noUsage)
            #expect(out.conversationId == ID.a)
            #expect(X.pending(500) == RestartRequest(email: Self.eb, conversation: ID.a, delay: 0, expectedChild: 501))
        }
    }

    // MARK: 2. one restart per agy

    static let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    static func supervisor(_ sb: Sandbox, pid: Int32 = 500, child: Int32 = 501,
                           coordinator: RestartCoordinator) throws -> SessionStamp {
        sb.processes.set(pid, .alive, started: Date().addingTimeInterval(-60))
        sb.processes.set(child, .alive)
        Sessions.started(RunInfo(pid: pid, child: child, email: Self.ea, cwd: "/w", hcTerminalId: "t1",
                                 startedAt: Date(), conversation: ID.a,
                                 protocolVersion: RunInfo.currentProtocolVersion), in: coordinator)
        return try Sessions.stamp(try #require(Sessions.liveInfo(pid: pid)))
    }

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// B (10 s) is under way; C (60 s) comes 5 s later. C is refused, B still stops agy
    /// at 10 s, and only B is carried out when agy exits.
    @Test func aRestartUnderWayIsNeverReplaced() async throws {
        try await Sandbox.run { sb in
            let coordinator = RestartCoordinator()
            let stamp = try Self.supervisor(sb, coordinator: coordinator)

            let b = try Sessions.submit(email: Self.eb, conversation: ID.b, delay: 10, to: stamp)
            #expect(b.expectedChild == 501 && b.requestId != nil)
            let claimB = try #require(Sessions.receive(for: 500, into: coordinator, now: Self.t0))
            #expect(claimB.request == b && claimB.child == 501)
            #expect(claimB.stop == .at(Self.t0.addingTimeInterval(10)))

            // t = 5: C is refused, never written and never signalled.
            let refused = #expect(throws: AgyxError.self) {
                try Sessions.submit(email: Self.ec, conversation: ID.c, delay: 60, to: stamp)
            }
            #expect(refused?.description.contains("already restarting") == true)
            #expect(Sessions.readRequest(for: 500) == b)
            #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
            // A repeated SIGUSR1 changes nothing.
            #expect(Sessions.receive(for: 500, into: coordinator, now: Self.t0.addingTimeInterval(5)) == nil)
            #expect(coordinator.mayStop(claimB))

            // An older agyx, which does not check, overwrites the file with C and
            // signals: C is not taken on, and the file shows B again.
            try JSONEncoder().encode(RestartRequest(email: Self.ec, conversation: ID.c, delay: 60))
                .write(to: Sessions.requestURL(500))
            #expect(Sessions.receive(for: 500, into: coordinator, now: Self.t0.addingTimeInterval(5)) == nil)
            #expect(Sessions.readRequest(for: 500) == b)
            #expect(coordinator.mayStop(claimB))

            // t = 10: B stops agy, which exits: B, and only B, is carried out.
            coordinator.note(conversation: ID.c, for: claimB)
            let end = Sessions.ended(child: 501, of: 500, in: coordinator)
            #expect(end.claim == claimB)
            #expect(end.claim?.request.email == Self.eb && end.claim?.request.delay == 10)
            #expect(end.conversation == ID.c)
            #expect(!coordinator.mayStop(claimB) && !coordinator.isRunning(501))

            // Until the next agy starts the record shows the session restarting:
            // requests are refused and leave nothing behind.
            #expect(!Self.exists(Sessions.requestURL(500)))
            let gap = try #require(Sessions.liveInfo(pid: 500))
            #expect(gap.child == 0 && gap.isRestarting && gap.email == Self.ea && gap.hcTerminalId == "t1")
            #expect(throws: AgyxError.self) { try Sessions.stamp(gap) }
            let during = #expect(throws: AgyxError.self) {
                try Sessions.submit(email: Self.ec, conversation: nil, delay: 0, to: stamp)
            }
            #expect(during?.description.contains("already restarting") == true)
            #expect(!Self.exists(Sessions.requestURL(500)))
            #expect(sb.processes.sent.count == 1)

            // The next agy takes requests again, for itself only.
            sb.processes.set(502, .alive)
            Sessions.started(RunInfo(pid: 500, child: 502, email: Self.eb, cwd: "/w"), in: coordinator)
            let stamp2 = try Sessions.stamp(try #require(Sessions.liveInfo(pid: 500)))
            let next = try Sessions.submit(email: Self.ec, conversation: nil, delay: nil, to: stamp2)
            #expect(next.expectedChild == 502)
            #expect(Sessions.receive(for: 500, into: coordinator, now: Self.t0)?.stop == .afterReply)
        }
    }

    /// A request that is not for the running agy goes at once; it is never carried out
    /// when a later agy exits.
    @Test func requestsForAnotherAgyAreDroppedNotCarriedOver() async throws {
        try await Sandbox.run { sb in
            let coordinator = RestartCoordinator()
            _ = try Self.supervisor(sb, child: 501, coordinator: coordinator)
            // agy 501 has been replaced by 502 when a request for 501 arrives.
            _ = try Self.supervisor(sb, child: 502, coordinator: coordinator)
            let stale = RestartRequest(email: Self.eb, conversation: nil, delay: 0, requestId: "r-501", expectedChild: 501)
            try JSONEncoder().encode(stale).write(to: Sessions.requestURL(500))
            #expect(Sessions.receive(for: 500, into: coordinator, now: Self.t0) == nil)
            #expect(!Self.exists(Sessions.requestURL(500)))

            // A request nobody took on (no SIGUSR1 reached the supervisor) is not
            // carried out either: 502 exits by itself and the session ends.
            let unclaimed = RestartRequest(email: Self.eb, conversation: nil, delay: 0, requestId: "r-502", expectedChild: 502)
            try JSONEncoder().encode(unclaimed).write(to: Sessions.requestURL(500))
            let end = Sessions.ended(child: 502, of: 500, in: coordinator)
            #expect(end.claim == nil)
            #expect(!Self.exists(Sessions.requestURL(500)))
            #expect(!Self.exists(Sessions.infoURL(500)))

            // Between two agy, nothing is taken on, and the request goes.
            try JSONEncoder().encode(RestartRequest(email: Self.eb, conversation: nil, delay: 0))
                .write(to: Sessions.requestURL(500))
            #expect(Sessions.receive(for: 500, into: coordinator, now: Self.t0) == nil)
            #expect(!Self.exists(Sessions.requestURL(500)))
            // An unreadable request goes too.
            try sb.touch(Sessions.requestURL(500), "not json")
            _ = try Self.supervisor(sb, child: 503, coordinator: coordinator)
            #expect(Sessions.receive(for: 500, into: coordinator, now: Self.t0) == nil)
            #expect(!Self.exists(Sessions.requestURL(500)))
            #expect(sb.processes.sent.isEmpty)
        }
    }

    /// A request left over for an agy that has exited (one that could not be removed)
    /// does not block the next one; one for the running agy does.
    @Test func leftoverForAnExitedAgyDoesNotBlock() async throws {
        try await Sandbox.run { sb in
            let coordinator = RestartCoordinator()
            let stamp = try Self.supervisor(sb, child: 502, coordinator: coordinator)
            try JSONEncoder().encode(RestartRequest(email: Self.ec, conversation: nil, delay: 0, requestId: "old", expectedChild: 501))
                .write(to: Sessions.requestURL(500))
            let r = try Sessions.submit(email: Self.eb, conversation: nil, delay: 0, to: stamp)
            #expect(Sessions.readRequest(for: 500) == r)
            // From an older agyx (no expectedChild): taken as under way.
            try JSONEncoder().encode(RestartRequest(email: Self.ec, conversation: nil, delay: 0))
                .write(to: Sessions.requestURL(500))
            #expect(throws: AgyxError.self) { try Sessions.submit(email: Self.eb, conversation: nil, delay: 0, to: stamp) }
            #expect(Sessions.readRequest(for: 500) == RestartRequest(email: Self.ec, conversation: nil, delay: 0))
        }
    }

    /// Every state × every kind of request, then every sequence of up to four events,
    /// against a model of the rule: one restart per agy, only for that agy, carried
    /// out only when that agy exits.
    @Test func coordinatorMatchesItsModel() {
        enum Event: CaseIterable {
            case start501, start502, forX501, forY501, for502, legacy, repeatX, end501, end502
        }
        let x = RestartRequest(email: Self.eb, conversation: nil, delay: 10, requestId: "x", expectedChild: 501)
        let y = RestartRequest(email: Self.ec, conversation: nil, delay: 60, requestId: "y", expectedChild: 501)
        let z = RestartRequest(email: Self.eb, conversation: nil, delay: nil, requestId: "z", expectedChild: 502)
        let legacy = RestartRequest(email: Self.ed, conversation: nil, delay: 0)
        func request(_ e: Event) -> RestartRequest? {
            switch e {
            case .forX501, .repeatX: x
            case .forY501: y
            case .for502: z
            case .legacy: legacy
            default: nil
            }
        }

        /// The rule, written plainly.
        struct Model {
            var child: Int32?
            var claimed: RestartRequest?
            mutating func offer(_ r: RestartRequest) -> String {
                guard let child else { return "rejected(nil)" }
                if let claimed { return claimed == r ? "duplicate" : "rejected(\(claimed.requestId ?? "-"))" }
                if let e = r.expectedChild, e != child { return "rejected(nil)" }
                claimed = r
                return "claimed(\(r.requestId ?? "legacy"))"
            }
            mutating func end(_ c: Int32) -> RestartRequest? {
                defer { child = nil; claimed = nil }
                return child == c ? claimed : nil
            }
        }
        func describe(_ o: RestartCoordinator.Offer) -> String {
            switch o {
            case .claimed(let c): "claimed(\(c.request.requestId ?? "legacy"))"
            case .duplicate: "duplicate"
            case .rejected(let keep): "rejected(\(keep.map { $0.requestId ?? "-" } ?? "nil"))"
            }
        }

        // Every sequence of four events; checking after each event covers every
        // shorter sequence as a prefix.
        var sequences: [[Event]] = [[]]
        for _ in 0..<4 { sequences = sequences.flatMap { s in Event.allCases.map { s + [$0] } } }
        #expect(sequences.count == 6561)
        var checked = 0
        for seq in sequences {
            let c = RestartCoordinator()
            var model = Model()
            var lastClaim: ClaimedRestart?
            for (i, e) in seq.enumerated() {
                let now = Self.t0.addingTimeInterval(Double(i))
                switch e {
                case .start501, .start502:
                    let child: Int32 = e == .start501 ? 501 : 502
                    c.started(RunInfo(pid: 500, child: child, email: nil, cwd: "/"))
                    model.child = child
                    model.claimed = nil
                    if let lastClaim { #expect(!c.mayStop(lastClaim), "\(seq)") }
                    lastClaim = nil
                case .end501, .end502:
                    let child: Int32 = e == .end501 ? 501 : 502
                    let got = c.ended(child)
                    let want = model.end(child)
                    #expect(got.claim?.request == want, "\(seq)")
                    if let claim = got.claim { #expect(claim.child == child && claim == lastClaim, "\(seq)") }
                    #expect(c.current == nil && !c.isRunning(child), "\(seq)")
                    lastClaim = nil
                default:
                    let r = request(e)!
                    let got = c.offer(r, now: now)
                    #expect(describe(got) == model.offer(r), "\(seq) at \(i)")
                    if case .claimed(let claim) = got {
                        lastClaim = claim
                        #expect(claim.stop == (r.delay.map { .at(now.addingTimeInterval(max(0, $0))) } ?? .afterReply))
                    }
                    if let lastClaim { #expect(c.mayStop(lastClaim), "\(seq)") }
                }
                checked += 1
            }
        }
        #expect(checked == 6561 * 4)

        // A request delayed below zero (older agyx) stops agy right away.
        let c = RestartCoordinator()
        c.started(RunInfo(pid: 500, child: 501, email: nil, cwd: "/"))
        guard case .claimed(let claim) = c.offer(RestartRequest(email: Self.eb, conversation: nil, delay: -3), now: Self.t0) else {
            Issue.record("not claimed")
            return
        }
        #expect(claim.stop == .at(Self.t0))
        #expect(UUID(uuidString: claim.id) != nil)
        // A claim for an earlier agy never stops the current one, nor notes for it.
        c.started(RunInfo(pid: 500, child: 501, email: nil, cwd: "/"))
        #expect(!c.mayStop(claim))
        c.note(conversation: ID.a, for: claim)
        #expect(c.ended(501) == RestartCoordinator.Ending(claim: nil, conversation: nil))
    }

    // MARK: 3. the target checked again after every wait

    /// The target restarts agy, starts restarting, ends, or its pid is reused while
    /// the quota is checked: nothing is switched, written or signalled.
    @Test func targetThatChangesWhileChoosingIsLeftAlone() async throws {
        let changes: [(String, @Sendable (Sandbox) -> Void)] = [
            ("agy restarted", { sb in
                sb.processes.set(502, .alive)
                try? Sessions.write(RunInfo(pid: 500, child: 502, email: Self.ea, cwd: "/w", hcTerminalId: "t1"))
            }),
            ("restarting", { _ in
                try? Sessions.write(RunInfo(pid: 500, child: 0, email: Self.ea, cwd: "/w", hcTerminalId: "t1"))
            }),
            ("supervisor gone", { sb in sb.processes.set(500, .gone) }),
            ("pid reused", { sb in sb.processes.set(500, .alive, started: Date()) }),
            ("start time no longer readable", { sb in sb.processes.set(500, .alive, started: nil) }),
        ]
        for (name, change) in changes {
            try await Sandbox.run { sb in
                try X.accountsSaved(sb, Self.ea, Self.eb)
                try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
                let before = sb.snapshot()
                let attempts = sb.keychain.attempts
                let usage: @Sendable ([String]) async -> [UsageResult] = { _ in
                    change(sb)
                    return [X.q(Self.ea, 1, 1), X.q(Self.eb, 0.5, 0.5)]
                }
                let e = await #expect(throws: AgyxError.self, "\(name)") {
                    try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", "best"]),
                                              environment: [:], usage: usage)
                }
                #expect(e?.description.contains("nothing was switched") == true, "\(name): \(e?.description ?? "")")
                #expect(sb.keychain.attempts == attempts, "\(name)")
                #expect(sb.snapshot() == before, "\(name)")
                #expect(!Self.exists(Sessions.requestURL(500)), "\(name)")
                #expect(sb.processes.sent.isEmpty, "\(name)")
            }
        }
    }

    /// A session found restarting is refused before anything else.
    @Test func sessionFoundRestartingIsRefusedAtOnce() async throws {
        try await Sandbox.run { sb in
            try X.accountsSaved(sb, Self.ea, Self.eb)
            // Only a supervisor of this agyx shows the gap between two agy (child 0).
            try Sessions.write(RunInfo(pid: 500, child: 0, email: Self.ea, cwd: "/w", hcTerminalId: "t1",
                                       protocolVersion: RunInfo.currentProtocolVersion))
            sb.processes.set(500, .alive, started: Date().addingTimeInterval(-60))
            let before = sb.snapshot()
            let asked = CallCounter()
            let e = await #expect(throws: AgyxError.self) {
                try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "best"]), environment: [:],
                                          usage: { _ in asked.hit(); return [] })
            }
            #expect(e?.description.contains("already restarting") == true)
            #expect(asked.count == 0 && sb.snapshot() == before && sb.processes.sent.isEmpty)
        }
    }

    /// A restart already under way is refused before anything is switched.
    @Test func restartUnderWayIsRefusedBeforeTheSwitch() async throws {
        try await Sandbox.run { sb in
            try X.accountsSaved(sb, Self.ea, Self.eb)
            try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
            let underWay = RestartRequest(email: Self.ec, conversation: nil, delay: 60, requestId: "other", expectedChild: 501)
            try JSONEncoder().encode(underWay).write(to: Sessions.requestURL(500))
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts
            let e = await #expect(throws: AgyxError.self) {
                try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", Self.eb]),
                                          environment: [:], usage: X.noUsage)
            }
            #expect(e?.description.contains("already restarting") == true)
            #expect(e?.description.contains("nothing was switched") == true)
            #expect(sb.snapshot() == before && sb.keychain.attempts == attempts)
            #expect(Sessions.readRequest(for: 500) == underWay)
            #expect(sb.processes.sent.isEmpty)
        }
    }

    /// The switch took effect (with a warning: agy's unified item could not be
    /// removed), then the restart could not be requested. The error says the account
    /// is switched, why the session was not restarted, and the switch's warning; no
    /// request is left behind, and one that came meanwhile is left as it is.
    @Test func failedRestartAfterTheSwitchSaysSoWithItsWarning() async throws {
        enum Failure: CaseIterable { case signal, restartedDuringSwitch, requestedDuringSwitch }
        for failure in Failure.allCases {
            try await Sandbox.run { sb in
                try X.accountsSaved(sb, Self.ea, Self.eb)
                try sb.putUnifiedSession(Self.ea)
                sb.keychain.inject(.delete, service: Store.agyService, account: Store.agyUnifiedAccount)
                try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
                let underWay = RestartRequest(email: Self.ea, conversation: nil, delay: nil, requestId: "other", expectedChild: 501)
                let reason: String
                switch failure {
                case .signal:
                    sb.processes.refuseSignals()
                    reason = "could not signal"
                case .restartedDuringSwitch:
                    Store.freshTokenOverride = { email in
                        sb.processes.set(502, .alive)
                        try Sessions.write(RunInfo(pid: 500, child: 502, email: Self.ea, cwd: "/w", hcTerminalId: "t1"))
                        return Sandbox.token("fresh-\(email)")
                    }
                    reason = "restarted meanwhile"
                case .requestedDuringSwitch:
                    Store.freshTokenOverride = { email in
                        try JSONEncoder().encode(underWay).write(to: Sessions.requestURL(500))
                        return Sandbox.token("fresh-\(email)")
                    }
                    reason = "already restarting"
                }

                let e = await #expect(throws: AgyxError.self, "\(failure)") {
                    try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", Self.eb]),
                                              environment: [:], usage: X.noUsage)
                }
                let text = e?.description ?? ""
                #expect(text.contains("agy is switched to \(Self.eb) for new sessions"), "\(failure): \(text)")
                #expect(text.contains("terminal t1 (pid 500) was not restarted"), "\(failure): \(text)")
                #expect(text.contains(reason), "\(failure): \(text)")
                #expect(text.contains("agy now starts as \(Self.eb), but"), "\(failure): \(text)")
                #expect(text.contains("\(Store.agyService)/\(Store.agyUnifiedAccount)"), "\(failure): \(text)")
                // The switch stands.
                #expect(Store.slotEmail() == Self.eb, "\(failure)")
                #expect(Store.pinned() == Self.eb, "\(failure)")
                switch failure {
                case .signal:
                    #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
                    #expect(!Self.exists(Sessions.requestURL(500)))
                case .restartedDuringSwitch:
                    #expect(sb.processes.sent.isEmpty)
                    #expect(!Self.exists(Sessions.requestURL(500)))
                case .requestedDuringSwitch:
                    #expect(sb.processes.sent.isEmpty)
                    #expect(Sessions.readRequest(for: 500) == underWay)
                }
            }
        }
    }

    /// From inside the session the same checks apply: its supervisor is stamped too.
    @Test func ownSessionIsCheckedToo() async throws {
        try await Sandbox.run { sb in
            try X.accountsSaved(sb, Self.ea, Self.eb, Self.ec)
            try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
            let env = [Sessions.supervisorEnvKey: "500", "ANTIGRAVITY_CONVERSATION_ID": ID.caller]
            let before = sb.snapshot()
            let usage: @Sendable ([String]) async -> [UsageResult] = { _ in
                try? Sessions.write(RunInfo(pid: 500, child: 0, email: Self.ea, cwd: "/w", hcTerminalId: "t1"))
                return [X.q(Self.ea, 1, 1), X.q(Self.eb, 0.5, 0.5), X.q(Self.ec, 0.2, 0.2)]
            }
            await #expect(throws: AgyxError.self) {
                try await Restart.perform(try Restart.Options.parse(["best"]), environment: env, usage: usage)
            }
            #expect(sb.snapshot() == before && sb.processes.sent.isEmpty)
        }
    }

    // MARK: 5. next/other: the selector first, then the session's account

    @Test func anAccountCalledNextIsNamedNotAmbiguous() async throws {
        try await Sandbox.run { sb in
            try X.accountsSaved(sb, Self.ea, Self.eb, Self.ec)
            try Store.setAlias("next", for: Self.eb)
            let accounts = try Store.accounts()
            #expect(AccountChoice.parse("next", accounts: accounts) == .named("next"))
            #expect(AccountChoice.parse("other", accounts: accounts) == .other)
            try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
            let env = [Sessions.supervisorEnvKey: "500", "ANTIGRAVITY_CONVERSATION_ID": ID.caller]

            // With and without --json: B, named, no list.
            for args in [["next"], ["--json", "next"], ["NEXT"]] {
                #expect(try Restart.ambiguousOther(try Restart.Options.parse(args), environment: env) == nil, "\(args)")
            }
            // `other` is still the keyword: A runs, B and C are left.
            let other = try #require(try Restart.ambiguousOther(try Restart.Options.parse(["other"]), environment: env))
            #expect(other.current == Self.ea && other.others.map(\.number) == [2, 3])

            let out = try await Restart.perform(try Restart.Options.parse(["next"]), environment: env, usage: X.noUsage)
            #expect(out.email == Self.eb && out.alias == "next" && out.status == .requested)
        }
    }

    /// Whether `next` is ambiguous depends on the account the session runs as, not on
    /// agy's slot (another session may have switched it).
    @Test func ambiguityCountsFromTheSessionsOwnAccount() async throws {
        try await Sandbox.run { sb in
            // Saved A, B, C; agy's slot says A; the session runs as B.
            try X.accountsSaved(sb, Self.ea, Self.eb, Self.ec)
            try X.session(sb, pid: 500, email: Self.eb, terminal: "t1", logged: ID.b)
            let env = [Sessions.supervisorEnvKey: "500"]
            let next = try Restart.Options.parse(["next"])
            let a = try #require(try Restart.ambiguousOther(next, environment: env))
            #expect(a.current == Self.eb)
            #expect(a.others.map(\.number) == [1, 3])
            #expect(a.others.map(\.account.email) == [Self.ea, Self.ec])
            // --json, or a target: never a list (perform decides, as before).
            #expect(try Restart.ambiguousOther(try Restart.Options.parse(["--json", "next"]), environment: env) == nil)
            #expect(try Restart.ambiguousOther(try Restart.Options.parse(["--terminal", "t1", "next"]), environment: env) == nil)
        }
        try await Sandbox.run { sb in
            // Saved A, B; the slot says A, but the session runs as D (not saved): both
            // A and B are other accounts.
            try X.accountsSaved(sb, Self.ea, Self.eb)
            try X.session(sb, pid: 500, email: Self.ed, terminal: "t1", logged: ID.b)
            let env = [Sessions.supervisorEnvKey: "500"]
            let a = try #require(try Restart.ambiguousOther(try Restart.Options.parse(["next"]), environment: env))
            #expect(a.current == Self.ed && a.others.map(\.account.email) == [Self.ea, Self.eb])
            // Without a supervisor, agy's slot is the session's account: one other.
            #expect(try Restart.ambiguousOther(try Restart.Options.parse(["next"]), environment: [:]) == nil)
        }
        try await Sandbox.run { sb in
            // Saved A, B; the slot says C (not saved), the session runs as B: only A is
            // another account, so `next` is A.
            try X.accountsSaved(sb, Self.ea, Self.eb)
            try sb.putStandard(Self.ec)
            try X.session(sb, pid: 500, email: Self.eb, terminal: "t1", logged: ID.b)
            let env = [Sessions.supervisorEnvKey: "500"]
            #expect(try Restart.ambiguousOther(try Restart.Options.parse(["next"]), environment: env) == nil)
            let out = try await Restart.perform(try Restart.Options.parse(["next"]), environment: env, usage: X.noUsage)
            #expect(out.email == Self.ea && out.status == .requested)
        }
    }
}
