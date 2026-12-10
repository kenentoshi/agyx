import AgyxCore
import AppKit

/// Quota bars for one account. Drawn with semantic colors so it follows light and
/// dark appearance.
final class UsageView: NSView {
    private let rowH: CGFloat = 19
    private let groupGap: CGFloat = 5

    var result: UsageResult? { didSet { resize(); needsDisplay = true } }
    var loading = false { didSet { resize(); needsDisplay = true } }

    override var isFlipped: Bool { true }

    init(width: CGFloat) {
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 20))
        resize()
    }

    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { frame.size }

    private var rows: [(group: String?, bucket: QuotaBucket, gapBefore: Bool)] {
        var out: [(String?, QuotaBucket, Bool)] = []
        for (gi, g) in (result?.groups ?? []).enumerated() {
            for (bi, b) in g.buckets.enumerated() {
                out.append((bi == 0 ? g.shortName : nil, b, gi > 0 && bi == 0))
            }
        }
        return out
    }

    private func resize() {
        let r = rows
        let h = r.isEmpty ? 18 : CGFloat(r.count) * rowH + CGFloat(r.filter(\.gapBefore).count) * groupGap
        setFrameSize(NSSize(width: frame.width, height: h))
        invalidateIntrinsicContentSize()
    }

    static func windowLabel(_ w: String) -> String {
        switch w {
        case "weekly": return "Week"
        default: return w
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let small = NSFont.systemFont(ofSize: 11)
        let secondary: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: NSColor.secondaryLabelColor]
        let tertiary: [NSAttributedString.Key: Any] = [.font: small, .foregroundColor: NSColor.tertiaryLabelColor]
        let r = rows
        if r.isEmpty {
            var attrs = secondary
            let text: String
            if let e = result?.error {
                text = e
                attrs[.foregroundColor] = NSColor.systemRed
            } else {
                text = loading || result == nil ? "Loading…" : "No quota data"
            }
            let para = NSMutableParagraphStyle()
            para.lineBreakMode = .byTruncatingTail
            attrs[.paragraphStyle] = para
            (text as NSString).draw(in: NSRect(x: 0, y: 1, width: bounds.width, height: 16), withAttributes: attrs)
            return
        }

        let w = bounds.width
        let resetX = w - 46
        let pctRight = resetX - 8
        let barX: CGFloat = 112
        let barW = pctRight - 40 - barX

        let groupAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.labelColor]
        let pctFont = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold)
        var y: CGFloat = 0
        for row in r {
            if row.gapBefore { y += groupGap }
            let b = row.bucket
            if let g = row.group {
                (g as NSString).draw(at: NSPoint(x: 0, y: y + 2), withAttributes: groupAttrs)
            }
            (Self.windowLabel(b.window) as NSString).draw(at: NSPoint(x: 76, y: y + 2), withAttributes: secondary)

            let barRect = NSRect(x: barX, y: y + 7, width: barW, height: 6)
            NSColor.quaternaryLabelColor.setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 3, yRadius: 3).fill()
            let f = min(max(b.remaining, 0), 1)
            if f > 0 {
                var fill = barRect
                fill.size.width = max(6, barRect.width * f)
                Self.levelColor(f).setFill()
                NSBezierPath(roundedRect: fill, xRadius: 3, yRadius: 3).fill()
            }

            let pct = String(format: "%.0f%%", f * 100) as NSString
            let pa: [NSAttributedString.Key: Any] = [.font: pctFont, .foregroundColor: f < 0.2 ? NSColor.systemRed : NSColor.labelColor]
            pct.draw(at: NSPoint(x: pctRight - pct.size(withAttributes: pa).width, y: y + 2), withAttributes: pa)

            let reset = f >= 1 ? "" : b.resetDate.map { Durations.short(until: $0) } ?? ""
            (reset as NSString).draw(at: NSPoint(x: resetX, y: y + 2), withAttributes: tertiary)
            y += rowH
        }
    }

    static func levelColor(_ f: Double) -> NSColor {
        f >= 0.5 ? .systemGreen : f >= 0.2 ? .systemOrange : .systemRed
    }
}
