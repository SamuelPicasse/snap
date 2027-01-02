import AppKit

/// Shows a dimmed, frozen copy of every screen to drag out an area or click a window on one of them.
@MainActor
final class SelectionController {
    private var windows: [OverlayWindow] = []
    private let completion: (Capture?) -> Void
    private var finished = false

    init(shots: [ScreenShot], completion: @escaping (Capture?) -> Void) {
        self.completion = completion
        for shot in shots {
            let window = OverlayWindow(shot: shot)
            window.overlay.onFinish = { [weak self] capture in self?.finish(capture) }
            windows.append(window)
            window.orderFrontRegardless()
        }
        NSApp.activate(ignoringOtherApps: true)
        let mouse = NSEvent.mouseLocation
        (windows.first { $0.frame.contains(mouse) } ?? windows.first)?.makeKey()
    }

    private func finish(_ capture: Capture?) {
        guard !finished else { return }
        finished = true
        windows.forEach { $0.close() } // close, not orderOut: frees the window and its frozen screen image
        windows.removeAll()
        completion(capture)
    }
}

/// A quick white flash over a screen that was just captured. Clicks go through it.
@MainActor
enum Flash {
    static func show(on screen: NSScreen) {
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .screenSaver
        window.backgroundColor = .white
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.alphaValue = 0.7
        window.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            window.animator().alphaValue = 0
        }, completionHandler: { window.close() })
    }
}

final class OverlayWindow: NSWindow {
    let overlay: OverlayView

    init(shot: ScreenShot) {
        overlay = OverlayView(shot: shot)
        super.init(contentRect: shot.screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(shot.screen.frame, display: false)
        isReleasedWhenClosed = false // ARC owns it
        level = .screenSaver
        isOpaque = true
        hasShadow = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        contentView = overlay
        makeFirstResponder(overlay)
    }

    override var canBecomeKey: Bool { true }
}

final class OverlayView: NSView {
    var onFinish: ((Capture?) -> Void)?
    private let shot: ScreenShot
    private let frozen: NSImage
    private var start: NSPoint?
    private var selection: NSRect?
    /// The window under the mouse, lit up: a click captures it.
    private var hovered: FrozenWindow? {
        didSet {
            guard hovered?.frame != oldValue?.frame else { return }
            // Only redraw what changes, not the whole screen.
            for frame in [oldValue?.frame, hovered?.frame].compactMap({ $0 }) { setNeedsDisplay(frame.insetBy(dx: -2, dy: -2)) }
        }
    }

    init(shot: ScreenShot) {
        self.shot = shot
        frozen = NSImage(cgImage: shot.image, size: shot.screen.frame.size)
        super.init(frame: NSRect(origin: .zero, size: shot.screen.frame.size))
        // Multiple displays: make the screen under the mouse key, so Esc and the crosshair work there.
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect], owner: self))
        let mouse = NSEvent.mouseLocation, origin = shot.screen.frame.origin
        hover(NSPoint(x: mouse.x - origin.x, y: mouse.y - origin.y))
    }

    private func hover(_ point: NSPoint) {
        hovered = bounds.contains(point) ? shot.windows.first { $0.frame.contains(point) } : nil
    }

    override func mouseEntered(with event: NSEvent) {
        window?.makeKey()
        hover(convert(event.locationInWindow, from: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        hover(convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        hovered = nil
    }

    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .crosshair)
    }

    override func draw(_ dirtyRect: NSRect) {
        frozen.draw(in: bounds)
        NSColor.black.withAlphaComponent(0.35).setFill()
        guard let lit = selection ?? hovered?.frame.intersection(bounds) else {
            bounds.fill(using: .sourceOver)
            return
        }

        let dim = NSBezierPath(rect: bounds)
        dim.append(NSBezierPath(rect: lit))
        dim.windingRule = .evenOdd
        dim.fill()

        NSColor.white.setStroke()
        let border = NSBezierPath(rect: lit.insetBy(dx: -0.5, dy: -0.5))
        border.lineWidth = 1
        border.stroke()

        if let selection { drawSizeLabel(for: selection) }
    }

    private func drawSizeLabel(for rect: NSRect) {
        let text = "\(Int(rect.width * shot.scale)) × \(Int(rect.height * shot.scale))" as NSString
        // Bottom-right under the selection, or inside it when there's no room below.
        let y = rect.minY < 30 ? rect.minY + 16 : rect.minY - 14
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let size = text.size(withAttributes: attrs)
        let box = NSRect(x: max(4, rect.maxX - size.width - 10), y: y - size.height / 2 - 2,
                         width: size.width + 10, height: size.height + 4)
        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        text.draw(at: NSPoint(x: box.minX + 5, y: box.minY + 2), withAttributes: attrs)
    }

    override func mouseDown(with event: NSEvent) {
        start = convert(event.locationInWindow, from: nil)
        selection = nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start else { return }
        var point = convert(event.locationInWindow, from: nil)
        point.x = min(max(point.x, 0), bounds.width)
        point.y = min(max(point.y, 0), bounds.height)
        let rect = NSRect(x: min(start.x, point.x), y: min(start.y, point.y),
                          width: abs(point.x - start.x), height: abs(point.y - start.y))
        // A click with a slightly unsteady hand is still a click.
        guard selection != nil || max(rect.width, rect.height) >= 4 else { return }
        selection = rect
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard start != nil else { return }
        start = nil
        if let selection {
            let big = min(selection.width, selection.height) * shot.scale >= 4 // dragged back to nothing: cancel
            onFinish?(big ? shot.crop(selection).map { Capture(image: $0, scale: shot.scale) } : nil)
        } else if let hovered {
            Task { onFinish?(await ScreenGrabber.capture(hovered, from: shot)) }
        } else {
            onFinish?(nil)
        }
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onFinish?(nil) } else { super.keyDown(with: event) } // Esc
    }

    override func cancelOperation(_ sender: Any?) {
        onFinish?(nil)
    }
}
