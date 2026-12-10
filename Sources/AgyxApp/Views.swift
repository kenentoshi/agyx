import AgyxCore
import AppKit

/// Emails as shown in the UI: masked unless the user turned that off.
@MainActor
func shown(_ email: String) -> String {
    (UserDefaults.standard.object(forKey: "hideEmails") as? Bool ?? true) ? maskEmail(email) : email
}

enum Layout {
    static let width: CGFloat = 380
    static let outer: CGFloat = 12
    static let cardPad: CGFloat = 12
    static var usageWidth: CGFloat { width - outer * 2 - cardPad * 2 }
}

@MainActor func label(_ s: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
    let t = NSTextField(labelWithString: s)
    t.font = .systemFont(ofSize: size, weight: weight)
    t.textColor = color
    t.lineBreakMode = .byTruncatingTail
    t.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return t
}

/// The installed Antigravity app's icon, read at runtime.
@MainActor
func antigravityIcon() -> NSImage {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity")
        ?? (FileManager.default.fileExists(atPath: "/Applications/Antigravity.app") ? URL(fileURLWithPath: "/Applications/Antigravity.app") : nil) {
        return NSWorkspace.shared.icon(forFile: url.path)
    }
    return NSImage(systemSymbolName: "a.circle.fill", accessibilityDescription: "Antigravity") ?? NSImage()
}

/// Round profile photo, or initials on a color derived from the email.
final class AvatarView: NSView {
    var image: NSImage? { didSet { needsDisplay = true } }
    let initials: String
    let tint: NSColor

    init(email: String, name: String?) {
        let src = (name?.isEmpty == false ? name! : email)
        let parts = src.split(whereSeparator: { $0 == " " || $0 == "@" || $0 == "." })
        initials = String(parts.prefix(2).compactMap(\.first)).uppercased()
        let palette: [NSColor] = [.systemBlue, .systemPurple, .systemPink, .systemOrange, .systemTeal, .systemIndigo, .systemGreen]
        tint = palette[Int(email.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xffff }) % palette.count]
        super.init(frame: NSRect(x: 0, y: 0, width: 32, height: 32))
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 32), heightAnchor.constraint(equalToConstant: 32)])
    }

    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        let circle = NSBezierPath(ovalIn: bounds)
        if let image {
            NSGraphicsContext.saveGraphicsState()
            circle.addClip()
            image.draw(in: bounds)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            tint.setFill()
            circle.fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white]
            let s = initials as NSString
            let sz = s.size(withAttributes: attrs)
            s.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2), withAttributes: attrs)
        }
        NSColor.separatorColor.setStroke()
        circle.lineWidth = 0.5
        circle.stroke()
    }
}

/// A small capsule such as "Ultra" or "In use".
final class BadgeView: NSView {
    private let text: String
    private let color: NSColor
    private let filled: Bool

    init(_ text: String, color: NSColor, filled: Bool = false) {
        self.text = text
        self.color = color
        self.filled = filled
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
    }

    required init?(coder: NSCoder) { fatalError() }

    private var attrs: [NSAttributedString.Key: Any] {
        [.font: NSFont.systemFont(ofSize: 10, weight: .semibold), .foregroundColor: filled ? NSColor.white : color]
    }

    override var intrinsicContentSize: NSSize {
        let s = (text as NSString).size(withAttributes: attrs)
        return NSSize(width: ceil(s.width) + 12, height: 17)
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2)
        (filled ? color : color.withAlphaComponent(0.14)).setFill()
        path.fill()
        let s = text as NSString
        let sz = s.size(withAttributes: attrs)
        s.draw(at: NSPoint(x: (bounds.width - sz.width) / 2, y: (bounds.height - sz.height) / 2), withAttributes: attrs)
    }
}

/// Short tier name and color for the badge.
@MainActor func tierBadge(_ tier: String?) -> (String, NSColor)? {
    guard let t = tier, !t.isEmpty else { return nil }
    if t.localizedCaseInsensitiveContains("ultra") { return ("Ultra", .systemPurple) }
    if t.localizedCaseInsensitiveContains("pro") { return ("Pro", .systemBlue) }
    if t.localizedCaseInsensitiveContains("free") || t == "Antigravity" { return ("Free", .secondaryLabelColor) }
    return (t, .secondaryLabelColor)
}

/// One account: avatar, names, tier, state, and quota bars. Click to switch;
/// right-click for alias and removal.
final class AccountCard: NSView {
    let email: String
    let active: Bool
    var onSwitch: (() -> Void)?
    var contextMenuProvider: (() -> NSMenu)?
    let avatar: AvatarView
    let usage = UsageView(width: Layout.usageWidth)
    private var hovering = false { didSet { needsDisplay = true } }

    init(account: Account, name: String?, result: UsageResult?, loading: Bool, active: Bool, enabled: Bool) {
        email = account.email
        self.active = active
        avatar = AvatarView(email: account.email, name: name)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false

        let title = label(account.alias ?? name ?? shown(account.email), size: 13, weight: .semibold)
        let subtitle = label(shown(account.email), size: 11, color: .secondaryLabelColor)
        if account.alias == nil && name == nil { subtitle.isHidden = true }
        let names = NSStackView(views: [title, subtitle])
        names.orientation = .vertical
        names.alignment = .leading
        names.spacing = 1

        var right: [NSView] = []
        if let (t, c) = tierBadge(result?.tier) { right.append(BadgeView(t, color: c)) }
        if active {
            right.append(BadgeView("In use", color: .controlAccentColor, filled: true))
        } else {
            let b = NSButton(title: "Switch", target: self, action: #selector(switchTapped))
            b.controlSize = .small
            b.bezelStyle = .push
            b.isEnabled = enabled
            right.append(b)
        }
        let rightStack = NSStackView(views: right)
        rightStack.spacing = 6
        rightStack.setContentHuggingPriority(.required, for: .horizontal)

        let top = NSStackView(views: [avatar, names, NSView(), rightStack])
        top.orientation = .horizontal
        top.alignment = .centerY
        top.spacing = 10

        usage.result = result
        usage.loading = loading
        usage.translatesAutoresizingMaskIntoConstraints = false

        let col = NSStackView(views: [top, usage])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 10
        col.translatesAutoresizingMaskIntoConstraints = false
        addSubview(col)
        NSLayoutConstraint.activate([
            col.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Layout.cardPad),
            col.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Layout.cardPad),
            col.topAnchor.constraint(equalTo: topAnchor, constant: Layout.cardPad),
            col.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Layout.cardPad),
            top.widthAnchor.constraint(equalTo: col.widthAnchor),
            usage.widthAnchor.constraint(equalToConstant: Layout.usageWidth),
        ])
        toolTip = active ? "agy starts as \(shown(account.email))" : "Click to make agy start as \(shown(account.email))"
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: r, xRadius: 10, yRadius: 10)
        let fill: NSColor = active
            ? NSColor.controlAccentColor.withAlphaComponent(0.10)
            : NSColor.labelColor.withAlphaComponent(hovering ? 0.08 : 0.045)
        fill.setFill()
        path.fill()
        if active {
            NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke()
            path.lineWidth = 1
            path.stroke()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) { if !active { hovering = true } }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func mouseUp(with event: NSEvent) {
        guard !active, bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        onSwitch?()
    }

    override func menu(for event: NSEvent) -> NSMenu? { contextMenuProvider?() }

    @objc private func switchTapped() { onSwitch?() }
}

/// Round, monochrome icon button in the style of Control Center: no chrome at
/// rest, a soft circle on hover, a darker one while pressed. The symbol can spin
/// to show activity.
@MainActor
final class IconButton: NSView {
    private let imageView = NSImageView()
    private weak var target: AnyObject?
    private let action: Selector
    private var hovering = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet { needsDisplay = true } }
    static let size: CGFloat = 26

    var isEnabled = true {
        didSet {
            alphaValue = isEnabled ? 1 : 0.45
            needsDisplay = true
        }
    }

    var spinning = false {
        didSet {
            guard spinning != oldValue else { return }
            updateSpin()
        }
    }

    init(symbol: String, tip: String, target: AnyObject, action: Selector) {
        self.target = target
        self.action = action
        super.init(frame: NSRect(x: 0, y: 0, width: Self.size, height: Self.size))
        translatesAutoresizingMaskIntoConstraints = false
        toolTip = tip
        setAccessibilityRole(.button)
        setAccessibilityLabel(tip)

        let config = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
        imageView.image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(config)
        imageView.contentTintColor = .secondaryLabelColor
        imageView.imageScaling = .scaleNone
        imageView.frame = bounds
        imageView.autoresizingMask = [.width, .height]
        addSubview(imageView)

        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.size),
            heightAnchor.constraint(equalToConstant: Self.size),
        ])
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled, hovering || pressed else { return }
        NSColor.labelColor.withAlphaComponent(pressed ? 0.16 : 0.08).setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }

    override func mouseEntered(with event: NSEvent) {
        hovering = true
        imageView.contentTintColor = isEnabled ? .labelColor : .secondaryLabelColor
    }

    override func mouseExited(with event: NSEvent) {
        hovering = false
        pressed = false
        imageView.contentTintColor = .secondaryLabelColor
    }

    override func mouseDown(with event: NSEvent) {
        if isEnabled { pressed = true }
    }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        guard isEnabled, inside else { return }
        NSApp.sendAction(action, to: target, from: self)
    }

    /// SF Symbols' own rotate effect turns the symbol about its center.
    private func updateSpin() {
        if spinning {
            imageView.addSymbolEffect(.rotate.clockwise, options: .repeating)
        } else {
            imageView.removeAllSymbolEffects()
        }
    }
}

/// Borderless text button with a leading symbol, in secondary gray that darkens on hover.
@MainActor
final class PlainButton: NSButton {
    private var hovering = false { didSet { restyle() } }

    convenience init(title: String, symbol: String, target: AnyObject, action: Selector) {
        self.init(frame: .zero)
        self.title = title
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: .semibold))
        imagePosition = .imageLeading
        isBordered = false
        self.target = target
        self.action = action
        restyle()
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private func restyle() {
        let color: NSColor = hovering ? .labelColor : .secondaryLabelColor
        contentTintColor = color
        attributedTitle = NSAttributedString(string: title, attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .medium),
            .foregroundColor: color,
        ])
    }
}

/// Background for "Copy as Image": a solid rounded card with a soft shadow on a
/// transparent canvas, so the picture looks like the panel without needing the glass.
final class SnapshotCanvas: NSView {
    var card: NSRect = .zero

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: card, xRadius: 16, yRadius: 16)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.22)
        shadow.shadowBlurRadius = 24
        shadow.shadowOffset = NSSize(width: 0, height: -8)
        shadow.set()
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        (dark ? NSColor(white: 0.16, alpha: 1) : NSColor(white: 0.975, alpha: 1)).setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor.separatorColor.setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }
}
