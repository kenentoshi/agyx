import AppKit

/// A drop-down panel under the status item. It is non-activating, so it opens on
/// the first click whichever app is frontmost (an NSPopover needs the app to be
/// activated first, and macOS may refuse or delay that). Clicks outside close it.
@MainActor
final class StatusPanel: NSPanel {
    /// Holds the panel's content; sits inside the glass (or blur) background.
    private let host = NSView()
    private var outsideMonitor: Any?
    private var keyMonitor: Any?
    private weak var anchor: NSStatusBarButton?
    var onClose: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: Layout.width, height: 200),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .utilityWindow

        let radius: CGFloat = 16
        if #available(macOS 26.0, *) {
            // Liquid Glass: translucent, picks up what is behind the panel.
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = radius
            glass.contentView = host
            contentView = glass
            // Clip everything in the window to the glass shape, and leave the shadow
            // to the glass: a window shadow would be rectangular.
            glass.wantsLayer = true
            glass.layer?.cornerRadius = radius
            glass.layer?.cornerCurve = .continuous
            glass.layer?.masksToBounds = true
            hasShadow = false
        } else {
            let blur = NSVisualEffectView()
            blur.material = .hudWindow
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.maskImage = Self.roundedMask(radius: radius)
            host.frame = blur.bounds
            host.autoresizingMask = [.width, .height]
            blur.addSubview(host)
            contentView = blur
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Close when another window takes the keyboard (Cmd-Tab, Spotlight…).
    override func resignKey() {
        super.resignKey()
        dismiss()
    }

    /// Replaces the content, keeping the panel's top edge where it is.
    func setContent(_ view: NSView, size: NSSize) {
        host.subviews.forEach { $0.removeFromSuperview() }
        // Resize the window first, then add the view at the final size, so
        // autoresizing does not stretch it by the size difference.
        var f = frame
        f.origin.y = f.maxY - size.height
        f.size = size
        setFrame(f, display: false)
        if let anchor, isVisible { position(under: anchor) }
        host.layoutSubtreeIfNeeded()
        view.frame = NSRect(origin: .zero, size: size)
        view.autoresizingMask = [.width, .height]
        host.addSubview(view)
        if isVisible { display() }
        invalidateShadow()
    }

    /// Stretchable rounded-rect mask: shapes both the material and the window shadow.
    static func roundedMask(radius: CGFloat) -> NSImage {
        let d = radius * 2 + 1
        let img = NSImage(size: NSSize(width: d, height: d), flipped: false) { rect in
            NSColor.black.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            return true
        }
        img.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
        img.resizingMode = .stretch
        return img
    }

    func show(under button: NSStatusBarButton) {
        anchor = button
        position(under: button)
        makeKeyAndOrderFront(nil)
        invalidateShadow()
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            if e.keyCode == 53 { // Esc
                MainActor.assumeIsolated { self?.dismiss() }
                return nil
            }
            return e
        }
    }

    func dismiss() {
        guard isVisible else { return }
        orderOut(nil)
        if let m = outsideMonitor { NSEvent.removeMonitor(m) }
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        outsideMonitor = nil
        keyMonitor = nil
        onClose?()
    }

    private func position(under button: NSStatusBarButton) {
        guard let bw = button.window else { return }
        let b = bw.convertToScreen(button.convert(button.bounds, to: nil))
        let screen = bw.screen ?? NSScreen.main
        let visible = screen?.visibleFrame ?? .zero
        var x = b.midX - frame.width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - frame.width - 8)
        let y = b.minY - 6 - frame.height
        setFrameOrigin(NSPoint(x: x, y: y))
    }
}
