import Darwin
import Foundation
import Testing
@testable import AgyxCore

/// Third round of `agyx restart`: a restart needs a supervisor whose identity can be
/// checked again (its start time) and an agy that still runs, and `--pid/--terminal`
/// needs a supervisor of this agyx (protocol 2). `agyx ps` still lists every session.
/// Sandboxed like `ExternalRestartTests`: no real agy, keychain item or process is
/// looked at.
@Suite(.serialized)
struct ExternalRestartR3Tests {
    typealias X = ExternalRestartTests
    typealias ID = ExternalRestartTests.ID
    static let ea = X.ea, eb = X.eb

    static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Every way to ask for a restart: from inside the session, and from outside it by
    /// pid and by terminal.
    enum Caller: CaseIterable {
        case inside, byPid, byTerminal

        func args(_ selector: String) -> [String] {
            switch self {
            case .inside: [selector]
            case .byPid: ["--pid", "500", "--now", selector]
            case .byTerminal: ["--terminal", "t1", "--now", selector]
            }
        }

        var environment: [String: String] {
            switch self {
            case .inside: [Sessions.supervisorEnvKey: "500", "ANTIGRAVITY_CONVERSATION_ID": ID.caller]
            case .byPid, .byTerminal: [:]
            }
        }
    }

    static let selectors = ["best", eb]

    /// `best` finds B; anything else must not ask for quota at all.
    static func usage(_ asked: CallCounter) -> @Sendable ([String]) async -> [UsageResult] {
        { _ in
            asked.hit()
            return [X.q(Self.ea, 1, 1), X.q(Self.eb, 0.5, 0.5)]
        }
    }

    /// Asks for a restart that must fail before anything is done: no quota check, no
    /// keychain write, agy's sign-in as it was, no request, no signal. Returns the error.
    static func refusedOutright(_ sb: Sandbox, _ caller: Caller, _ selector: String,
                                sourceLocation: SourceLocation = #_sourceLocation) async -> String {
        let before = sb.snapshot()
        let attempts = sb.keychain.attempts
        let asked = CallCounter()
        let note = "\(caller) \(selector)"
        let e = await #expect(throws: AgyxError.self, "\(note)", sourceLocation: sourceLocation) {
            try await Restart.perform(try Restart.Options.parse(caller.args(selector)),
                                      environment: caller.environment, usage: usage(asked))
        }
        let text = e?.description ?? ""
        #expect(text.contains("nothing was switched or restarted"), "\(note): \(text)", sourceLocation: sourceLocation)
        #expect(asked.count == 0, "\(note)", sourceLocation: sourceLocation)
        #expect(sb.keychain.attempts == attempts, "\(note)", sourceLocation: sourceLocation)
        #expect(sb.snapshot() == before, "\(note)", sourceLocation: sourceLocation)
        #expect(!exists(Sessions.requestURL(500)), "\(note)", sourceLocation: sourceLocation)
        #expect(sb.processes.sent.isEmpty, "\(note)", sourceLocation: sourceLocation)
        return text
    }

    /// `agyx ps --json`'s entry for supervisor 500.
    static func psEntry() throws -> [String: Any]? {
        let json = try JSONSerialization.jsonObject(with: Data(JSONOutput.string(Sessions.list()).utf8)) as? [[String: Any]]
        return json?.first { $0["pid"] as? Int == 500 }
    }

    /// The record of a supervisor 500 written by an agyx before protocol 2: no
    /// `protocolVersion` key.
    static func writeOlderRecord(child: Int32 = 501) throws {
        let json = #"{"pid":500,"child":\#(child),"email":"\#(Self.ea)","cwd":"/w","hcTerminalId":"t1"}"#
        try FileManager.default.createDirectory(at: Sessions.runDir, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: Sessions.infoURL(500))
    }

    // MARK: 1. the supervisor's identity must be checkable

    /// The supervisor's start time cannot be read from the first look on. Its pid could
    /// be reused without anyone noticing, so no restart is ever asked of it: refused at
    /// once, by account and by `best`, from inside and from outside. `agyx ps` still
    /// lists it.
    @Test func supervisorWithoutAStartTimeIsListedButNeverRestarted() async throws {
        for caller in Caller.allCases {
            for selector in Self.selectors {
                try await Sandbox.run { sb in
                    try X.accountsSaved(sb, Self.ea, Self.eb)
                    try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
                    sb.processes.set(500, .alive, started: nil)

                    let text = await Self.refusedOutright(sb, caller, selector)
                    #expect(text.contains("cannot verify process identity for the agyx supervisor in terminal t1 (pid 500)"),
                            "\(caller) \(selector): \(text)")

                    let list = Sessions.list()
                    #expect(list.map(\.pid) == [500] && list[0].hcTerminalId == "t1" && list[0].child == 501)
                    #expect(list[0].conversationId == ID.b && list[0].externalRestartSupported)
                    #expect(try Self.psEntry()?["externalRestartSupported"] as? Bool == true)
                }
            }
        }
    }

    /// Every supervisor state × every agy state when `agyx restart` first finds the
    /// session. A stamp is taken only of a supervisor whose start time is read and is
    /// no later than its record was written (one second's slack), running an agy.
    @Test func stampNeedsACheckableSupervisorAndARunningAgy() async throws {
        enum Supervisor: CaseIterable { case startedBefore, startedWithinSlack, startedAfterRecord, unreadable, recordGone }
        enum Child: CaseIterable { case aliveWithStart, aliveNoStart, gone, unreachable, between }
        func expected(_ s: Supervisor, _ c: Child) -> String? {
            switch s {
            case .unreadable: return "cannot verify process identity"
            case .startedAfterRecord: return "its pid was reused"
            case .recordGone: return "has ended"
            case .startedBefore, .startedWithinSlack: break
            }
            switch c {
            case .between: return "already restarting"
            case .gone, .unreachable: return "agy (pid 501) in the session in terminal t1 (pid 500) is no longer running"
            case .aliveWithStart, .aliveNoStart: return nil
            }
        }
        var checked = 0
        for s in Supervisor.allCases {
            for c in Child.allCases {
                try await Sandbox.run { sb in
                    let info = RunInfo(pid: 500, child: c == .between ? 0 : 501, email: Self.ea, cwd: "/w",
                                       hcTerminalId: "t1", protocolVersion: RunInfo.currentProtocolVersion)
                    try Sessions.write(info)
                    let written = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 3600)
                    try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: Sessions.infoURL(500).path)
                    let started: Date? = switch s {
                    case .startedBefore, .recordGone: written.addingTimeInterval(-60)
                    case .startedWithinSlack: written.addingTimeInterval(0.5)
                    case .startedAfterRecord: written.addingTimeInterval(1.5)
                    case .unreadable: nil
                    }
                    sb.processes.set(500, .alive, started: started)
                    if s == .recordGone { try FileManager.default.removeItem(at: Sessions.infoURL(500)) }
                    let childStarted = written.addingTimeInterval(-10)
                    switch c {
                    case .aliveWithStart: sb.processes.set(501, .alive, started: childStarted)
                    case .aliveNoStart: sb.processes.set(501, .alive)
                    case .unreachable: sb.processes.set(501, .unreachable(errno: EPERM))
                    case .gone, .between: break
                    }

                    if let want = expected(s, c) {
                        let e = #expect(throws: AgyxError.self, "\(s) × \(c)") { try Sessions.stamp(info) }
                        #expect(e?.description.contains(want) == true, "\(s) × \(c): \(e?.description ?? "")")
                    } else {
                        let stamp = try Sessions.stamp(info)
                        #expect(stamp.pid == 500 && stamp.supervisorStarted == started && stamp.child == 501, "\(s) × \(c)")
                        #expect(stamp.childStarted == (c == .aliveWithStart ? childStarted : nil), "\(s) × \(c)")
                        #expect(stamp.label == "terminal t1 (pid 500)")
                    }
                    #expect(sb.processes.sent.isEmpty && !Self.exists(Sessions.requestURL(500)), "\(s) × \(c)")
                    checked += 1
                }
            }
        }
        #expect(checked == 25)
    }

    /// Every change while `agyx restart` waits × whether agy's start time was read at
    /// first. The quota-check recheck (`verifyIdle`) and the one under the run lock
    /// (`submit`) agree: they let the session through only while the same supervisor
    /// (same, non-empty start time) runs the same agy, which still runs (and, when its
    /// start time was read, still started then). A refused `submit` writes and signals
    /// nothing.
    @Test func everyRecheckNeedsTheSameSupervisorAndARunningAgy() async throws {
        enum Change: CaseIterable {
            case none, agyGone, agyUnreachable, agyPidReused, agyStartUnreadable
            case supervisorStartUnreadable, supervisorPidReused, supervisorGone, agyRestarted, restarting
        }
        func expected(_ change: Change, childStartKnown: Bool) -> String? {
            switch change {
            case .none: return nil
            case .agyGone, .agyUnreachable: return "is no longer running"
            case .agyPidReused, .agyStartUnreadable: return childStartKnown ? "is no longer running" : nil
            case .supervisorStartUnreadable, .supervisorPidReused: return "its pid was reused"
            case .supervisorGone: return "has ended"
            case .agyRestarted: return "restarted meanwhile"
            case .restarting: return "already restarting"
            }
        }
        var checked = 0
        for childStartKnown in [true, false] {
            for change in Change.allCases {
                try await Sandbox.run { sb in
                    let note = "\(change), agy start \(childStartKnown ? "known" : "unknown")"
                    try X.session(sb, pid: 500, email: Self.ea, terminal: "t1")
                    let supervisorStarted = try #require(sb.processes.startTime(of: 500))
                    if childStartKnown { sb.processes.set(501, .alive, started: Date().addingTimeInterval(-30)) }
                    let stamp = try Sessions.stamp(try #require(Sessions.liveInfo(pid: 500)))
                    #expect((stamp.childStarted != nil) == childStartKnown, "\(note)")

                    switch change {
                    case .none: break
                    case .agyGone: sb.processes.set(501, .gone)
                    case .agyUnreachable: sb.processes.set(501, .unreachable(errno: EPERM))
                    case .agyPidReused: sb.processes.set(501, .alive, started: Date())
                    case .agyStartUnreadable: sb.processes.set(501, .alive, started: nil)
                    case .supervisorStartUnreadable: sb.processes.set(500, .alive, started: nil)
                    case .supervisorPidReused: sb.processes.set(500, .alive, started: supervisorStarted.addingTimeInterval(-5))
                    case .supervisorGone: sb.processes.set(500, .gone)
                    case .agyRestarted:
                        sb.processes.set(502, .alive)
                        try Sessions.write(RunInfo(pid: 500, child: 502, email: Self.ea, cwd: "/w", hcTerminalId: "t1",
                                                   protocolVersion: RunInfo.currentProtocolVersion))
                    case .restarting:
                        try Sessions.write(RunInfo(pid: 500, child: 0, email: Self.ea, cwd: "/w", hcTerminalId: "t1",
                                                   protocolVersion: RunInfo.currentProtocolVersion))
                    }

                    if let want = expected(change, childStartKnown: childStartKnown) {
                        let idle = #expect(throws: AgyxError.self, "\(note)") { try Sessions.verifyIdle(stamp) }
                        #expect(idle?.description.contains(want) == true, "\(note): \(idle?.description ?? "")")
                        let submit = #expect(throws: AgyxError.self, "\(note)") {
                            try Sessions.submit(email: Self.eb, conversation: nil, delay: 0, to: stamp)
                        }
                        #expect(submit?.description.contains(want) == true, "\(note): \(submit?.description ?? "")")
                        #expect(!Self.exists(Sessions.requestURL(500)) && sb.processes.sent.isEmpty, "\(note)")
                    } else {
                        #expect(try Sessions.verifyIdle(stamp).child == 501, "\(note)")
                        let r = try Sessions.submit(email: Self.eb, conversation: nil, delay: 0, to: stamp)
                        #expect(r.expectedChild == 501 && Sessions.readRequest(for: 500) == r, "\(note)")
                        #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)], "\(note)")
                    }
                    checked += 1
                }
            }
        }
        #expect(checked == 20)
    }

    // MARK: 2. agyx restart from outside needs a supervisor of this agyx

    /// The upgrade gap: an older `agyx start` keeps showing agy 501 while it switches
    /// (501 has exited). From outside it is refused before the switch, as an older
    /// supervisor; from inside, because 501 no longer runs. Nothing is switched,
    /// written or signalled, and nothing is left for the older supervisor to carry out
    /// when its next agy exits. `agyx ps` still lists it, as not restartable from outside.
    @Test func olderSupervisorBetweenTwoAgyIsNeverAsked() async throws {
        for caller in Caller.allCases {
            for selector in Self.selectors {
                try await Sandbox.run { sb in
                    try X.accountsSaved(sb, Self.ea, Self.eb)
                    try Self.writeOlderRecord()
                    sb.processes.set(500, .alive, started: Date().addingTimeInterval(-60))

                    let text = await Self.refusedOutright(sb, caller, selector)
                    let want = caller == .inside ? "agy (pid 501) in the session in terminal t1 (pid 500) is no longer running"
                        : "the session in terminal t1 (pid 500) uses an older agyx supervisor"
                    #expect(text.contains(want), "\(caller) \(selector): \(text)")

                    let list = Sessions.list()
                    #expect(list.map(\.pid) == [500] && list[0].child == 501 && !list[0].externalRestartSupported)
                    #expect(try Self.psEntry()?["externalRestartSupported"] as? Bool == false)
                }
            }
        }
        // The same gap opening after the session was stamped: both rechecks refuse.
        try await Sandbox.run { sb in
            try Self.writeOlderRecord()
            sb.processes.set(500, .alive, started: Date().addingTimeInterval(-60))
            sb.processes.set(501, .alive)
            let stamp = try Sessions.stamp(try #require(Sessions.liveInfo(pid: 500)))
            sb.processes.set(501, .gone)
            #expect(throws: AgyxError.self) { try Sessions.verifyIdle(stamp) }
            #expect(throws: AgyxError.self) { try Sessions.submit(email: Self.eb, conversation: nil, delay: 0, to: stamp) }
            #expect(!Self.exists(Sessions.requestURL(500)) && sb.processes.sent.isEmpty)
        }
    }

    /// An older supervisor whose agy runs: refused from outside before the switch, with
    /// what to do about it; from inside it restarts as before.
    @Test func olderSupervisorIsRefusedFromOutsideOnly() async throws {
        for caller in [Caller.byPid, .byTerminal] {
            for selector in Self.selectors {
                try await Sandbox.run { sb in
                    try X.accountsSaved(sb, Self.ea, Self.eb)
                    try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b, protocolVersion: nil)
                    let text = await Self.refusedOutright(sb, caller, selector)
                    #expect(text.contains("the session in terminal t1 (pid 500) uses an older agyx supervisor; restart it once with the updated `agyx start` to enable external restarts"),
                            "\(caller) \(selector): \(text)")
                }
            }
        }
        try await Sandbox.run { sb in
            try X.accountsSaved(sb, Self.ea, Self.eb)
            try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b, protocolVersion: nil)
            let out = try await Restart.perform(try Restart.Options.parse(Caller.inside.args(Self.eb)),
                                                environment: Caller.inside.environment, usage: X.noUsage)
            #expect(out.status == .requested && out.conversationId == ID.caller)
            #expect(X.pending(500) == RestartRequest(email: Self.eb, conversation: ID.caller, delay: nil, expectedChild: 501))
            #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
        }
    }

    // MARK: 3. agy stops while agyx restart waits

    /// A supervisor of this agyx whose agy exits (or whose agy pid is reused) during the
    /// quota check: refused before the switch, nothing done. During the switch: the
    /// switch stands, nothing is written or signalled, and the error says the account
    /// is switched, why the session was not restarted, and the switch's own warning.
    @Test func agyThatStopsWhileWaitingIsNeverSignalled() async throws {
        enum When: CaseIterable { case quotaCheck, switching }
        enum How: CaseIterable { case exits, pidReused }
        for caller in [Caller.byPid, .byTerminal] {
            for when in When.allCases {
                for how in How.allCases {
                    try await Sandbox.run { sb in
                        let note = "\(caller) \(when) \(how)"
                        try X.accountsSaved(sb, Self.ea, Self.eb)
                        try sb.putUnifiedSession(Self.ea)
                        sb.keychain.inject(.delete, service: Store.agyService, account: Store.agyUnifiedAccount)
                        try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
                        sb.processes.set(501, .alive, started: Date().addingTimeInterval(-30))
                        let stop: @Sendable () -> Void = {
                            switch how {
                            case .exits: sb.processes.set(501, .gone)
                            case .pidReused: sb.processes.set(501, .alive, started: Date())
                            }
                        }
                        let before = sb.snapshot()
                        let attempts = sb.keychain.attempts
                        let asked = CallCounter()
                        let usage: @Sendable ([String]) async -> [UsageResult] = { _ in
                            asked.hit()
                            stop()
                            return [X.q(Self.ea, 1, 1), X.q(Self.eb, 0.5, 0.5)]
                        }
                        if when == .switching {
                            Store.freshTokenOverride = { email in
                                stop()
                                return Sandbox.token("fresh-\(email)")
                            }
                        }
                        let selector = when == .quotaCheck ? "best" : Self.eb
                        let e = await #expect(throws: AgyxError.self, "\(note)") {
                            try await Restart.perform(try Restart.Options.parse(caller.args(selector)),
                                                      environment: [:], usage: usage)
                        }
                        let text = e?.description ?? ""
                        #expect(text.contains("agy (pid 501) in the session in terminal t1 (pid 500) is no longer running"),
                                "\(note): \(text)")
                        #expect(!Self.exists(Sessions.requestURL(500)) && sb.processes.sent.isEmpty, "\(note)")
                        switch when {
                        case .quotaCheck:
                            #expect(asked.count == 1, "\(note)")
                            #expect(text.contains("nothing was switched or restarted"), "\(note): \(text)")
                            #expect(sb.keychain.attempts == attempts && sb.snapshot() == before, "\(note)")
                        case .switching:
                            #expect(asked.count == 0, "\(note)")
                            #expect(text.contains("agy is switched to \(Self.eb) for new sessions, but the session in terminal t1 (pid 500) was not restarted"),
                                    "\(note): \(text)")
                            #expect(text.contains("agy now starts as \(Self.eb), but"), "\(note): \(text)")
                            #expect(text.contains("\(Store.agyService)/\(Store.agyUnifiedAccount)"), "\(note): \(text)")
                            #expect(Store.slotEmail() == Self.eb && Store.pinned() == Self.eb, "\(note)")
                        }
                    }
                }
            }
        }
    }

    // MARK: 4. a supervisor of this agyx

    /// Protocol 2, agy running: `agyx ps` says it can be restarted from outside, and it
    /// is, by pid and by terminal, by account and by `best`.
    @Test func currentSupervisorRestartsFromOutside() async throws {
        for caller in [Caller.byPid, .byTerminal] {
            for selector in Self.selectors {
                try await Sandbox.run { sb in
                    let note = "\(caller) \(selector)"
                    try X.accountsSaved(sb, Self.ea, Self.eb)
                    let info = try X.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
                    #expect(info.protocolVersion == 2 && info.supportsExternalRestart)
                    sb.processes.set(501, .alive, started: Date().addingTimeInterval(-30))
                    #expect(Sessions.list().map(\.externalRestartSupported) == [true], "\(note)")
                    #expect(try Self.psEntry()?["externalRestartSupported"] as? Bool == true, "\(note)")

                    let asked = CallCounter()
                    let out = try await Restart.perform(try Restart.Options.parse(caller.args(selector)),
                                                        environment: [:], usage: Self.usage(asked))
                    #expect(asked.count == (selector == "best" ? 1 : 0), "\(note)")
                    #expect(out.status == .requested && out.email == Self.eb && out.pid == 500, "\(note)")
                    #expect(out.hcTerminalId == "t1" && out.conversationId == ID.b && out.warning == nil, "\(note)")
                    #expect(X.pending(500) == RestartRequest(email: Self.eb, conversation: ID.b, delay: 0, expectedChild: 501),
                            "\(note)")
                    #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)], "\(note)")
                    #expect(Store.slotEmail() == Self.eb, "\(note)")
                }
            }
        }
    }

    // MARK: 5. AGYX_SUPERVISOR whose pid was reused

    /// From inside, AGYX_SUPERVISOR names supervisor 500 (record written an hour ago,
    /// agy 501 running). Gone (no record, or its process exited): no supervisor, only
    /// the account is switched. Its pid reused by a process started after the record:
    /// refused before anything is done, by account and by `best`, and when asking which
    /// other account; never downgraded to switching the account alone.
    @Test func ownSupervisorWhosePidWasReusedIsRefusedNotSwitchedOnly() async throws {
        enum Supervisor: CaseIterable { case recordMissing, exited, pidReused }
        var checked = 0
        for s in Supervisor.allCases {
            for selector in Self.selectors {
                try await Sandbox.run { sb in
                    let note = "\(s) \(selector)"
                    try X.accountsSaved(sb, Self.ea, Self.eb)
                    try Sessions.write(RunInfo(pid: 500, child: 501, email: Self.ea, cwd: "/w", hcTerminalId: "t1",
                                               protocolVersion: RunInfo.currentProtocolVersion))
                    let written = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 3600)
                    try FileManager.default.setAttributes([.modificationDate: written], ofItemAtPath: Sessions.infoURL(500).path)
                    sb.processes.set(501, .alive)
                    switch s {
                    case .recordMissing: try FileManager.default.removeItem(at: Sessions.infoURL(500))
                    case .exited: sb.processes.set(500, .gone)
                    case .pidReused: sb.processes.set(500, .alive, started: Date())
                    }
                    #expect(Store.slotEmail() == Self.ea, "\(note)")

                    if s == .pidReused {
                        let text = await Self.refusedOutright(sb, .inside, selector)
                        #expect(text.contains("pid 500 is no longer the session in terminal t1 (pid 500): it ended and its pid was reused"),
                                "\(note): \(text)")
                        #expect(Store.slotEmail() == Self.ea, "\(note)")
                        let e = #expect(throws: AgyxError.self, "\(note)") {
                            try Restart.ambiguousOther(try Restart.Options.parse(["next"]), environment: Caller.inside.environment)
                        }
                        #expect(e?.description.contains("its pid was reused") == true, "\(note): \(e?.description ?? "")")
                        #expect(Self.exists(Sessions.infoURL(500)) && Sessions.list().isEmpty, "\(note)")
                    } else {
                        let asked = CallCounter()
                        let out = try await Restart.perform(try Restart.Options.parse(Caller.inside.args(selector)),
                                                            environment: Caller.inside.environment, usage: Self.usage(asked))
                        #expect(asked.count == (selector == "best" ? 1 : 0), "\(note)")
                        #expect(out.status == .switchedOnly && out.email == Self.eb && out.pid == nil, "\(note)")
                        #expect(out.conversationId == ID.caller && Store.slotEmail() == Self.eb, "\(note)")
                        #expect(!Self.exists(Sessions.requestURL(500)) && sb.processes.sent.isEmpty, "\(note)")
                    }
                    checked += 1
                }
            }
        }
        #expect(checked == 6)
    }
}
