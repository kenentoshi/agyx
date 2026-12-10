import Foundation

/// agy's own settings (`~/.gemini/antigravity-cli/settings.json`).
public enum AgySettings {
    public static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/settings.json")
    }

    /// Rules that let agy's agent run agyx outside the terminal sandbox without asking:
    /// agyx needs the keychain, ~/.config/agyx and to signal agy, which the sandbox blocks.
    public static let allowRules = [
        "command(agyx)",
        "command(/Applications/Agyx.app/Contents/MacOS/agyx)",
    ]

    /// Adds `allowRules` to `permissions.allow`, keeping everything else. Returns the
    /// rules it added (empty when they were all there). Does nothing without agy's settings.
    @discardableResult
    public static func allowAgyx() throws -> [String] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        guard var root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AgyxError.failed("\(url.path) is not a JSON object")
        }
        var permissions = root["permissions"] as? [String: Any] ?? [:]
        var allow = permissions["allow"] as? [String] ?? []
        let missing = allowRules.filter { !allow.contains($0) }
        guard !missing.isEmpty else { return [] }
        allow += missing
        permissions["allow"] = allow
        root["permissions"] = permissions
        var out = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .withoutEscapingSlashes])
        out.append(0x0A)
        try out.write(to: url, options: .atomic)
        return missing
    }
}
