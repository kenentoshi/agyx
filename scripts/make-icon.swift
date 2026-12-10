// Renders Agyx's app icon (an original design: account rows with quota bars on a
// blue-violet gradient) into an .iconset and converts it to AppIcon.icns.
//
//   xcrun swift scripts/make-icon.swift Resources/AppIcon.icns
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.icns"

func draw(size px: Int) -> Data {
    let s = CGFloat(px) / 1024
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: s, y: s)

    // Standard macOS icon grid: 824pt body centered in 1024, continuous corners.
    let body = NSRect(x: 100, y: 100, width: 824, height: 824)
    let shape = NSBezierPath(roundedRect: body, xRadius: 185, yRadius: 185)

    // Drop shadow under the body.
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = 28
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.set()
    NSColor(srgbRed: 0.33, green: 0.36, blue: 0.95, alpha: 1).setFill()
    shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    // Background gradient: sky blue at the top left to violet at the bottom right.
    NSGraphicsContext.saveGraphicsState()
    shape.addClip()
    NSGradient(colors: [
        NSColor(srgbRed: 0.30, green: 0.62, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 0.36, green: 0.40, blue: 0.98, alpha: 1),
        NSColor(srgbRed: 0.56, green: 0.30, blue: 0.93, alpha: 1),
    ])!.draw(in: body, angle: -55)
    // Soft light from the top.
    NSGradient(colors: [NSColor.white.withAlphaComponent(0.22), NSColor.white.withAlphaComponent(0)])!
        .draw(in: NSRect(x: body.minX, y: body.midY, width: body.width, height: body.height / 2), angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    // Three account rows: avatar dot + quota bar of a different length.
    let fills: [CGFloat] = [0.92, 0.6, 0.3]
    // Same meaning as in the app: plenty, getting low, nearly gone.
    let colors = [
        NSColor(srgbRed: 0.40, green: 0.92, blue: 0.62, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.78, blue: 0.36, alpha: 1),
        NSColor(srgbRed: 1.00, green: 0.47, blue: 0.47, alpha: 1),
    ]
    let rowH: CGFloat = 92, gap: CGFloat = 62
    let total = rowH * 3 + gap * 2
    var y = body.midY + total / 2 - rowH
    let dotX: CGFloat = 228, barX: CGFloat = 362, barW: CGFloat = 434
    for (i, f) in fills.enumerated() {
        let dotRect = NSRect(x: dotX, y: y, width: rowH, height: rowH)
        if i == 0 {
            // The account in use: a ring around its avatar.
            let ring = NSBezierPath(ovalIn: dotRect.insetBy(dx: -20, dy: -20))
            ring.lineWidth = 9
            NSColor.white.setStroke()
            ring.stroke()
        }
        NSColor.white.withAlphaComponent(i == 0 ? 1 : 0.82).setFill()
        NSBezierPath(ovalIn: dotRect).fill()
        let track = NSRect(x: barX, y: y + rowH / 2 - 26, width: barW, height: 52)
        NSColor.white.withAlphaComponent(0.26).setFill()
        NSBezierPath(roundedRect: track, xRadius: 26, yRadius: 26).fill()
        var fill = track
        fill.size.width = barW * f
        colors[i].setFill()
        NSBezierPath(roundedRect: fill, xRadius: 26, yRadius: 26).fill()
        y -= rowH + gap
    }

    // Thin inner edge highlight.
    NSColor.white.withAlphaComponent(0.18).setStroke()
    let edge = NSBezierPath(roundedRect: body.insetBy(dx: 2, dy: 2), xRadius: 183, yRadius: 183)
    edge.lineWidth = 3
    edge.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let iconset = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("AppIcon-\(getpid()).iconset")
try? fm.removeItem(at: iconset)
try! fm.createDirectory(at: iconset, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try! draw(size: base).write(to: iconset.appendingPathComponent("icon_\(base)x\(base).png"))
    try! draw(size: base * 2).write(to: iconset.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
try? fm.createDirectory(at: URL(fileURLWithPath: out).deletingLastPathComponent(), withIntermediateDirectories: true)
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", iconset.path, "-o", out]
try! p.run()
p.waitUntilExit()
try! draw(size: 1024).write(to: URL(fileURLWithPath: out).deletingPathExtension().appendingPathExtension("png"))
try? fm.removeItem(at: iconset)
print("wrote \(out)")
