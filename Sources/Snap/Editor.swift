import AppKit

/// Routes ⌘C/⌘⇧C/⌘S/⌘W/⌘Z to the editor, or to the text being typed (the app has no visible main menu to do it).
final class EditorWindow: NSWindow {
    weak var controller: EditorWindowController?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), let controller else { return super.performKeyEquivalent(with: event) }
        let key = event.charactersIgnoringModifiers?.lowercased()
        // While typing, the editing shortcuts are for the text, not for the marks.
        if let text = firstResponder as? NSTextView {
            switch key {
            case "z": flags.contains(.shift) ? text.undoManager?.redo() : text.undoManager?.undo(); return true
            case "a": text.selectAll(nil); return true
            case "v": text.pasteAsPlainText(nil); return true
            case "x": text.cut(nil); return true
            case "c" where !flags.contains(.shift) && text.selectedRange().length > 0: text.copy(nil); return true
            default: break
            }
        }
        switch key {
        case "c": MainActor.assumeIsolated { flags.contains(.shift) ? controller.copyText() : controller.copyImage() }
        case "s": MainActor.assumeIsolated { controller.saveImage() }
        case "w": MainActor.assumeIsolated { controller.close() }
        case "z": MainActor.assumeIsolated { flags.contains(.shift) ? controller.redo() : controller.undo() }
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }
}

final class CanvasView: NSView, NSTextFieldDelegate {
    /// Drawable workspace around the screenshot, in image points. Scales with the capture, so a
    /// small screenshot isn't lost in a sea of gray.
    static func margin(for size: CGSize) -> CGFloat { min(100, max(32, min(size.width, size.height) * 0.4)) }

    var onEscape: (() -> Void)?
    var onToolChange: (() -> Void)?
    var onCaptureChange: (() -> Void)?
    private(set) var annotations: [Annotation] = []
    private(set) var tool = Settings.tool
    private(set) var colorIndex = Settings.colorIndex
    private(set) var stroke = Settings.stroke
    private(set) var redactStyle = Settings.redactStyle

    var style: Beautify { didSet { needsDisplay = true } }

    /// Replaced by a crop, by Upscale 2× (same point size), and by undoing those.
    private(set) var capture: Capture {
        didSet {
            needsDisplay = true
            if capture !== oldValue { onCaptureChange?() }
        }
    }
    private var current: Annotation?
    /// Cheap to keep: a cropped image shares its pixels with the original.
    private var undoStack: [(capture: Capture, annotations: [Annotation])] = []
    private var redoStack: [(capture: Capture, annotations: [Annotation])] = []
    private var textField: NSTextField?
    /// The text or callout being typed, and its index when editing an existing one (hidden meanwhile).
    private var editing: (mark: Annotation, index: Int?)?
    /// Selected mark (click on it), and the drag that moves it or one of its handles.
    private var selected: Int? { didSet { needsDisplay = true; if selected != oldValue { onToolChange?() } } }
    var selectedMark: Annotation? { selected.flatMap { annotations.indices.contains($0) ? annotations[$0] : nil } }
    private enum Drag { case move(from: CGPoint, original: Annotation), handle(end: Bool) }
    private var drag: Drag?
    /// Where the mouse went down (window coordinates), and whether it moved enough since to be a drag and not a click.
    private var pressed = CGPoint.zero
    private var dragging = false
    /// The mouse went down while typing: that click finishes the text and shouldn't also start a new one.
    private var endedTyping = false
    /// The screenshot at view resolution, only while dragging: scaling the full one down for every frame stutters.
    private var preview: Capture?

    /// Image coordinates → view: view = image * zoom + offset. Recomputed on every draw so the whole
    /// export (which grows with padding, aspect ratio and outside marks) always fits in view.
    private var zoom: CGFloat = 1
    private var offset: CGPoint = .zero
    private var visibleArea: CGRect = .zero

    init(capture: Capture, style: Beautify, annotations: [Annotation] = []) {
        self.capture = capture
        self.style = style
        self.annotations = annotations
        super.init(frame: .zero)
    }

    private func updateTransform() {
        guard drag == nil, current == nil else { return } // don't rescale under the cursor mid-drag
        let size = capture.pointSize, m = Self.margin(for: size)
        let export = Renderer.layout(capture, annotations, style).canvas
        let area = CGRect(x: -m, y: -m, width: size.width + 2 * m, height: size.height + 2 * m)
            .union(export.insetBy(dx: -16, dy: -16))
        visibleArea = area
        // Up to 2× for small captures, so they're comfortable to draw on.
        zoom = min(2, bounds.width / area.width, bounds.height / area.height)
        offset = CGPoint(x: (bounds.width - area.width * zoom) / 2 - area.minX * zoom,
                         y: (bounds.height - area.height * zoom) / 2 - area.minY * zoom)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func setFrameSize(_ size: NSSize) {
        super.setFrameSize(size)
        updateTransform()
        layoutField()
    }

    override func mouseMoved(with event: NSEvent) {
        if let textField, textField.frame.contains(convert(event.locationInWindow, from: nil)) { return NSCursor.iBeam.set() }
        // Open hand over a mark you can grab.
        let p = imagePoint(event)
        if tool != .crop, handle(at: p) != nil || hitIndex(p) != nil { NSCursor.openHand.set() } else { (tool == .text ? NSCursor.iBeam : .crosshair).set() }
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: tool == .text ? .iBeam : .crosshair)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        updateTransform()
        let capture = preview ?? self.capture
        var marks = annotations.indices.filter { $0 != editing?.index }.map { annotations[$0] } + (current.map { $0.tool == .crop ? [] : [$0] } ?? [])
        // A callout being typed shows its bubble and tail live; the text field sits on top.
        if let typing, typing.tool == .callout { marks.append(typing) }

        // Workspace: slightly lighter than the window, so you can see where you can draw.
        ctx.setFillColor(NSColor(white: 0.19, alpha: 1).cgColor)
        ctx.fill(bounds)

        ctx.interpolationQuality = .high
        ctx.translateBy(x: offset.x, y: offset.y)
        ctx.scaleBy(x: zoom, y: zoom)
        // Shadow under exactly what will be exported, so it's clear what's included.
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 10, color: NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.setFillColor(Renderer.background.cgColor)
        ctx.fill(Renderer.layout(capture, marks, style).canvas)
        ctx.restoreGState()
        Renderer.drawFinal(capture, marks, style, in: ctx)

        if let crop = current, crop.tool == .crop { // dim what the crop cuts off
            ctx.addRect(visibleArea)
            ctx.addRect(crop.rect)
            ctx.setFillColor(NSColor.black.withAlphaComponent(0.6).cgColor)
            ctx.fillPath(using: .evenOdd)
            ctx.setStrokeColor(NSColor.white.cgColor)
            ctx.setLineWidth(1 / zoom)
            ctx.stroke(crop.rect)
        }

        if let mark = selectedMark {
            ctx.setStrokeColor(NSColor.controlAccentColor.cgColor)
            ctx.setLineWidth(1.5 / zoom)
            ctx.setLineDash(phase: 0, lengths: [4 / zoom, 3 / zoom])
            ctx.stroke(mark.bounds.insetBy(dx: -4 / zoom, dy: -4 / zoom))
            if mark.tool.hasHandles {
                ctx.setLineDash(phase: 0, lengths: [])
                ctx.setFillColor(NSColor.white.cgColor)
                for p in [mark.start, mark.end] {
                    let r = 4 / zoom
                    ctx.addEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
                }
                ctx.drawPath(using: .fillStroke)
            }
        }
    }

    // MARK: Settings

    var color: NSColor { Palette.colors[colorIndex] }
    /// Whether the color picker is for a redact mark: the selected one, or the next one.
    var redacting: Bool { (selectedMark?.tool ?? tool) == .redact }

    func setTool(_ tool: Tool) {
        commitText()
        selected = nil
        self.tool = tool
        // Cropping is a one-off: the tool you were using comes back afterwards.
        if tool != .crop { Settings.tool = tool }
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
        onToolChange?()
    }

    func setColor(_ index: Int) {
        colorIndex = index
        Settings.colorIndex = index
        editSelected { $0.color = Palette.colors[index] }
        editing?.mark.color = color
        styleField()
        onToolChange?()
    }

    func setStroke(_ stroke: Stroke) {
        self.stroke = stroke
        Settings.stroke = stroke
        editSelected { $0.stroke = stroke }
        editing?.mark.stroke = stroke
        styleField()
        onToolChange?()
    }

    func setRedactStyle(_ style: RedactStyle) {
        redactStyle = style
        Settings.redactStyle = style
        editSelected { if $0.tool == .redact { $0.redact = style } }
        onToolChange?()
    }

    /// Recolor/resize the selected mark when you pick a color or thickness.
    private func editSelected(_ change: (inout Annotation) -> Void) {
        guard let i = selected, var mark = selectedMark else { return }
        change(&mark)
        guard mark != annotations[i] else { return } // no undo step that does nothing
        snapshot()
        annotations[i] = mark
        reattach()
        needsDisplay = true
    }

    /// The handle of the selected mark at `p`: false for its start, true for its end.
    private func handle(at p: CGPoint) -> Bool? {
        guard let mark = selectedMark, mark.tool.hasHandles else { return nil }
        return [(false, mark.start), (true, mark.end)].first { hypot(p.x - $0.1.x, p.y - $0.1.y) <= 7 / zoom }?.0
    }

    private func hitIndex(_ p: CGPoint) -> Int? {
        annotations.indices.reversed().first { annotations[$0].hit(p, tolerance: 5 / zoom) }
    }

    // MARK: Attached arrows

    /// Attach the arrow's ends to the marks they were dropped on.
    private func attach(_ i: Int) {
        guard annotations[i].tool == .arrow else { return }
        func target(at p: CGPoint) -> Int? {
            annotations.indices.reversed().first { j in
                j != i && annotations[j].tool != .line && annotations[j].tool != .arrow
                    && annotations[j].targetRect.insetBy(dx: -6, dy: -6).contains(p)
            }.map { annotations[$0].id }
        }
        let a = annotations[i]
        annotations[i].startTarget = target(at: a.start)
        annotations[i].endTarget = target(at: a.end)
        if annotations[i].startTarget == annotations[i].endTarget { annotations[i].startTarget = nil }
        reattach()
    }

    /// Keep attached arrow ends on the edge of their target after it changed; let go of deleted targets.
    private func reattach() {
        let byID = Dictionary(annotations.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for i in annotations.indices where annotations[i].tool == .arrow {
            var a = annotations[i]
            let s = a.startTarget.flatMap { byID[$0] }, e = a.endTarget.flatMap { byID[$0] }
            guard s != nil || e != nil || a.startTarget != nil || a.endTarget != nil else { continue }
            a.startTarget = s?.id
            a.endTarget = e?.id
            func center(_ t: Annotation) -> CGPoint { CGPoint(x: t.targetRect.midX, y: t.targetRect.midY) }
            let startFrom = e.map(center) ?? a.end, endFrom = s.map(center) ?? a.start
            if let s { a.start = s.anchor(from: startFrom) }
            if let e { a.end = e.anchor(from: endFrom) }
            annotations[i] = a
        }
    }

    // MARK: Crop and upscale

    /// Keeps only `rect` of the screenshot. Marks outside it go away, marks across its edge are cut off.
    private func crop(to rect: CGRect) {
        let s = capture.scale, full = CGRect(x: 0, y: 0, width: capture.image.width, height: capture.image.height)
        let pixels = CGRect(x: rect.minX * s, y: rect.minY * s, width: rect.width * s, height: rect.height * s)
            .integral.intersection(full)
        guard !pixels.isEmpty, let image = capture.image.cropping(to: pixels) else { return needsDisplay = true }
        snapshot()
        annotations = annotations.filter { $0.bounds.intersects(rect) }.map {
            var a = $0.moved(by: -pixels.minX / s, -pixels.minY / s)
            if !rect.contains($0.bounds) { a.clipped = true }
            return a
        }
        reattach()
        capture = Capture(image: image, scale: s)
        setTool(Settings.tool)
    }

    /// Same size in points, twice the pixels: marks and layout stay where they are.
    func upscale(to image: CGImage) {
        snapshot()
        capture = Capture(image: image, scale: capture.scale * 2)
    }

    // MARK: Undo

    /// Call before every change that should be undoable.
    private func snapshot() {
        undoStack.append((capture, annotations))
        redoStack.removeAll()
    }

    private func push(_ annotation: Annotation) {
        snapshot()
        annotations.append(annotation)
        needsDisplay = true
    }

    func undo() {
        selected = nil
        guard let previous = undoStack.popLast() else { return NSSound.beep() }
        redoStack.append((capture, annotations))
        (capture, annotations) = previous
        needsDisplay = true
    }

    func redo() {
        selected = nil
        guard let next = redoStack.popLast() else { return NSSound.beep() }
        undoStack.append((capture, annotations))
        (capture, annotations) = next
        needsDisplay = true
    }

    // MARK: Mouse

    private func imagePoint(_ event: NSEvent) -> CGPoint {
        // Image coordinates; negative or beyond the image size when drawing in the workspace.
        let p = convert(event.locationInWindow, from: nil)
        let a = visibleArea
        return CGPoint(x: min(max((p.x - offset.x) / zoom, a.minX), a.maxX), y: min(max((p.y - offset.y) / zoom, a.minY), a.maxY))
    }

    override func mouseDown(with event: NSEvent) {
        let p = imagePoint(event)
        pressed = event.locationInWindow
        endedTyping = textField != nil
        commitText()
        var mark = Annotation(tool: tool, start: p, end: p, color: color, stroke: stroke, redact: redactStyle)
        if tool == .crop { return current = mark } // also when starting on top of a mark
        // Handles of the selected mark reshape it.
        if let end = handle(at: p) { return drag = .handle(end: end) }
        // Clicking a mark selects it (drag to move, Delete to remove) instead of drawing over it.
        if let i = hitIndex(p) {
            if event.clickCount == 2, annotations[i].tool.hasText { return beginText(annotations[i], index: i) }
            selected = i
            drag = .move(from: p, original: annotations[i])
            return NSCursor.closedHand.set()
        }
        selected = nil
        switch tool {
        case .text where !endedTyping:
            mark.start.y -= stroke.fontSize * 0.6 // the line you type is centered on the cursor
            beginText(mark, index: nil)
        case .step where !endedTyping: push(mark)
        case .text, .step: break
        default: current = mark
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard drag != nil || current != nil else { return }
        if !dragging {
            // A click is never perfectly still; don't let it nudge a mark or detach an arrow.
            guard hypot(event.locationInWindow.x - pressed.x, event.locationInWindow.y - pressed.y) >= 3 else { return }
            dragging = true
            preview = makePreview()
            if drag != nil { snapshot() }
        }
        let p = imagePoint(event), shift = event.modifierFlags.contains(.shift)
        if let drag, let i = selected, var a = selectedMark {
            switch drag {
            case .move(let from, let original):
                a = original.moved(by: p.x - from.x, p.y - from.y)
                if a.tool == .arrow { (a.startTarget, a.endTarget) = (nil, nil) }
            case .handle(let end):
                let q = constrained(from: end ? a.start : a.end, to: p, shift: shift, tool: a.tool)
                if end { (a.end, a.endTarget) = (q, nil) } else { (a.start, a.startTarget) = (q, nil) }
            }
            a.clipped = false
            annotations[i] = a
            reattach()
        } else if let a = current {
            current?.end = constrained(from: a.start, to: p, shift: shift, tool: a.tool)
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let moved = dragging, finished = drag, drawn = current
        (dragging, preview, drag, current) = (false, nil, nil, nil)
        needsDisplay = true
        if let finished {
            if moved, let i = selected { attach(i) }
            guard case .move = finished else { return }
            // With the text tool, clicking a text edits it.
            if !moved, tool == .text, let i = selected, let mark = selectedMark, mark.tool.hasText { return beginText(mark, index: i) }
            NSCursor.openHand.set()
        } else if let drawn {
            if drawn.tool == .callout {
                if moved || !endedTyping { beginText(drawn, index: nil) }
            } else if drawn.tool == .crop {
                if moved, !drawn.isEmpty { crop(to: drawn.rect) }
            } else if moved, !drawn.isEmpty {
                push(drawn)
                attach(annotations.count - 1)
            }
        }
    }

    /// Nil when the view already shows (nearly) every pixel.
    private func makePreview() -> Capture? {
        let scale = zoom * (window?.backingScaleFactor ?? 2), size = capture.pointSize
        guard scale < capture.scale * 0.9,
              let ctx = CGContext(data: nil, width: Int(ceil(size.width * scale)), height: Int(ceil(size.height * scale)), bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(capture.image, in: CGRect(x: 0, y: 0, width: ctx.width, height: ctx.height))
        guard let image = ctx.makeImage() else { return nil }
        let small = Capture(image: image, scale: scale, pointSize: size)
        if style.enabled { small.analysis = capture.analysis }
        return small
    }

    /// Shift snaps lines/arrows to 45° steps and boxes to squares.
    private func constrained(from start: CGPoint, to end: CGPoint, shift: Bool, tool: Tool) -> CGPoint {
        guard shift else { return end }
        let dx = end.x - start.x, dy = end.y - start.y
        switch tool {
        case .line, .arrow, .callout:
            let step = CGFloat.pi / 4
            let angle = (atan2(dy, dx) / step).rounded() * step
            let length = hypot(dx, dy)
            return CGPoint(x: start.x + cos(angle) * length, y: start.y + sin(angle) * length)
        case .box, .redact, .spotlight, .crop:
            let side = max(abs(dx), abs(dy))
            return CGPoint(x: start.x + (dx < 0 ? -side : side), y: start.y + (dy < 0 ? -side : side))
        case .text, .step:
            return end
        }
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let key = event.charactersIgnoringModifiers?.lowercased() else { return super.keyDown(with: event) }

        if event.keyCode == 53 { // Esc: stop cropping or deselect first, close second
            if tool == .crop {
                current = nil
                return setTool(Settings.tool)
            }
            if selected != nil { return selected = nil }
            return onEscape?() ?? ()
        }
        if event.keyCode == 51 || event.keyCode == 117 { // Delete: remove selected mark, else the last one
            guard !annotations.isEmpty else { return NSSound.beep() }
            snapshot()
            annotations.remove(at: selected.map { min($0, annotations.count - 1) } ?? annotations.count - 1)
            reattach()
            return selected = nil
        }
        if let t = Tool.allCases.first(where: { $0.key == key }) { return setTool(t) }
        if redacting, let n = Int(key), (1...RedactStyle.allCases.count).contains(n) { return setRedactStyle(RedactStyle(rawValue: n - 1)!) }
        if let n = Int(key), (1...Palette.colors.count).contains(n) { return setColor(n - 1) }
        if key == "[" { return setStroke(Stroke(rawValue: max(0, (selectedMark?.stroke ?? stroke).rawValue - 1))!) }
        if key == "]" { return setStroke(Stroke(rawValue: min(2, (selectedMark?.stroke ?? stroke).rawValue + 1))!) }
        super.keyDown(with: event)
    }

    // MARK: Text

    private static let placeholder = "Text"

    /// The mark being typed with its text so far.
    private var typing: Annotation? {
        guard let field = textField, var mark = editing?.mark else { return nil }
        mark.text = field.stringValue.isEmpty ? Self.placeholder : field.stringValue
        return mark
    }

    /// Type a new text or callout label, or edit an existing one at `index`.
    private func beginText(_ mark: Annotation, index: Int?) {
        selected = nil
        updateTransform() // finishing the previous text may have changed it
        editing = (mark, index)
        let field = NSTextField(string: mark.text)
        field.isBordered = false
        field.focusRingType = .none
        field.delegate = self
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        addSubview(field)
        textField = field
        styleField()
        window?.makeFirstResponder(field)
        if let editor = field.currentEditor() as? NSTextView {
            editor.selectedRange = NSRange(location: (mark.text as NSString).length, length: 0)
            editor.insertionPointColor = field.textColor ?? .white
            // No suggestions popping up over the screenshot, and no words changed behind your back.
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.isContinuousSpellCheckingEnabled = false
            editor.isAutomaticTextCompletionEnabled = false
            editor.inlinePredictionType = .no
        }
        needsDisplay = true
    }

    /// Font and colors of the text field, following the mark being typed.
    private func styleField() {
        guard let field = textField, let mark = editing?.mark else { return }
        let callout = mark.tool == .callout, ink = callout ? Renderer.ink(on: mark.color) : mark.color
        field.drawsBackground = callout
        field.backgroundColor = mark.color
        field.textColor = ink
        (field.currentEditor() as? NSTextView)?.insertionPointColor = ink
        layoutField()
        field.placeholderAttributedString = NSAttributedString(string: Self.placeholder, attributes: [
            .font: field.font!, .foregroundColor: ink.withAlphaComponent(0.5)])
        needsDisplay = true
    }

    /// The field is only as wide as its text, so a click next to it finishes typing.
    private func layoutField() {
        guard let field = textField, let typing else { return }
        let callout = typing.tool == .callout, size = typing.stroke.fontSize
        let font = NSFont.systemFont(ofSize: size * zoom, weight: .bold)
        if field.font != font { field.font = font }
        let pad = callout ? Renderer.calloutPadding(size) : .zero
        let label = Renderer.calloutRect(typing)
        let origin = callout ? CGPoint(x: label.minX + pad.width, y: label.minY + pad.height) : typing.start
        // NSTextField insets its text ~2pt; shift left so the committed text lands where it was typed.
        let x = offset.x + origin.x * zoom, y = offset.y + origin.y * zoom
        let typed = ceil((typing.text as NSString).size(withAttributes: [.font: font]).width)
        let width = callout ? typed + pad.width * zoom + 2 : min(typed + font.pointSize, max(80, bounds.width - x))
        field.frame = NSRect(x: x - 2, y: y, width: width, height: ceil(size * zoom * 1.4))
    }

    func commitText() {
        guard let field = textField, var mark = editing?.mark else { return }
        let index = editing?.index
        endText()
        mark.text = field.stringValue
        if let index {
            let old = annotations[index]
            guard mark.text != old.text || mark.color != old.color || mark.stroke != old.stroke else { return }
            snapshot()
            if mark.isEmpty { annotations.remove(at: index) } else { annotations[index] = mark }
            reattach()
        } else if !mark.isEmpty {
            push(mark)
        }
    }

    private func endText() {
        guard let field = textField else { return }
        textField = nil
        editing = nil
        field.delegate = nil
        field.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func controlTextDidChange(_ notification: Notification) {
        layoutField()
        if editing?.mark.tool == .callout { needsDisplay = true } // its bubble grows along
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:)): commitText(); return true
        default: return false
        }
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        commitText()
    }
}
