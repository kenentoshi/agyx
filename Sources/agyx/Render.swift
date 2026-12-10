import AgyxCore
import Foundation

/// Basic ANSI colors only, so the terminal theme picks the shades and text stays
/// readable on light and dark backgrounds.
struct Palette {
    var on: Bool
    func wrap(_ code: String, _ s: String) -> String { on && !s.isEmpty ? "\u{1b}[\(code)m\(s)\u{1b}[0m" : s }
    func bold(_ s: String) -> String { wrap("1", s) }
    func dim(_ s: String) -> String { wrap("2", s) }
    func red(_ s: String) -> String { wrap("31", s) }
    func green(_ s: String) -> String { wrap("32", s) }
    func yellow(_ s: String) -> String { wrap("33", s) }
    func cyan(_ s: String) -> String { wrap("36", s) }
    func track(_ s: String) -> String { wrap("90", s) }

    func level(_ f: Double, _ s: String) -> String {
        f >= 0.5 ? green(s) : f >= 0.2 ? yellow(s) : red(s)
    }

    func bar(_ frac: Double, width: Int = 28) -> String {
        let f = min(max(frac, 0), 1)
        let halves = Int((f * Double(width) * 2).rounded())
        let full = halves / 2, half = halves % 2
        let rest = width - full - half
        guard on else { return "[" + String(repeating: "#", count: full + half) + String(repeating: ".", count: rest) + "]" }
        return level(f, String(repeating: "━", count: full) + (half == 1 ? "╸" : "")) + track(String(repeating: "━", count: rest))
    }
}

func colorEnabled(_ fd: Int32) -> Bool {
    let env = ProcessInfo.processInfo.environment
    if env["NO_COLOR"] != nil || env["TERM"] == "dumb" { return false }
    return isatty(fd) == 1
}

func pad(_ s: String, _ w: Int) -> String { s.count >= w ? s : s + String(repeating: " ", count: w - s.count) }

func render(accounts: [Account], results: [UsageResult], current: String?, p: Palette) {
    let groupW = results.flatMap(\.groups).map(\.shortName.count).max() ?? 0
    let winW = results.flatMap(\.groups).flatMap(\.buckets).map(\.window.count).max() ?? 0
    for (i, r) in results.enumerated() {
        if i > 0 { print() }
        let active = r.email.caseInsensitiveCompare(current ?? "") == .orderedSame
        var head = " " + (active ? p.green("●") : p.dim("○")) + " " + p.bold(r.email)
        var meta: [String] = []
        if let a = accounts[i].alias { meta.append(p.cyan(a)) }
        if let t = r.tier { meta.append(t) }
        if !meta.isEmpty { head += "  " + meta.joined(separator: p.dim(" · ")) }
        if active { head += "  " + p.green("active") }
        print(head)
        if let e = r.error, r.groups.isEmpty {
            print("   " + p.red("✗ " + e))
            continue
        }
        for g in r.groups {
            for (j, b) in g.buckets.enumerated() {
                let pct = String(format: "%3.0f%%", b.remaining * 100)
                let reset = b.remaining >= 1 ? "full" : b.resetDate.map { "resets in " + Durations.short(until: $0) } ?? ""
                print("   \(pad(j == 0 ? g.shortName : "", groupW))  \(p.dim(pad(b.window, winW)))  \(p.bar(b.remaining)) \(p.level(b.remaining, pct))  \(p.dim(reset))")
            }
        }
    }
}

/// One-line activity indicator on stderr.
final class Spinner: @unchecked Sendable {
    let message: String
    private var thread: Thread?
    private let lock = NSLock()
    private var running = false

    init(message: String) { self.message = message }

    func start() {
        guard colorEnabled(STDERR_FILENO) else { return }
        running = true
        let t = Thread { [self] in
            let frames = Array("⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏")
            var i = 0
            while lock.withLock({ running }) {
                FileHandle.standardError.write(Data("\r\u{1b}[2K \u{1b}[36m\(frames[i % frames.count])\u{1b}[0m \(message)".utf8))
                i += 1
                Thread.sleep(forTimeInterval: 0.08)
            }
            FileHandle.standardError.write(Data("\r\u{1b}[2K".utf8))
        }
        thread = t
        t.start()
    }

    func stop() {
        guard thread != nil else { return }
        lock.withLock { running = false }
        while thread?.isFinished == false { Thread.sleep(forTimeInterval: 0.01) }
    }
}
