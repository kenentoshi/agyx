import Darwin
import Foundation

/// Finds the conversation a running agy is on, from agy's own log.
///
/// agy (1.5.30) logs `Streaming conversation <id>` whenever it opens a conversation
/// (a new one, a resumed one, or one picked with /resume) and `Resuming conversation
/// <id>` when it resumes one, to ~/.gemini/antigravity-cli/log/cli-YYYYMMDD_HHMMSS.log.
public enum ConversationResolver {
    /// The conversation `info`'s agy shows now: the last one its log names, else the
    /// one it was started on (nil for a new conversation nothing was sent in yet).
    public static func resolve(_ info: RunInfo, logDir: URL = Sessions.logDir,
                               processes: any ProcessProbe = Sessions.processes) -> String? {
        if let log = logFile(for: info, in: logDir, processes: processes), let id = lastConversation(inLogAt: log) {
            return id
        }
        return info.conversation
    }

    /// agy's log for `info`'s child: the cli-*.log in `dir` it holds open for writing.
    /// When its open files cannot be read, or hold no such log, the log named after
    /// the child's start time.
    ///
    /// Only a log open for writing counts: agy also opens other agy processes' logs,
    /// read-only.
    public static func logFile(for info: RunInfo, in dir: URL, processes: any ProcessProbe) -> URL? {
        if let files = processes.openFiles(of: info.child), let own = ownLog(files, in: dir) {
            return own
        }
        return info.startedAt.flatMap { logFile(startedAt: $0, in: dir) }
    }

    static func ownLog(_ files: [OpenFile], in dir: URL) -> URL? {
        let wanted = canonicalPath(dir.path)
        return files
            .filter { f in
                let url = URL(fileURLWithPath: f.path)
                let name = url.lastPathComponent
                return f.writable && name.hasPrefix("cli-") && name.hasSuffix(".log")
                    && canonicalPath(url.deletingLastPathComponent().path) == wanted
            }
            .min { $0.fd < $1.fd }
            .map { URL(fileURLWithPath: $0.path) }
    }

    /// realpath(3): the kernel reports /private/var/... for /var/..., for example.
    static func canonicalPath(_ path: String) -> String {
        guard let p = realpath(path, nil) else { return (path as NSString).standardizingPath }
        defer { free(p) }
        return String(cString: p)
    }

    /// agy names its log after its start time; the first one created at or after
    /// `startedAt` (a second early allowed, half a minute late at most).
    public static func logFile(startedAt: Date, in dir: URL) -> URL? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "'cli-'yyyyMMdd_HHmmss'.log'"
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        let hits = names.compactMap { n -> (Date, String)? in
            guard let d = f.date(from: n), d >= startedAt.addingTimeInterval(-1),
                  d <= startedAt.addingTimeInterval(30) else { return nil }
            return (d, n)
        }
        return hits.min { $0.0 < $1.0 }.map { dir.appendingPathComponent($0.1) }
    }

    public static func lastConversation(inLogAt url: URL) -> String? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        return lastConversation(in: data)
    }

    /// The id of the last `Streaming conversation <id>`, else of the last
    /// `Resuming conversation <id>`. Anything but a well-formed id is skipped.
    public static func lastConversation(in log: Data) -> String? {
        for marker in ["Streaming conversation ", "Resuming conversation "] {
            if let id = lastID(after: Data(marker.utf8), in: log) { return id }
        }
        return nil
    }

    static func lastID(after marker: Data, in log: Data) -> String? {
        var end = log.endIndex
        while let r = log.range(of: marker, options: .backwards, in: log.startIndex..<end) {
            let start = r.upperBound
            if log.endIndex - start >= idLength {
                let stop = start + idLength
                let id = log[start..<stop]
                if isConversationID(id), stop == log.endIndex || !isWordByte(log[stop]) {
                    return String(decoding: id, as: UTF8.self)
                }
            }
            end = r.lowerBound
        }
        return nil
    }

    static let idLength = 36

    /// 8-4-4-4-12 hex digits.
    public static func isConversationID(_ s: String) -> Bool { isConversationID(Array(s.utf8)) }

    static func isConversationID<C: Collection>(_ bytes: C) -> Bool where C.Element == UInt8 {
        guard bytes.count == idLength else { return false }
        for (i, b) in bytes.enumerated() {
            if [8, 13, 18, 23].contains(i) {
                guard b == UInt8(ascii: "-") else { return false }
            } else {
                guard isHex(b) else { return false }
            }
        }
        return true
    }

    static func isHex(_ b: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(b)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(b)
    }

    /// A byte that would make the id part of a longer token.
    static func isWordByte(_ b: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(b)
            || (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(b)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(b)
            || b == UInt8(ascii: "-") || b == UInt8(ascii: "_")
    }
}
