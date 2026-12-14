import AgyxCore
import AppKit
import Foundation

let usageText = """
agyx: switch the account agy signs in with

Usage:
  agyx add [--alias NAME] [--hint EMAIL] [--no-browser]
                                 sign in a Google account in the browser and save it
                                 (--no-browser: only print the link, to open it in any browser)
  agyx import [--alias NAME]     save the account agy is signed in with right now
  agyx ls [--json]               list saved accounts (* = agy's current account)
  agyx usage [ACCOUNT…] [--json] quota left for every account (or some)
  agyx use ACCOUNT               make ACCOUNT agy's account for the next launch
  agyx run ACCOUNT [AGY ARGS]    switch to ACCOUNT and start agy right away
  agyx ACCOUNT [AGY ARGS]        same as run
  agyx start [AGY ARGS]          start agy as the current account (alias agy to this)
  agyx ps [--json]               running agy sessions started by agyx start: pid,
                                 Herdr terminal, account and current conversation
  agyx restart ACCOUNT [--delay S | --now] [--force] [--json]
                                 inside an agy session: switch and restart agy on
                                 the same conversation (needs agy started by agyx)
  agyx restart ACCOUNT --terminal ID | --pid PID [--now] [--force] [--json]
                                 from outside: do the same for the session in that
                                 Herdr terminal (HC_TERMINAL_ID) or supervisor pid
                                 (see 'agyx ps'); --now restarts without waiting
  agyx alias ACCOUNT NAME        set a short name for an account
  agyx rm ACCOUNT                forget an account
  agyx setup-agy                 let agy's agent run agyx outside its sandbox without asking

ACCOUNT is a number from 'agyx ls', an alias, an email, a unique prefix, 'next'
(the account after the one agy uses now), or, for restart, 'best' (the other
account with the most 5-hour, then weekly, quota left; never one that is used up).

Running agy sessions keep their own account but write their refreshed token back to
agy's keychain item about once an hour. The Agyx menu bar app puts the chosen
account back when that happens; without it, prefer 'agyx ACCOUNT' over 'use'.

"""

struct Exit: Error { var code: Int32 }

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write(Data("agyx: \(msg)\n".utf8))
    exit(1)
}

func flagValue(_ args: inout [String], _ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { fail("\(name) needs a value") }
    let v = args[i + 1]
    args.removeSubrange(i...i + 1)
    return v
}

func cmdLs() throws {
    let accs = try Store.accounts()
    let cur = Store.slotEmail()
    if accs.isEmpty {
        print("no accounts yet; run `agyx add` or `agyx import`")
        if let cur { print("agy is currently signed in as \(cur)") }
        return
    }
    let w = accs.map(\.email.count).max() ?? 0
    for (i, a) in accs.enumerated() {
        let mark = a.email.caseInsensitiveCompare(cur ?? "") == .orderedSame ? "*" : " "
        print("\(mark) \(i + 1)  \(a.email.padding(toLength: w, withPad: " ", startingAt: 0))  \(a.alias ?? "")")
    }
    if let cur, !accs.contains(where: { $0.email.caseInsensitiveCompare(cur) == .orderedSame }) {
        print("agy is currently signed in as \(cur) (not saved; `agyx import` to add it)")
    }
}

func cmdPs(json: Bool) throws {
    let sessions = Sessions.list()
    if json {
        print(try JSONOutput.string(sessions))
        return
    }
    guard !sessions.isEmpty else {
        print("no agy sessions started by `agyx start` are running")
        return
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let rows = [["PID", "TERMINAL", "ACCOUNT", "CONVERSATION", "CWD"]] + sessions.map { s in
        let account = s.email.map { e in s.alias.map { "\(e) (\($0))" } ?? e } ?? "-"
        let cwd = s.cwd == home || s.cwd.hasPrefix(home + "/") ? "~" + s.cwd.dropFirst(home.count) : s.cwd
        return [String(s.pid), s.hcTerminalId ?? "-", account, s.conversationId ?? "-", cwd]
    }
    let widths = (0..<5).map { c in rows.map { $0[c].count }.max() ?? 0 }
    for r in rows {
        let line = r.enumerated().map { c, v in c == r.count - 1 ? v : pad(v, widths[c]) }.joined(separator: "  ")
        print(line)
    }
}

func cmdUsage(_ selectors: [String], json: Bool) async throws {
    var accs = try Store.accounts()
    if !selectors.isEmpty {
        let all = accs
        accs = try selectors.map { all[try Store.find($0, in: all)] }
    }
    guard !accs.isEmpty else { throw AgyxError.notFound("no accounts yet; run `agyx add` or `agyx import`") }
    let spin = Spinner(message: "checking \(accs.count) account(s)…")
    spin.start()
    let results = await API.usage(for: accs.map(\.email))
    spin.stop()
    if json {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .withoutEscapingSlashes]
        print(String(decoding: try enc.encode(results), as: UTF8.self))
        return
    }
    print()
    render(accounts: accs, results: results, current: Store.slotEmail(), p: Palette(on: colorEnabled(STDOUT_FILENO)))
    print()
}

func cmdRun(_ selector: String, _ agyArgs: [String]) async throws -> Never {
    let a = try Store.account(selector)
    if let w = try await Store.switchTo(email: a.email).warning { Supervisor.warn(w) }
    FileHandle.standardError.write(Data("agyx: starting agy as \(a.email)\n".utf8))
    await Supervisor.run(agyArgs: agyArgs)
}

func main() async {
    var args = Array(CommandLine.arguments.dropFirst())
    do {
        guard let cmd = args.first else { return try cmdLs() }
        args.removeFirst()
        switch cmd {
        case "-h", "--help", "help":
            print(usageText, terminator: "")
        case "setup-agy":
            let added = try AgySettings.allowAgyx()
            print(added.isEmpty ? "agy already allows agyx" : "added to \(AgySettings.url.path): \(added.joined(separator: ", "))")
        case "-v", "--version", "version":
            print("agyx \(AgyxVersion.string)")
        case "add", "login":
            let alias = flagValue(&args, "--alias")
            let hint = flagValue(&args, "--hint")
            let noBrowser = args.contains("--no-browser")
            let (email, token) = try await OAuth.signIn(hint: hint) { url in
                if noBrowser {
                    FileHandle.standardError.write(Data("Open this link in the browser you want to sign in with:\n\(url.absoluteString)\nWaiting for sign-in (Ctrl-C to cancel)…\n".utf8))
                } else {
                    FileHandle.standardError.write(Data("Opening the default browser to sign in. To use another browser, open this link there:\n\(url.absoluteString)\nWaiting for sign-in (Ctrl-C to cancel)…\n".utf8))
                    NSWorkspace.shared.open(url)
                }
            }
            try Store.saveToken(token, for: email)
            try Store.upsert(email: email, alias: alias)
            print("saved \(email)")
        case "import":
            let email = try Store.importSlot(alias: flagValue(&args, "--alias"))
            print("saved \(email) (shares agy's refresh token: signing out inside agy may invalidate it; `agyx add` gets an independent one)")
        case "ls", "list":
            let json = args.contains("--json")
            guard args.allSatisfy({ $0 == "--json" }) else { fail("usage: agyx ls [--json]") }
            if json {
                print(try JSONOutput.string(AccountListing(accounts: try Store.accounts(), current: Store.slotEmail())))
            } else {
                try cmdLs()
            }
        case "usage", "quota":
            let json = args.contains("--json")
            try await cmdUsage(args.filter { $0 != "--json" }, json: json)
        case "use", "switch":
            guard args.count == 1 else { fail("usage: agyx use ACCOUNT") }
            let a = try Store.account(args[0])
            let outcome = try await Store.switchTo(email: a.email)
            print("agy will start as \(a.email)")
            if let w = outcome.warning { Supervisor.warn(w) }
        case "run":
            guard let sel = args.first else { fail("usage: agyx run ACCOUNT [AGY ARGS]") }
            try await cmdRun(sel, Array(args.dropFirst()))
        case "start":
            await Supervisor.run(agyArgs: args)
        case "restart":
            try await Supervisor.requestRestart(try Restart.Options.parse(args))
        case "ps":
            let json = args.contains("--json")
            guard args.allSatisfy({ $0 == "--json" }) else { fail("usage: agyx ps [--json]") }
            try cmdPs(json: json)
        case "_refresh":
            // Debug: force a token refresh (and client discovery) for an account.
            guard args.count == 1 else { fail("usage: agyx _refresh ACCOUNT") }
            let a = try Store.account(args[0])
            var t = try Store.token(for: a.email)
            t.expiry = Date(timeIntervalSince1970: 1)
            try Store.saveToken(t, for: a.email)
            let n = try await OAuth.freshToken(for: a.email)
            print("refreshed \(a.email), expires \(n.expiry.map(RFC3339.format) ?? "?")")
        case "alias":
            guard args.count == 2 else { fail("usage: agyx alias ACCOUNT NAME") }
            try Store.setAlias(args[1], for: try Store.account(args[0]).email)
        case "rm", "remove":
            guard args.count == 1 else { fail("usage: agyx rm ACCOUNT") }
            let a = try Store.account(args[0])
            try Store.remove(email: a.email)
            print("removed \(a.email) (agy's own credential was not touched)")
        default:
            if cmd.hasPrefix("-") { fail("unknown flag \(cmd) (see agyx help)") }
            _ = try Store.account(cmd)
            try await cmdRun(cmd, args)
        }
    } catch {
        fail("\(error)")
    }
}

await main()
