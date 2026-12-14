import Darwin
import Foundation
import Testing
@testable import AgyxCore

/// External session discovery and hot restart: `agyx ps`, the conversation a running
/// agy is on, `best`, and `agyx restart --pid/--terminal`. Everything that touches
/// files runs in a `Sandbox` (temporary ~/.gemini and ~/.config/agyx, in-memory
/// keychain, `FakeProcesses`): no real agy, keychain item or process is looked at.
@Suite(.serialized)
struct ExternalRestartTests {
    enum ID {
        static let a = "11111111-aaaa-4aaa-8aaa-111111111111"
        static let b = "22222222-bbbb-4bbb-8bbb-222222222222"
        static let c = "33333333-cccc-4ccc-8ccc-333333333333"
        static let caller = "99999999-9999-4999-8999-999999999999"
    }

    static let ea = Acct.mail("alpha"), eb = Acct.mail("bravo"), ec = Acct.mail("charlie")

    /// A line as agy 1.5.30 writes it.
    static func line(_ kind: String, _ id: String) -> String {
        "I1214 16:08:53.151514     781 conversation_manager.go:1811] \(kind) conversation \(id)\n"
    }
    static func streaming(_ id: String) -> String { line("Streaming", id) }
    static func resuming(_ id: String) -> String { line("Resuming", id) }

    /// The local time agy names cli-<stamp>.log after.
    static func logDate(_ stamp: String) -> Date {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.date(from: stamp)!
    }

    // MARK: 1. the conversation in agy's log

    @Test func lastConversationInLog() {
        let cases: [(String, String, String?)] = [
            ("one conversation", Self.streaming(ID.a), ID.a),
            ("/resume to another one", Self.streaming(ID.a) + Self.resuming(ID.b) + Self.streaming(ID.b), ID.b),
            ("several switches, last wins", Self.streaming(ID.a) + Self.streaming(ID.b) + "noise\n" + Self.streaming(ID.c), ID.c),
            ("streaming outranks a later resuming", Self.streaming(ID.a) + Self.resuming(ID.b), ID.a),
            ("only resuming: the last one", Self.resuming(ID.a) + Self.resuming(ID.b), ID.b),
            ("empty", "", nil),
            ("no marker", "I1214 16:08:53 something else entirely\n", nil),
            ("uppercase id", Self.streaming(ID.a.uppercased()), ID.a.uppercased()),
            ("at the very end, no newline", "x] Streaming conversation \(ID.a)", ID.a),
            ("followed by punctuation", "x] Streaming conversation \(ID.a).\n", ID.a),
        ]
        for (name, log, want) in cases {
            #expect(ConversationResolver.lastConversation(in: Data(log.utf8)) == want, "\(name)")
        }
    }

    @Test func malformedIDsAreSkipped() {
        let bad = [
            "Streaming conversation not-a-uuid\n",
            "Streaming conversation \(ID.b)f\n",                          // 37 hex characters
            "Streaming conversation \(ID.b)-1\n",                         // longer token
            "Streaming conversation zzzzzzzz-zzzz-zzzz-zzzz-zzzzzzzzzzzz\n",
            "Streaming conversation 22222222_bbbb_4bbb_8bbb_222222222222\n",
            "Streaming conversation 2222222-bbbbb-4bbb-8bbb-222222222222\n",  // hyphen misplaced
            "Streaming conversation 2222",                                 // cut off
        ]
        for b in bad {
            #expect(ConversationResolver.lastConversation(in: Data((Self.streaming(ID.a) + b).utf8)) == ID.a, "\(b)")
            // No valid streaming id at all: the last valid resuming one.
            #expect(ConversationResolver.lastConversation(in: Data((Self.resuming(ID.c) + b).utf8)) == ID.c, "\(b)")
        }
        #expect(!ConversationResolver.isConversationID(""))
        #expect(ConversationResolver.isConversationID(ID.a))
    }

    @Test func fallsBackToTheConversationAgyWasStartedOn() async throws {
        try await Sandbox.run { sb in
            let started = Self.logDate("20261214_090000").addingTimeInterval(0.3)
            var info = RunInfo(pid: 300, child: 301, email: nil, cwd: "/", startedAt: started, conversation: ID.c)
            // No log directory at all.
            #expect(ConversationResolver.resolve(info) == ID.c)
            let dir = Sessions.logDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let log = dir.appendingPathComponent("cli-20261214_090000.log")
            sb.processes.setOpenFiles(301, [OpenFile(fd: 1, path: log.path, writable: true)])
            // An empty log (a new pane nothing was sent in yet).
            try sb.touch(log)
            #expect(ConversationResolver.logFile(of: 301, in: dir, processes: sb.processes) == log)
            #expect(ConversationResolver.resolve(info) == ID.c)
            // A log without any conversation.
            try sb.touch(log, "I1214 09:00:00.000001 1 main.go:1] starting\n")
            #expect(ConversationResolver.resolve(info) == ID.c)
            info.conversation = nil
            #expect(ConversationResolver.resolve(info) == nil)
            // Once the log names one, the log wins.
            try sb.touch(log, Self.streaming(ID.a))
            info.conversation = ID.c
            #expect(ConversationResolver.resolve(info) == ID.a)
            // Unreadable descriptors: the log named after the start time is not read.
            sb.processes.setOpenFiles(301, nil)
            #expect(ConversationResolver.logFile(of: 301, in: dir, processes: sb.processes) == nil)
            #expect(ConversationResolver.resolve(info) == ID.c)
            info.conversation = nil
            #expect(ConversationResolver.resolve(info) == nil)
            // No agy (between two): nothing is looked up.
            #expect(ConversationResolver.logFile(of: 0, in: dir, processes: sb.processes) == nil)
        }
    }

    /// Two agy started a second apart: the log each holds open for writing tells them
    /// apart; a log is never matched by the time stamp in its name.
    @Test func onlyTheLogTheChildHoldsOpenCounts() async throws {
        try await Sandbox.run { sb in
            let dir = Sessions.logDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let first = dir.appendingPathComponent("cli-20261214_101010.log")
            let second = dir.appendingPathComponent("cli-20261214_101011.log")
            try sb.touch(first, Self.streaming(ID.a))
            try sb.touch(second, Self.streaming(ID.b))
            let started = Self.logDate("20261214_101010").addingTimeInterval(0.4)
            let one = RunInfo(pid: 100, child: 101, email: nil, cwd: "/", startedAt: started)
            let two = RunInfo(pid: 200, child: 201, email: nil, cwd: "/", startedAt: started)

            // The kernel reports canonical paths (/private/var/... for /var/...).
            func real(_ u: URL) -> String { ConversationResolver.canonicalPath(u.path) }
            sb.processes.setOpenFiles(101, [OpenFile(fd: 1, path: real(first), writable: true),
                                            OpenFile(fd: 26, path: real(first), writable: false)])
            // agy also opens other agy processes' logs, read-only.
            sb.processes.setOpenFiles(201, [OpenFile(fd: 1, path: real(second), writable: true),
                                            OpenFile(fd: 2, path: real(second), writable: true),
                                            OpenFile(fd: 13, path: real(first), writable: false)])
            #expect(ConversationResolver.resolve(one) == ID.a)
            #expect(ConversationResolver.resolve(two) == ID.b)
            #expect(ConversationResolver.logFile(of: 201, in: dir, processes: sb.processes)?.path == real(second))

            // Only another agy's log, read-only, or a cli-*.log elsewhere: not its own,
            // and the log named after its start time is not read instead.
            let elsewhere = sb.root.appendingPathComponent("cli-20261214_101011.log")
            try sb.touch(elsewhere, Self.streaming(ID.c))
            sb.processes.setOpenFiles(201, [OpenFile(fd: 13, path: real(second), writable: false),
                                            OpenFile(fd: 1, path: real(elsewhere), writable: true)])
            #expect(ConversationResolver.resolve(two) == nil)
            // Descriptors that cannot be read, or none at all.
            sb.processes.setOpenFiles(201, nil)
            #expect(ConversationResolver.resolve(two) == nil)
            sb.processes.setOpenFiles(201, [])
            #expect(ConversationResolver.resolve(two) == nil)
        }
    }

    // MARK: 2. run records and agyx ps

    @Test func decodesRecordsOfAnOlderAgyx() throws {
        let old = #"{"pid":4242,"child":4243,"email":"\#(Self.ea)","cwd":"/w"}"#
        let info = try JSONDecoder().decode(RunInfo.self, from: Data(old.utf8))
        #expect(info == RunInfo(pid: 4242, child: 4243, email: Self.ea, cwd: "/w"))
        #expect(info.hcTerminalId == nil && info.startedAt == nil && info.conversation == nil)
        #expect(info.protocolVersion == nil && !info.supportsExternalRestart)
        for (json, version, supported) in [(#"{"pid":1,"child":2,"cwd":"/","protocolVersion":2}"#, 2, true),
                                           (#"{"pid":1,"child":2,"cwd":"/","protocolVersion":3}"#, 3, true),
                                           (#"{"pid":1,"child":2,"cwd":"/","protocolVersion":1}"#, 1, false),
                                           (#"{"pid":1,"child":2,"cwd":"/","protocolVersion":"2"}"#, nil, false)] as [(String, Int?, Bool)] {
            let r = try JSONDecoder().decode(RunInfo.self, from: Data(json.utf8))
            #expect(r.pid == 1 && r.protocolVersion == version && r.supportsExternalRestart == supported, "\(json)")
        }
        let noEmail = try JSONDecoder().decode(RunInfo.self, from: Data(#"{"pid":1,"child":2,"cwd":"/","hcTerminalId":""}"#.utf8))
        #expect(noEmail.email == nil && noEmail.hcTerminalId == nil)
        let oddStart = try JSONDecoder().decode(RunInfo.self, from: Data(#"{"pid":1,"child":2,"cwd":"/","startedAt":12345}"#.utf8))
        #expect(oddStart.pid == 1 && oddStart.startedAt == nil)

        // A full record survives a round trip, and an older agyx still reads it.
        let full = RunInfo(pid: 4242, child: 4243, email: Self.ea, cwd: "/w", hcTerminalId: "t3cx",
                           startedAt: Date(timeIntervalSince1970: 1_797_000_000.25), conversation: ID.a,
                           protocolVersion: RunInfo.currentProtocolVersion)
        let data = try JSONEncoder().encode(full)
        #expect(try JSONDecoder().decode(RunInfo.self, from: data) == full)
        struct OlderRunInfo: Codable { var pid: Int32; var child: Int32; var email: String?; var cwd: String }
        let older = try JSONDecoder().decode(OlderRunInfo.self, from: data)
        #expect(older.pid == 4242 && older.child == 4243 && older.email == Self.ea && older.cwd == "/w")
    }

    @Test func psListsLiveSessionsAndRemovesOnlyGoneOnes() async throws {
        try await Sandbox.run { sb in
            let fm = FileManager.default
            func record(_ pid: Int32, terminal: String? = nil) throws {
                try Sessions.write(RunInfo(pid: pid, child: pid + 1000, email: Self.ea, cwd: "/w", hcTerminalId: terminal))
            }
            func request(_ pid: Int32) throws {
                try JSONEncoder().encode(RestartRequest(email: Self.eb, conversation: nil, delay: nil))
                    .write(to: Sessions.requestURL(pid))
            }
            let earlier = Date().addingTimeInterval(-60)
            try record(101); try request(101)                         // gone (ESRCH)
            try record(102); try request(102)                         // EPERM
            sb.processes.set(102, .unreachable(errno: EPERM))
            try record(103)                                           // running
            sb.processes.set(103, .alive, started: earlier)
            try record(104)                                           // pid reused by a newer process
            sb.processes.set(104, .alive, started: Date().addingTimeInterval(3600))
            try record(108)                                           // running, start time unknown
            sb.processes.set(108, .alive)
            // Not records: a request alone, other names, bad content, a pid mismatch.
            try request(105); sb.processes.set(105, .alive)
            for name in ["notes.json", "abc.json", "-1.json", "0.json", "106.json.tmp"] {
                try sb.touch(Sessions.runDir.appendingPathComponent(name), "{}")
            }
            try sb.touch(Sessions.infoURL(106), "not json"); sb.processes.set(106, .alive)
            try JSONEncoder().encode(RunInfo(pid: 999, child: 1, email: nil, cwd: "/"))
                .write(to: Sessions.infoURL(107))
            sb.processes.set(107, .alive); sb.processes.set(999, .alive)

            #expect(Sessions.live().map(\.pid) == [103, 108])
            #expect(!fm.fileExists(atPath: Sessions.infoURL(101).path))
            #expect(!fm.fileExists(atPath: Sessions.requestURL(101).path))
            for kept in [Sessions.infoURL(102), Sessions.requestURL(102), Sessions.infoURL(104),
                         Sessions.requestURL(105), Sessions.infoURL(106), Sessions.infoURL(107),
                         Sessions.runDir.appendingPathComponent("notes.json")] {
                #expect(fm.fileExists(atPath: kept.path), "\(kept.lastPathComponent)")
            }
            #expect(Sessions.liveInfo(pid: 105) == nil)
            #expect(sb.processes.sent.isEmpty)
        }
    }

    @Test func psShowsAliasAndCurrentConversation() async throws {
        try await Sandbox.run { sb in
            #expect(Sessions.list().isEmpty)
            #expect(try JSONOutput.string(Sessions.list()) == "[]")
            try sb.saveAccount(Self.ea)
            try Store.setAlias("work", for: Self.ea)
            let started = Date(timeIntervalSince1970: 1_797_000_000.5)
            try Sessions.write(RunInfo(pid: 400, child: 401, email: Self.ea.uppercased(), cwd: "/w",
                                       hcTerminalId: "t3cx", startedAt: started, conversation: ID.a,
                                       protocolVersion: RunInfo.currentProtocolVersion))
            sb.processes.set(400, .alive)
            let log = Sessions.logDir.appendingPathComponent("cli-own.log")
            try FileManager.default.createDirectory(at: Sessions.logDir, withIntermediateDirectories: true)
            try sb.touch(log, Self.streaming(ID.a) + Self.streaming(ID.b))
            sb.processes.setOpenFiles(401, [OpenFile(fd: 1, path: log.path, writable: true)])
            try Sessions.write(RunInfo(pid: 402, child: 403, email: nil, cwd: "/x"))
            sb.processes.set(402, .alive)

            let list = Sessions.list()
            #expect(list == [
                Session(pid: 400, child: 401, email: Self.ea.uppercased(), alias: "work", hcTerminalId: "t3cx",
                        conversationId: ID.b, cwd: "/w", startedAt: started, externalRestartSupported: true),
                Session(pid: 402, child: 403, email: nil, alias: nil, hcTerminalId: nil,
                        conversationId: nil, cwd: "/x", startedAt: nil, externalRestartSupported: false),
            ])
            let json = try #require(JSONSerialization.jsonObject(with: Data(JSONOutput.string(list).utf8)) as? [[String: Any]])
            let keys: Set<String> = ["pid", "child", "email", "alias", "hcTerminalId", "conversationId", "cwd", "startedAt",
                                     "externalRestartSupported"]
            #expect(json.allSatisfy { Set($0.keys) == keys })
            #expect(json.map { $0["externalRestartSupported"] as? Bool } == [true, false])
            #expect(json[0]["conversationId"] as? String == ID.b)
            #expect((json[0]["startedAt"] as? String).flatMap(RFC3339.parse) == started)
            #expect(json[1]["alias"] is NSNull && json[1]["startedAt"] is NSNull && json[1]["hcTerminalId"] is NSNull)
        }
    }

    @Test func locatesSessionsByTerminalAndPid() async throws {
        try await Sandbox.run { sb in
            for (pid, terminal) in [(201, "t1"), (202, "t2"), (203, "t2"), (204, nil)] as [(Int32, String?)] {
                try Sessions.write(RunInfo(pid: pid, child: pid + 1000, email: nil, cwd: "/", hcTerminalId: terminal))
                sb.processes.set(pid, .alive)
            }
            try Sessions.write(RunInfo(pid: 205, child: 1205, email: nil, cwd: "/", hcTerminalId: "t5"))  // gone

            #expect(try Sessions.locate(.terminal("t1")).pid == 201)
            #expect(try Sessions.locate(.pid(204)).pid == 204)
            #expect(try Sessions.locate(.pidAndTerminal(pid: 203, terminal: "t2")).pid == 203)

            let missing = #expect(throws: AgyxError.self) { try Sessions.locate(.terminal("t9")) }
            #expect(missing?.description.contains("t9") == true)
            #expect(missing?.description.contains("agyx start") == true)
            #expect(throws: AgyxError.self) { try Sessions.locate(.terminal("t5")) }
            let several = #expect(throws: AgyxError.self) { try Sessions.locate(.terminal("t2")) }
            #expect(several?.description.contains("202, 203") == true)
            #expect(throws: AgyxError.self) { try Sessions.locate(.pid(299)) }
            #expect(throws: AgyxError.self) { try Sessions.locate(.pid(205)) }
            let mismatch = #expect(throws: AgyxError.self) { try Sessions.locate(.pidAndTerminal(pid: 201, terminal: "t2")) }
            #expect(mismatch?.description.contains("different sessions") == true)
            #expect(throws: AgyxError.self) { try Sessions.locate(.pidAndTerminal(pid: 204, terminal: "t1")) }
        }
    }

    @Test func conversationArgumentsAndRestartArguments() {
        let cases: [([String], String?)] = [
            (["--conversation=\(ID.a)"], ID.a),
            (["--conversation", ID.a], ID.a),
            (["-r", ID.a, "--model", "x"], ID.a),
            (["--resume=\(ID.a)"], ID.a),
            (["--resume", ID.a, "-r", ID.b], ID.b),
            (["-r", "--conversation=\(ID.b)"], ID.b),
            (["-r", "--model", "x"], nil),
            (["--conversation=bogus", "--conversation", "also-bogus"], nil),
            (["--model", ID.a], nil),
            ([], nil),
        ]
        for (args, want) in cases {
            #expect(Sessions.conversationArgument(args) == want, "\(args)")
        }
        #expect(Sessions.restartArguments(["--model", "x", "-r", ID.a, "-c", "-i", "hi", "--project=p"], conversation: ID.b)
                == ["--model", "x", "--conversation=\(ID.b)"])
        #expect(Sessions.restartArguments(["--conversation=\(ID.a)", "--yolo"], conversation: nil) == ["--yolo"])
    }

    @Test func accountListingJSON() throws {
        let listing = AccountListing(accounts: [Account(email: Self.ea, alias: "work", added: nil),
                                                Account(email: Self.eb, alias: nil, added: nil)],
                                     current: Self.eb.uppercased())
        let obj = try #require(JSONSerialization.jsonObject(with: Data(JSONOutput.string(listing).utf8)) as? [String: Any])
        #expect(obj["current"] as? String == Self.eb.uppercased())
        let accounts = try #require(obj["accounts"] as? [[String: Any]])
        #expect(accounts.count == 2)
        #expect(accounts[0]["index"] as? Int == 1 && accounts[0]["email"] as? String == Self.ea)
        #expect(accounts[0]["alias"] as? String == "work" && accounts[0]["current"] as? Bool == false)
        #expect(accounts[1]["index"] as? Int == 2 && accounts[1]["alias"] is NSNull && accounts[1]["current"] as? Bool == true)
        let emptyText = try JSONOutput.string(AccountListing(accounts: [], current: nil))
        #expect(emptyText.contains("\"accounts\" : []"))
        let empty = try #require(JSONSerialization.jsonObject(with: Data(emptyText.utf8)) as? [String: Any])
        #expect(empty["current"] is NSNull && (empty["accounts"] as? [Any])?.isEmpty == true)
        // Brackets and newlines inside values are left as they are.
        let tricky = Account(email: Self.ea, alias: "[\n]{ }", added: nil)
        let back = try #require(JSONSerialization.jsonObject(with: Data(JSONOutput.string(AccountListing(accounts: [tricky], current: nil)).utf8)) as? [String: Any])
        #expect((back["accounts"] as? [[String: Any]])?.first?["alias"] as? String == "[\n]{ }")
    }

    // MARK: 3. best

    static func quota(_ email: String, _ groups: [(String, [(String, Double)])]) -> UsageResult {
        let raw: [[String: Any]] = groups.map { name, buckets in
            ["displayName": name,
             "buckets": buckets.map { ["bucketId": "\(name)-\($0.0)", "window": $0.0, "remainingFraction": $0.1] }]
        }
        let decoded = try! JSONDecoder().decode([QuotaGroup].self, from: JSONSerialization.data(withJSONObject: raw))
        return UsageResult(email: email, tier: nil, groups: decoded, error: nil)
    }

    static func q(_ email: String, _ h5: Double, _ week: Double) -> UsageResult {
        quota(email, [("Gemini Models", [("5h", h5), ("weekly", week)])])
    }

    static func failed(_ email: String, _ error: String) -> UsageResult {
        UsageResult(email: email, tier: nil, groups: [], error: error)
    }

    static func accounts(_ emails: String...) -> [Account] { emails.map { Account(email: $0, alias: nil, added: nil) } }

    @Test func bestPicksByFiveHourThenWeeklyThenOrder() throws {
        let (a, b, c, d) = (Self.ea, Self.eb, Self.ec, Acct.mail("delta"))
        let cases: [(String, [Account], [UsageResult], String?, String)] = [
            ("never the session's account", Self.accounts(a, b), [Self.q(a, 1, 1), Self.q(b, 0.5, 0.5)], a, b),
            ("--force allows it", Self.accounts(a, b), [Self.q(a, 1, 1), Self.q(b, 0.5, 0.5)], nil, a),
            ("skips failed and used-up accounts", Self.accounts(a, b, c, d),
             [Self.q(a, 1, 1), Self.failed(b, "HTTP 401"),
              Self.quota(c, [("Gemini Models", [("5h", 0), ("weekly", 0.004)]), ("Claude", [("5h", 0)])]),
              Self.q(d, 0.1, 0.1)], a, d),
            ("5h first", Self.accounts(a, b, c), [Self.q(a, 1, 1), Self.q(b, 0.9, 0.2), Self.q(c, 0.5, 1)], a, b),
            ("weekly breaks a 5h tie", Self.accounts(a, b, c), [Self.q(a, 1, 1), Self.q(b, 0.8, 0.3), Self.q(c, 0.8, 0.6)], a, c),
            ("lowest breaks a 5h and weekly tie", Self.accounts(a, b, c),
             [Self.q(a, 1, 1), Self.quota(b, [("G", [("5h", 0.8), ("weekly", 0.6), ("daily", 0.1)])]), Self.q(c, 0.8, 0.6)], a, c),
            ("a full tie keeps the order", Self.accounts(a, b, c), [Self.q(a, 1, 1), Self.q(b, 0.7, 0.7), Self.q(c, 0.7, 0.7)], a, b),
            ("a full tie keeps the order (swapped)", Self.accounts(a, c, b), [Self.q(a, 1, 1), Self.q(b, 0.7, 0.7), Self.q(c, 0.7, 0.7)], a, c),
            ("no 5h bucket counts as its lowest", Self.accounts(a, b, c),
             [Self.quota(b, [("G", [("weekly", 0.4)])]), Self.q(c, 0.5, 0.1)], a, c),
            ("lowest 5h over all model groups", Self.accounts(a, b, c),
             [Self.quota(b, [("Gemini", [("5h", 1)]), ("Claude", [("5h", 0.1)])]),
              Self.quota(c, [("Gemini", [("5h", 0.5)]), ("Claude", [("5h", 0.5)])])], a, c),
            ("usage matched by email, any case", Self.accounts(a, b), [Self.q(b.uppercased(), 0.3, 0.3)], a, b),
            ("an unchecked account is skipped", Self.accounts(a, b, c), [Self.q(c, 0.2, 0.2)], a, c),
        ]
        for (name, accounts, usage, excluding, want) in cases {
            #expect(try BestAccount.pick(accounts: accounts, usage: usage, excluding: excluding).email == want, "\(name)")
        }
    }

    @Test func bestRefusesWhenNoOtherAccountHasQuota() {
        let (a, b, c) = (Self.ea, Self.eb, Self.ec)
        let usedUp = #expect(throws: AgyxError.self) {
            try BestAccount.pick(accounts: Self.accounts(a, b, c),
                                 usage: [Self.q(a, 1, 1), Self.q(b, 0, 0), Self.failed(c, "HTTP 429")], excluding: a)
        }
        let text = usedUp?.description ?? ""
        #expect(text.contains("no other account"))
        #expect(text.contains("\(a): in use by this session"))
        #expect(text.contains("\(b): no quota left"))
        #expect(text.contains("\(c): quota unknown: HTTP 429"))
        #expect(throws: AgyxError.self) {
            try BestAccount.pick(accounts: Self.accounts(a, b), usage: [Self.failed(a, "x"), Self.failed(b, "y")], excluding: nil)
        }
        let noGroups = #expect(throws: AgyxError.self) {
            try BestAccount.pick(accounts: Self.accounts(a, b), usage: [Self.quota(b, [])], excluding: a)
        }
        #expect(noGroups?.description.contains("no quota reported") == true)
        #expect(throws: AgyxError.self) { try BestAccount.pick(accounts: [], usage: [], excluding: nil) }
    }

    @Test func bestIsAKeywordUnlessAnAccountIsCalledThat() {
        let plain = [Account(email: Self.ea, alias: "work", added: nil), Account(email: Self.eb, alias: nil, added: nil)]
        #expect(AccountChoice.parse("best", accounts: plain) == .best)
        #expect(AccountChoice.parse("BEST", accounts: plain) == .best)
        #expect(AccountChoice.parse("next", accounts: plain) == .other)
        #expect(AccountChoice.parse("Other", accounts: plain) == .other)
        #expect(AccountChoice.parse("work", accounts: plain) == .named("work"))
        #expect(AccountChoice.parse("2", accounts: plain) == .named("2"))
        let named = [Account(email: Self.ea, alias: "Best", added: nil), Account(email: Self.eb, alias: "next", added: nil)]
        #expect(AccountChoice.parse("best", accounts: named) == .named("best"))
        #expect(AccountChoice.parse("NEXT", accounts: named) == .named("NEXT"))
    }

    // MARK: 4. agyx restart

    @Test func parsesRestartArguments() throws {
        let ok: [([String], Restart.Options)] = [
            (["b"], Restart.Options(selector: "b")),
            (["b", "--delay", "2.5", "--force"], Restart.Options(selector: "b", timing: .after(seconds: 2.5), force: true)),
            (["--delay", "0", "b"], Restart.Options(selector: "b", timing: .now)),
            (["--terminal", "t3cx", "--now", "--json", "best"],
             Restart.Options(selector: "best", target: .terminal("t3cx"), timing: .now, json: true)),
            (["--pid", "4242", "b"], Restart.Options(selector: "b", target: .pid(4242))),
            (["--pid", "4242", "--terminal", "t1", "b"],
             Restart.Options(selector: "b", target: .pidAndTerminal(pid: 4242, terminal: "t1"))),
            (["--delay", "3.5", "b"], Restart.Options(selector: "b", timing: .after(seconds: 3.5))),
            (["--delay", "86400", "b"], Restart.Options(selector: "b", timing: .after(seconds: 86_400))),
        ]
        for (args, want) in ok {
            #expect(try Restart.Options.parse(args) == want, "\(args)")
        }
        #expect(Restart.Timing.now.delay == 0 && Restart.Timing.afterReply.delay == nil)

        let bad: [([String], String)] = [
            (["--now", "--delay", "3", "b"], "--now and --delay"),
            (["--pid", "abc", "b"], "--pid"),
            (["--pid", "0", "b"], "--pid"),
            (["b", "--pid"], "needs a value"),
            (["--delay", "x", "b"], "--delay"),
            (["--delay", "-1", "b"], "--delay"),
            (["--delay", "nan", "b"], "--delay"),
            // Finite, but too long to wait (and past Int: printing it would trap).
            (["--delay", "1e20", "b"], "from 0 to 86400"),
            (["--delay", "1e308", "b"], "from 0 to 86400"),
            (["--delay", "86401", "b"], "from 0 to 86400"),
            (["--delay", "86400.6", "b"], "from 0 to 86400"),
            (["--delay", "inf", "b"], "from 0 to 86400"),
            (["--terminal", "", "b"], "--terminal"),
            (["--pid", "1", "--pid", "2", "b"], "more than once"),
            (["--bogus", "b"], "unknown flag"),
            ([], "usage"),
            (["a", "b"], "usage"),
        ]
        for (args, message) in bad {
            let e = #expect(throws: AgyxError.self, "\(args)") { try Restart.Options.parse(args) }
            #expect(e?.description.contains(message) == true, "\(args): \(e?.description ?? "")")
        }
    }

    /// An `agyx start` session: its record (as this agyx's supervisor writes it, unless
    /// `protocolVersion` says otherwise), a live supervisor, and agy's log naming
    /// `logged` held open by the child.
    @discardableResult
    static func session(_ sb: Sandbox, pid: Int32, email: String?, terminal: String?,
                        conversation: String? = nil, logged: String? = nil,
                        protocolVersion: Int? = RunInfo.currentProtocolVersion) throws -> RunInfo {
        let info = RunInfo(pid: pid, child: pid + 1, email: email, cwd: "/w", hcTerminalId: terminal,
                           startedAt: Date(), conversation: conversation, protocolVersion: protocolVersion)
        try Sessions.write(info)
        sb.processes.set(pid, .alive, started: Date().addingTimeInterval(-60))
        sb.processes.set(pid + 1, .alive)
        if let logged {
            try FileManager.default.createDirectory(at: Sessions.logDir, withIntermediateDirectories: true)
            let log = Sessions.logDir.appendingPathComponent("cli-child-\(pid + 1).log")
            try sb.touch(log, Self.streaming(logged))
            sb.processes.setOpenFiles(pid + 1, [OpenFile(fd: 1, path: log.path, writable: true)])
        }
        return info
    }

    /// The request waiting for supervisor `pid`, with its id (checked to be a UUID) left out.
    static func pending(_ pid: Int32) -> RestartRequest? {
        guard var r = Sessions.readRequest(for: pid) else { return nil }
        #expect(r.requestId.flatMap(UUID.init(uuidString:)) != nil, "request id \(r.requestId ?? "nil")")
        r.requestId = nil
        return r
    }

    static func accountsSaved(_ sb: Sandbox, _ emails: String...) throws {
        Store.freshTokenOverride = { Sandbox.token("fresh-\($0)") }
        for e in emails { try sb.saveAccount(e) }
        try sb.putStandard(emails[0])
    }

    static let noUsage: @Sendable ([String]) async -> [UsageResult] = { _ in
        Issue.record("quota was checked without `best`")
        return []
    }

    @Test func externalRestartUsesTheTargetsConversationNotTheCallers() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            // The caller runs in another agyx session: its supervisor and conversation are not the target's.
            try Self.session(sb, pid: 700, email: Self.ea, terminal: "t-caller", logged: ID.c)
            try Self.session(sb, pid: 500, email: Self.ea, terminal: "t1", conversation: ID.a, logged: ID.b)
            let env = [Sessions.supervisorEnvKey: "700", "ANTIGRAVITY_CONVERSATION_ID": ID.caller]

            let out = try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", "--json", Self.eb]),
                                                environment: env, usage: Self.noUsage)
            #expect(out.status == .requested && out.restarted)
            #expect(out.email == Self.eb && out.pid == 500 && out.hcTerminalId == "t1" && out.conversationId == ID.b)
            #expect(Self.pending(500) == RestartRequest(email: Self.eb, conversation: ID.b, delay: 0, expectedChild: 501))
            #expect(Sessions.readRequest(for: 700) == nil)
            #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
            #expect(Store.slotEmail() == Self.eb)

            let obj = try #require(JSONSerialization.jsonObject(with: Data(JSONOutput.string(out).utf8)) as? [String: Any])
            #expect(Set(obj.keys) == ["status", "email", "alias", "pid", "hcTerminalId", "conversationId", "restarted", "warning"])
            #expect(obj["restarted"] as? Bool == true && obj["status"] as? String == "requested")
            #expect(obj["conversationId"] as? String == ID.b && obj["pid"] as? Int == 500)
            #expect(obj["alias"] is NSNull && obj["warning"] is NSNull)
        }
    }

    @Test func externalRestartByPidFallsBackToTheStartConversation() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            try Store.setAlias("spare", for: Self.eb)
            // agy has not logged a conversation; it was started on ID.a.
            try Self.session(sb, pid: 500, email: Self.ea, terminal: nil, conversation: ID.a)
            let env = ["ANTIGRAVITY_CONVERSATION_ID": ID.caller]
            let out = try await Restart.perform(try Restart.Options.parse(["--pid", "500", "spare"]),
                                                environment: env, usage: Self.noUsage)
            #expect(out.status == .requested && out.alias == "spare" && out.hcTerminalId == nil)
            // Without --now the supervisor waits for agy's reply, as before.
            #expect(Self.pending(500) == RestartRequest(email: Self.eb, conversation: ID.a, delay: nil, expectedChild: 501))
            #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
        }
    }

    @Test func sameAccountIsLeftAloneUnlessForced() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            try Self.session(sb, pid: 500, email: Self.eb.uppercased(), terminal: "t1", logged: ID.b)
            let before = sb.snapshot()
            let attempts = sb.keychain.attempts

            let out = try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", Self.eb]),
                                                environment: [:], usage: Self.noUsage)
            #expect(out.status == .alreadyRunning && !out.restarted && out.pid == 500)
            #expect(!FileManager.default.fileExists(atPath: Sessions.requestURL(500).path))
            #expect(sb.processes.sent.isEmpty)
            #expect(sb.snapshot() == before)
            #expect(sb.keychain.attempts == attempts)

            let forced = try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", "--force", Self.eb]),
                                                   environment: [:], usage: Self.noUsage)
            #expect(forced.status == .requested)
            #expect(Self.pending(500) == RestartRequest(email: Self.eb, conversation: ID.b, delay: 0, expectedChild: 501))
            #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
        }
    }

    @Test func bestExcludesTheTargetSessionsAccount() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb, Self.ec)
            // agy's slot says ea, but the target session runs as eb.
            try Self.session(sb, pid: 500, email: Self.eb, terminal: "t1", logged: ID.b)
            let asked = CallCounter()
            let usage: @Sendable ([String]) async -> [UsageResult] = { emails in
                asked.hit()
                #expect(emails == [Self.ea, Self.eb, Self.ec])
                return [Self.q(Self.ea, 0.9, 0.9), Self.q(Self.eb, 1, 1), Self.q(Self.ec, 0.5, 0.5)]
            }
            let out = try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", "BEST"]),
                                                environment: [:], usage: usage)
            #expect(asked.count == 1)
            #expect(out.email == Self.ea && out.status == .requested)
            #expect(Sessions.readRequest(for: 500)?.email == Self.ea)

            // The supervisor dropped that request (a restart under way is never replaced).
            try FileManager.default.removeItem(at: Sessions.requestURL(500))
            // --force lets the session's own account win.
            let forced = try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", "--force", "best"]),
                                                   environment: [:], usage: usage)
            #expect(forced.email == Self.eb && forced.status == .requested)
        }
    }

    @Test func bestWithNothingLeftChangesNothing() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb, Self.ec)
            try Self.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
            let before = sb.snapshot()
            let usage: @Sendable ([String]) async -> [UsageResult] = { _ in
                [Self.q(Self.ea, 1, 1), Self.q(Self.eb, 0, 0), Self.failed(Self.ec, "HTTP 429")]
            }
            await #expect(throws: AgyxError.self) {
                try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", "best"]),
                                          environment: [:], usage: usage)
            }
            #expect(sb.snapshot() == before)
            #expect(!FileManager.default.fileExists(atPath: Sessions.requestURL(500).path))
            #expect(sb.processes.sent.isEmpty)
        }
    }

    @Test func unknownTargetChangesNothing() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            try Self.session(sb, pid: 500, email: Self.ea, terminal: "t1")
            let before = sb.snapshot()
            for args in [["--terminal", "t9", Self.eb], ["--pid", "600", Self.eb], ["--pid", "500", "--terminal", "t2", Self.eb]] {
                await #expect(throws: AgyxError.self, "\(args)") {
                    try await Restart.perform(try Restart.Options.parse(args), environment: [:], usage: Self.noUsage)
                }
            }
            #expect(sb.snapshot() == before)
            #expect(sb.processes.sent.isEmpty)
        }
    }

    @Test func undeliverableRequestIsRemoved() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            try Self.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
            sb.processes.refuseSignals()
            await #expect(throws: AgyxError.self) {
                try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", Self.eb]),
                                          environment: [:], usage: Self.noUsage)
            }
            #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
            #expect(!FileManager.default.fileExists(atPath: Sessions.requestURL(500).path))
        }
    }

    @Test func nextFromOutsideIsTheSessionsOneOtherAccount() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            try Self.session(sb, pid: 500, email: Self.eb, terminal: "t1", logged: ID.b)
            // agy's slot says ea, but "next" is about the session, which runs as eb.
            let out = try await Restart.perform(try Restart.Options.parse(["--terminal", "t1", "--now", "next"]),
                                                environment: [:], usage: Self.noUsage)
            #expect(out.email == Self.ea && out.status == .requested)

            try sb.saveAccount(Self.ec)
            try Self.session(sb, pid: 600, email: Self.ea, terminal: "t2", logged: ID.c)
            let e = await #expect(throws: AgyxError.self) {
                try await Restart.perform(try Restart.Options.parse(["--terminal", "t2", "--now", "next"]),
                                          environment: [:], usage: Self.noUsage)
            }
            #expect(e?.description.contains("best") == true)
            #expect(Sessions.readRequest(for: 600) == nil)
        }
    }

    // MARK: from inside the session (unchanged behaviour)

    @Test func restartFromInsideUsesItsOwnConversation() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            try Self.session(sb, pid: 500, email: Self.ea, terminal: "t1", logged: ID.b)
            let env = [Sessions.supervisorEnvKey: "500", "ANTIGRAVITY_CONVERSATION_ID": ID.caller]
            let out = try await Restart.perform(try Restart.Options.parse([Self.eb]), environment: env, usage: Self.noUsage)
            #expect(out.status == .requested && out.conversationId == ID.caller)
            #expect(Self.pending(500) == RestartRequest(email: Self.eb, conversation: ID.caller, delay: nil, expectedChild: 501))
            #expect(sb.processes.sent == [.init(signal: SIGUSR1, pid: 500)])
        }
    }

    @Test func restartFromAnUnsupervisedSessionOnlySwitches() async throws {
        try await Sandbox.run { sb in
            try Self.accountsSaved(sb, Self.ea, Self.eb)
            // A stale AGYX_SUPERVISOR whose process is gone counts as no supervisor.
            let env = [Sessions.supervisorEnvKey: "800", "ANTIGRAVITY_CONVERSATION_ID": ID.caller]
            let out = try await Restart.perform(try Restart.Options.parse([Self.eb]), environment: env, usage: Self.noUsage)
            #expect(out.status == .switchedOnly && !out.restarted && out.pid == nil)
            #expect(out.conversationId == ID.caller)
            #expect(Store.slotEmail() == Self.eb)
            #expect(sb.processes.sent.isEmpty)
        }
    }
}
