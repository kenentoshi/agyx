import Foundation

public enum Agy {
    /// Locates the agy binary. GUI apps get a minimal PATH, so common install
    /// locations are checked as well.
    public static func path() throws -> String {
        let fm = FileManager.default
        var dirs = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        let home = fm.homeDirectoryForCurrentUser.path
        dirs += ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        for d in dirs where !d.isEmpty {
            let p = (d as NSString).appendingPathComponent("agy")
            if fm.isExecutableFile(atPath: p) { return p }
        }
        throw AgyxError.notFound("agy not found in PATH or ~/.local/bin")
    }

    /// agy's version, used in the User-Agent the quota API expects.
    public static let version: String = {
        guard let p = try? path() else { return "1.5.27" }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: p)
        proc.arguments = ["--version"]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = FileHandle.nullDevice
        guard (try? proc.run()) != nil else { return "1.5.27" }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let v = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return v.isEmpty || v.contains(" ") ? "1.5.27" : v
    }()

    public static var userAgent: String {
        #if arch(arm64)
        let arch = "arm64"
        #else
        let arch = "amd64"
        #endif
        return "antigravity/cli/\(version) (aidev_client; os_type=darwin; arch=\(arch); auth_method=consumer)"
    }
}
