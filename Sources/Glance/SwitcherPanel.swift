import AppKit
import SwiftUI

/// Borderless, non-activating panel. It never takes focus — keyboard input comes
/// from the event tap — so the app you're switching from stays active.
///
/// The system window shadow is off: it hugs the edge of a masked borderless
/// window and leaves a hard dark rim. Instead the window is larger than the
/// visible panel by `shadowMargin` on every side, and `PanelChrome` draws a soft
/// shadow into that margin. Blur mask, hairline and shadow share one path, so
/// every layer follows exactly the same curve. Material and colours follow the
/// system light/dark appearance.
final class SwitcherPanel: NSPanel {
    static let cornerRadius: CGFloat = 22
    static let shadowRadius: CGFloat = 14
    static let shadowOffsetY: CGFloat = 5
    /// Transparent room around the panel for the shadow to fall into. Derived from
    /// the shadow so its blur (which reaches about 2 × radius, plus the offset)
    /// always fades out fully before the window edge instead of being clipped.
    static let shadowMargin: CGFloat = (shadowRadius * 2 + shadowOffsetY + 6).rounded(.up)

    /// Above other apps' windows, panels and menus.
    static let normalLevel = NSWindow.Level.popUpMenu
    /// While macOS's screen-sharing window picker is up (the bar Chrome, Meet and
    /// others open to choose a window), the window server keeps other apps' windows
    /// at the main-menu level (24) and above off screen. One level below still sits
    /// over the Dock, floating windows and modal panels, and the picker allows it.
    static let pickerSafeLevel = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue - 1)
    /// When to confirm the panel made it on screen. Straight after ordering in,
    /// every check still reports the window as hidden; the window server's own flag
    /// is current about 2 ms later (20 ms on the first show).
    private static let visibilityCheckDelay: TimeInterval = 0.1

    private let chrome = PanelChrome()
    private let mouse = MouseCatcher()
    /// One-shot, only while the panel is shown.
    private var visibilityCheck: Timer?
    /// Called when the sharing picker keeps the shown panel off screen. Returns
    /// `true` if it handled that (handing ⌘⇥ to macOS); otherwise the panel drops
    /// to `pickerSafeLevel`.
    var onHiddenByPicker: (() -> Bool)?

    init(model: SwitcherModel,
         onHover: @escaping (CGPoint) -> Void,
         onClick: @escaping (CGPoint) -> Void,
         onExit: @escaping () -> Void) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = Self.normalLevel
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        animationBehavior = .none
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]

        let hosting = NSHostingView(rootView: SwitcherView(model: model))
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        chrome.content.addSubview(hosting)

        mouse.onMove = onHover
        mouse.onClick = onClick
        mouse.onExit = onExit
        mouse.autoresizingMask = [.width, .height]
        chrome.content.addSubview(mouse)

        let root = NSView()
        root.addSubview(chrome)
        contentView = root
    }

    /// If the window server kept the shown panel off screen (the sharing picker),
    /// drops it to the highest level the picker allows. `show` puts it back at
    /// `normalLevel` the next time.
    private func stayOnScreen() {
        guard isVisible, level != Self.pickerSafeLevel, !isOnScreen else { return }
        if onHiddenByPicker?() == true { return }
        level = Self.pickerSafeLevel
        orderFrontRegardless()
    }

    /// Whether the window server is drawing the panel. `isVisible` only says it
    /// was ordered in.
    private var isOnScreen: Bool {
        var ids = [UnsafeRawPointer(bitPattern: windowNumber)]
        guard let array = ids.withUnsafeMutableBufferPointer({ CFArrayCreate(nil, $0.baseAddress, 1, nil) }),
              let info = (CGWindowListCreateDescriptionFromArray(array) as? [[String: Any]])?.first
        else { return true } // can't tell: leave the panel alone
        // The window server leaves the key out for windows that aren't on screen.
        return info[kCGWindowIsOnscreen as String] as? Bool ?? false
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    /// AppKit's built-in spring-loading calls this on the window under a paused
    /// drag. After a drag switches windows the panel is ordered out, but it can
    /// still be the drag's destination, so this would bring it back as a dead panel.
    /// The panel is only ever shown through `show(size:on:)`.
    override func makeKeyAndOrderFront(_ sender: Any?) {}

    /// The visible panel's rectangle in screen coordinates.
    private var panelFrame: CGRect { frame.insetBy(dx: Self.shadowMargin, dy: Self.shadowMargin) }

    func show(size: CGSize, on screen: NSScreen) {
        let vf = screen.visibleFrame
        let m = Self.shadowMargin
        let origin = CGPoint(x: (vf.midX - size.width / 2).rounded() - m,
                             y: (vf.midY - size.height / 2).rounded() - m)
        chrome.content.state = .active
        setFrame(CGRect(origin: origin, size: CGSize(width: size.width + 2 * m, height: size.height + 2 * m)),
                 display: false)
        chrome.frame = CGRect(x: m, y: m, width: size.width, height: size.height)
        alphaValue = 1
        level = Self.normalLevel
        orderFrontRegardless()
        visibilityCheck?.invalidate()
        let timer = Timer(timeInterval: Self.visibilityCheckDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.stayOnScreen() }
        }
        RunLoop.main.add(timer, forMode: .common)
        visibilityCheck = timer
    }

    override func orderOut(_ sender: Any?) {
        visibilityCheck?.invalidate()
        visibilityCheck = nil
        super.orderOut(sender)
        chrome.content.state = .inactive
    }

    /// Resizes the visible panel around its current centre, animated to match the
    /// tiles' own animation when a tile is closed.
    func resize(to size: CGSize, duration: TimeInterval) {
        guard isVisible else { return }
        let m = Self.shadowMargin
        let center = CGPoint(x: frame.midX, y: frame.midY)
        let target = CGRect(x: (center.x - size.width / 2).rounded() - m, y: (center.y - size.height / 2).rounded() - m,
                            width: size.width + 2 * m, height: size.height + 2 * m)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = duration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().setFrame(target, display: true)
            chrome.animator().frame = CGRect(x: m, y: m, width: size.width, height: size.height)
        }
    }

    /// Converts a screen point to the panel content's top-left-origin coordinates.
    func contentPoint(fromScreen point: CGPoint) -> CGPoint? {
        let panel = panelFrame
        guard isVisible, panel.contains(point) else { return nil }
        return CGPoint(x: point.x - panel.minX, y: panel.maxY - point.y)
    }
}

/// The visible panel: soft shadow, blurred material clipped to a continuous
/// rounded rect, and an appearance-aware hairline, all from the same path.
private final class PanelChrome: NSView {
    /// Where the switcher's content goes (clipped to the rounded shape).
    let content: NSVisualEffectView = {
        let effect = NSVisualEffectView()
        effect.material = .popover          // adapts to light and dark mode
        effect.blendingMode = .behindWindow
        effect.state = .inactive
        effect.wantsLayer = true
        effect.layer?.cornerRadius = SwitcherPanel.cornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]
        return effect
    }()

    private let shadowLayer = CALayer()
    private let hairline = CAShapeLayer()
    private var lastBounds: CGRect = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.addSublayer(shadowLayer)
        addSubview(content)
        // Above the content so it frames thumbnails too.
        content.layer?.addSublayer(hairline)
        hairline.fillColor = nil
        hairline.lineWidth = 1
        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func layout() {
        super.layout()
        content.frame = bounds
        guard bounds != lastBounds else { return }
        lastBounds = bounds
        let path = Self.continuousPath(bounds, radius: SwitcherPanel.cornerRadius)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shadowLayer.frame = bounds
        shadowLayer.shadowPath = path
        // Inset by half the line width so the 1 pt stroke sits fully inside the
        // clip on whole pixels instead of being cut in half by it.
        hairline.frame = bounds
        hairline.path = Self.continuousPath(bounds.insetBy(dx: 0.5, dy: 0.5),
                                            radius: SwitcherPanel.cornerRadius - 0.5)
        CATransaction.commit()
    }

    /// The same continuous ("squircle") curve as the layer's `.continuous` corners.
    private static func continuousPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
        RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect).cgPath
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Subtle lift: soft, slightly below, lighter in light mode.
        shadowLayer.shadowColor = NSColor.black.cgColor
        shadowLayer.shadowOpacity = dark ? 0.3 : 0.14
        shadowLayer.shadowRadius = SwitcherPanel.shadowRadius
        shadowLayer.shadowOffset = CGSize(width: 0, height: -SwitcherPanel.shadowOffsetY)
        hairline.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.14)
                                     : NSColor.black.withAlphaComponent(0.10)).cgColor
        CATransaction.commit()
    }
}

/// Transparent overlay that turns raw mouse input into hover/click callbacks.
/// Uses an always-active tracking area since the panel is never key. It's also
/// registered as a drag destination only so a drop on the panel is refused rather
/// than landing anywhere; the controller follows drag hover from the pointer.
private final class MouseCatcher: NSView {
    var onMove: ((CGPoint) -> Void)?
    var onClick: ((CGPoint) -> Void)?
    var onExit: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL, .URL, .string, .tiff, .png, .pdf, .rtf, .html]
                                + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { [] }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        onMove?(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        onExit?()
    }

    override func mouseDown(with event: NSEvent) {
        onClick?(convert(event.locationInWindow, from: nil))
    }
}
