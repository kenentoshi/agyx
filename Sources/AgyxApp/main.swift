import AppKit

let app = NSApplication.shared
let delegate = AppDelegate()

// Debug: `AgyxApp --render-preview DIR` writes the panel as PNGs (light and dark) and exits.
if let i = CommandLine.arguments.firstIndex(of: "--render-preview"), i + 1 < CommandLine.arguments.count {
    let dir = URL(fileURLWithPath: CommandLine.arguments[i + 1])
    app.setActivationPolicy(.prohibited)
    Task { @MainActor in
        await delegate.renderPreview(to: dir, signingIn: CommandLine.arguments.contains("--signing-in"))
        exit(0)
    }
    app.run()
}

app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
