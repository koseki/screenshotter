import Cocoa

// MARK: - Annotation model

enum Tool: Int {
    case select, arrow, rect, ellipse, pen, highlighter, text
}

struct Annotation {
    var tool: Tool
    var color: NSColor
    var lineWidth: CGFloat
    var points: [NSPoint]      // pen/highlighter: full path; others: [start, end]; text: [origin]
    var text: String = ""
    var fontSize: CGFloat = 24
}

// MARK: - Drawing helpers (shared by on-screen view and export)

// Font for text annotations. In Japanese environments use Hiragino Kaku Gothic
// (ヒラギノ角ゴ, bundled with macOS); elsewhere fall back to the system font.
func textAnnotationFont(ofSize size: CGFloat) -> NSFont {
    if (Locale.preferredLanguages.first ?? "").hasPrefix("ja") {
        for name in ["HiraginoSans-W6", "HiraKakuProN-W6"] {
            if let f = NSFont(name: name, size: size) { return f }
        }
    }
    return NSFont.systemFont(ofSize: size, weight: .semibold)
}

func drawAnnotation(_ a: Annotation, scale: CGFloat, translate: NSPoint = .zero) {
    let color = a.color
    let lw = a.lineWidth * scale
    func P(_ p: NSPoint) -> NSPoint {
        NSPoint(x: p.x * scale + translate.x, y: p.y * scale + translate.y)
    }

    switch a.tool {
    case .select:
        return
    case .pen, .highlighter:
        guard a.points.count > 1 else { return }
        let path = NSBezierPath()
        path.lineWidth = lw
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        path.move(to: P(a.points[0]))
        for p in a.points.dropFirst() { path.line(to: P(p)) }
        if a.tool == .highlighter {
            color.withAlphaComponent(0.35).setStroke()
        } else {
            color.setStroke()
        }
        path.stroke()

    case .rect:
        guard a.points.count >= 2 else { return }
        let r = rectBetween(P(a.points[0]), P(a.points[1]))
        let path = NSBezierPath(rect: r)
        path.lineWidth = lw
        color.setStroke()
        path.stroke()

    case .ellipse:
        guard a.points.count >= 2 else { return }
        let r = rectBetween(P(a.points[0]), P(a.points[1]))
        let path = NSBezierPath(ovalIn: r)
        path.lineWidth = lw
        color.setStroke()
        path.stroke()

    case .arrow:
        guard a.points.count >= 2 else { return }
        drawArrow(from: P(a.points[0]), to: P(a.points[1]), lineWidth: lw, color: color)

    case .text:
        guard let origin = a.points.first, !a.text.isEmpty else { return }
        let font = textAnnotationFont(ofSize: a.fontSize * scale)
        let base = P(origin)
        let str = a.text as NSString
        // Pass 1: a white outline (halo) plus a subtle drop shadow, so the text
        // stays legible even on a same-colored background. strokeWidth is a
        // percentage of the font size (negative = fill + stroke), so it scales
        // with the font and stays consistent on screen and in the export.
        let shadow = NSShadow()
        shadow.shadowOffset = NSSize(width: 0, height: -0.5 * scale)
        shadow.shadowBlurRadius = 0.75 * scale
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.55)
        str.draw(at: base, withAttributes: [
            .font: font,
            .foregroundColor: NSColor.white,
            .strokeColor: NSColor.white,
            .strokeWidth: -16.0,
            .shadow: shadow
        ])
        // Pass 2: the colored text on top (no stroke / no shadow).
        str.draw(at: base, withAttributes: [
            .font: font,
            .foregroundColor: color
        ])
    }
}

func rectBetween(_ a: NSPoint, _ b: NSPoint) -> NSRect {
    NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
}

func distanceToSegment(_ p: NSPoint, _ a: NSPoint, _ b: NSPoint) -> CGFloat {
    let dx = b.x - a.x, dy = b.y - a.y
    let len2 = dx * dx + dy * dy
    if len2 == 0 { return hypot(p.x - a.x, p.y - a.y) }
    var t = ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2
    t = max(0, min(1, t))
    let proj = NSPoint(x: a.x + t * dx, y: a.y + t * dy)
    return hypot(p.x - proj.x, p.y - proj.y)
}

// MARK: - Canvas objects

struct ImageTile {
    var image: NSImage
    var frame: NSRect   // canvas coordinates (bottom-left origin)
}

enum SelectedObject: Equatable {
    case tile(Int)
    case annotation(Int)
}

// An object copied with ⌘C, ready to paste with ⌘V. Static, so it can be
// pasted into any preview window.
enum CopiedObject {
    case annotation(Annotation)
    case tile(ImageTile)
}

func drawArrow(from p1: NSPoint, to p2: NSPoint, lineWidth: CGFloat, color: NSColor) {
    color.setStroke()
    color.setFill()

    let angle = atan2(p2.y - p1.y, p2.x - p1.x)
    let headLength = max(14, lineWidth * 4.5)
    let headAngle = CGFloat.pi / 7
    let b = NSPoint(x: p2.x - headLength * cos(angle - headAngle),
                    y: p2.y - headLength * sin(angle - headAngle))
    let c = NSPoint(x: p2.x - headLength * cos(angle + headAngle),
                    y: p2.y - headLength * sin(angle + headAngle))

    // End the shaft at the base of the arrowhead (not at the tip), so the
    // rounded cap never pokes past the point. The triangle makes the tip.
    let baseDist = headLength * cos(headAngle)
    let baseMid = NSPoint(x: p2.x - baseDist * cos(angle),
                          y: p2.y - baseDist * sin(angle))
    let shaftEnd = hypot(p2.x - p1.x, p2.y - p1.y) > baseDist ? baseMid : p1
    let line = NSBezierPath()
    line.lineWidth = lineWidth
    line.lineCapStyle = .round
    line.move(to: p1)
    line.line(to: shaftEnd)
    line.stroke()

    let head = NSBezierPath()
    head.move(to: p2)
    head.line(to: b)
    head.line(to: c)
    head.close()
    head.fill()
}

// MARK: - Annotation view

final class AnnotationView: NSView, NSTextFieldDelegate {
    // Layered canvas model: image tiles (back) + annotations (front), all in
    // canvas pixel coordinates (bottom-left origin). canvasSize is the union of
    // the image tiles; it is recomputed on append / tile move / tile delete.
    private(set) var tiles: [ImageTile] = []
    private(set) var canvasSize: NSSize = .zero
    var annotations: [Annotation] = []
    var current: Annotation?

    var currentTool: Tool = .arrow {
        didSet { if currentTool != .select && selection != nil { selection = nil; needsDisplay = true } }
    }
    var currentColor: NSColor = .systemRed
    var currentLineWidth: CGFloat = 4
    var onCanvasResized: (() -> Void)?
    var onToolChanged: ((Tool) -> Void)?
    var onCopyImage: (() -> Void)?   // ⌘C fallback when nothing is selected
    // Called when the selection changes; passes the slider value (1...16) for
    // the selected object's size, or nil if nothing resizable is selected.
    var onSelectionChanged: ((CGFloat?) -> Void)?

    // Single-key tool shortcuts (industry-standard layout).
    static let toolKeyMap: [String: Tool] = [
        "v": .select, "a": .arrow, "r": .rect, "o": .ellipse,
        "p": .pen, "h": .highlighter, "t": .text
    ]

    // Controller sizes the window from this.
    var pixelSize: NSSize { canvasSize }

    private var selection: SelectedObject? {
        didSet { onSelectionChanged?(selection.flatMap(sliderValue(for:))) }
    }
    private var dragAnchor: NSPoint?
    private var dragTileSnapshot: NSRect?
    private var dragAnnSnapshot: Annotation?
    private var didDragMove = false
    private var dragIsMove = false   // select tool, or ⌘ held at mouse-down

    private var editingField: NSTextField?
    private var editingOrigin: NSPoint = .zero
    private var editingFontCanvas: CGFloat = 24
    private var textJustEnded = false

    init(image: NSImage, pixelSize: NSSize, frame: NSRect) {
        super.init(frame: frame)
        tiles = [ImageTile(image: image, frame: NSRect(origin: .zero, size: pixelSize))]
        canvasSize = pixelSize
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    // MARK: Canvas <-> view mapping (aspect-fit / letterbox)

    var imageRect: NSRect {
        let b = bounds
        guard canvasSize.width > 0, canvasSize.height > 0, b.width > 0, b.height > 0 else { return b }
        let s = min(b.width / canvasSize.width, b.height / canvasSize.height)
        let w = canvasSize.width * s, h = canvasSize.height * s
        return NSRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
    }

    private var displayScale: CGFloat {
        let r = imageRect
        return canvasSize.width > 0 ? r.width / canvasSize.width : 1
    }

    private func toView(_ p: NSPoint) -> NSPoint {
        let s = displayScale, o = imageRect.origin
        return NSPoint(x: p.x * s + o.x, y: p.y * s + o.y)
    }
    private func toView(_ r: NSRect) -> NSRect {
        let o = toView(r.origin), s = displayScale
        return NSRect(x: o.x, y: o.y, width: r.width * s, height: r.height * s)
    }
    private func toCanvas(_ v: NSPoint) -> NSPoint {
        let s = displayScale, o = imageRect.origin
        guard s > 0 else { return .zero }
        return NSPoint(x: (v.x - o.x) / s, y: (v.y - o.y) / s)
    }
    private func clampCanvas(_ p: NSPoint) -> NSPoint {
        NSPoint(x: min(max(p.x, 0), canvasSize.width),
                y: min(max(p.y, 0), canvasSize.height))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        for t in tiles { t.image.draw(in: toView(t.frame)) }
        let sc = displayScale, tr = imageRect.origin
        for a in annotations { drawAnnotation(a, scale: sc, translate: tr) }
        if let c = current { drawAnnotation(c, scale: sc, translate: tr) }
        drawSelection()
    }

    private func drawSelection() {
        guard let sel = selection else { return }
        let cr: NSRect
        switch sel {
        case .tile(let i):
            guard tiles.indices.contains(i) else { return }
            cr = tiles[i].frame
        case .annotation(let i):
            guard annotations.indices.contains(i) else { return }
            cr = annotationBounds(annotations[i])
        }
        let vr = toView(cr).insetBy(dx: -3, dy: -3)
        let path = NSBezierPath(rect: vr)
        path.lineWidth = 1.5
        path.setLineDash([5, 3], count: 2, phase: 0)
        NSColor.controlAccentColor.setStroke()
        path.stroke()
    }

    // MARK: Geometry helpers

    private func tilesUnion() -> NSRect {
        guard let first = tiles.first else { return .zero }
        var r = first.frame
        for t in tiles.dropFirst() { r = r.union(t.frame) }
        return r
    }

    func annotationBounds(_ a: Annotation) -> NSRect {
        switch a.tool {
        case .select:
            return .zero
        case .text:
            guard let o = a.points.first else { return .zero }
            let size = (a.text as NSString).size(withAttributes:
                [.font: textAnnotationFont(ofSize: a.fontSize)])
            // Pad for the white outline + drop shadow drawn around the text.
            let pad = a.fontSize * 0.1 + 2
            return NSRect(x: o.x - pad, y: o.y - pad,
                          width: max(size.width, 8) + 2 * pad, height: max(size.height, 8) + 2 * pad)
        default:
            guard let f = a.points.first else { return .zero }
            var minX = f.x, minY = f.y, maxX = f.x, maxY = f.y
            for p in a.points {
                minX = min(minX, p.x); minY = min(minY, p.y)
                maxX = max(maxX, p.x); maxY = max(maxY, p.y)
            }
            let pad = a.lineWidth + (a.tool == .arrow ? max(14, a.lineWidth * 4.5) : 0)
            return NSRect(x: minX - pad, y: minY - pad,
                          width: (maxX - minX) + 2 * pad, height: (maxY - minY) + 2 * pad)
        }
    }

    private func shifted(_ a: Annotation, dx: CGFloat, dy: CGFloat) -> Annotation {
        var r = a
        r.points = a.points.map { NSPoint(x: $0.x + dx, y: $0.y + dy) }
        return r
    }

    // The slider value (1...16) representing a selected object's current size:
    // text uses font size (÷6, matching how new text is created), shapes use
    // line width. Image tiles are not resized by the slider.
    private func sliderValue(for sel: SelectedObject) -> CGFloat? {
        guard case .annotation(let i) = sel, annotations.indices.contains(i) else { return nil }
        let a = annotations[i]
        let v = (a.tool == .text) ? a.fontSize / 6 : a.lineWidth
        return min(max(v, 1), 16)
    }

    // Apply the slider: resize the selected annotation if one is selected,
    // otherwise set the default size for new annotations.
    func applySliderValue(_ v: CGFloat) {
        if case .annotation(let i)? = selection, annotations.indices.contains(i) {
            if annotations[i].tool == .text {
                annotations[i].fontSize = max(18, v * 6)
            } else {
                annotations[i].lineWidth = v
            }
            needsDisplay = true
        } else {
            currentLineWidth = v
        }
    }

    // Normalize so the tiles' union starts at (0,0), and set canvasSize.
    private func recomputeCanvas() {
        let u = tilesUnion()
        let dx = -u.minX, dy = -u.minY
        if dx != 0 || dy != 0 {
            for i in tiles.indices { tiles[i].frame = tiles[i].frame.offsetBy(dx: dx, dy: dy) }
            for i in annotations.indices { annotations[i] = shifted(annotations[i], dx: dx, dy: dy) }
        }
        canvasSize = NSSize(width: u.width, height: u.height)
    }

    // Bounding box of everything (tiles + annotations) for export.
    private func contentBounds() -> NSRect {
        var r = tilesUnion()
        for a in annotations { r = r.union(annotationBounds(a)) }
        if r.width <= 0 || r.height <= 0 {
            return NSRect(origin: .zero, size: canvasSize)
        }
        return r
    }

    // MARK: Hit testing

    private func objectAt(_ p: NSPoint) -> SelectedObject? {
        let tol = 8 / max(displayScale, 0.0001)
        for i in annotations.indices.reversed() {
            if annotationHit(annotations[i], p, tol: tol) { return .annotation(i) }
        }
        for i in tiles.indices.reversed() {
            if tiles[i].frame.insetBy(dx: -2, dy: -2).contains(p) { return .tile(i) }
        }
        return nil
    }

    private func annotationHit(_ a: Annotation, _ p: NSPoint, tol: CGFloat) -> Bool {
        switch a.tool {
        case .select:
            return false
        case .rect, .ellipse, .text:
            return annotationBounds(a).insetBy(dx: -tol, dy: -tol).contains(p)
        case .arrow:
            guard a.points.count >= 2 else { return false }
            return distanceToSegment(p, a.points[0], a.points[1]) <= tol + a.lineWidth
        case .pen, .highlighter:
            guard a.points.count >= 2 else { return false }
            for i in 0..<(a.points.count - 1) {
                if distanceToSegment(p, a.points[i], a.points[i + 1]) <= tol + a.lineWidth { return true }
            }
            return false
        }
    }

    // MARK: Mouse handling

    override func mouseDown(with event: NSEvent) {
        let wasEditing = editingField != nil || textJustEnded
        commitTextEditing()
        let view = convert(event.locationInWindow, from: nil)
        let cp = toCanvas(view)

        // Select/move when the select tool is active OR ⌘ is held with any tool.
        dragIsMove = (currentTool == .select) || event.modifierFlags.contains(.command)
        if dragIsMove {
            if let sel = objectAt(cp) {
                selection = sel
                dragAnchor = cp
                didDragMove = false
                switch sel {
                case .tile(let i): dragTileSnapshot = tiles[i].frame
                case .annotation(let i): dragAnnSnapshot = annotations[i]
                }
            } else {
                selection = nil
            }
            needsDisplay = true
            return
        }

        if wasEditing { return }
        guard imageRect.contains(view) else { return }
        if selection != nil { selection = nil }
        let p = clampCanvas(cp)
        if currentTool == .text {
            beginTextEditing(atCanvas: p)
            return
        }
        current = Annotation(tool: currentTool, color: currentColor,
                             lineWidth: currentLineWidth, points: [p, p])
    }

    override func mouseDragged(with event: NSEvent) {
        let cp = toCanvas(convert(event.locationInWindow, from: nil))

        if dragIsMove {
            guard let anchor = dragAnchor, let sel = selection else { return }
            let dx = cp.x - anchor.x, dy = cp.y - anchor.y
            if abs(dx) > 0.5 || abs(dy) > 0.5 { didDragMove = true }
            switch sel {
            case .tile(let i):
                if let s = dragTileSnapshot, tiles.indices.contains(i) {
                    tiles[i].frame = s.offsetBy(dx: dx, dy: dy)
                }
            case .annotation(let i):
                if let s = dragAnnSnapshot, annotations.indices.contains(i) {
                    annotations[i] = shifted(s, dx: dx, dy: dy)
                }
            }
            needsDisplay = true
            return
        }

        guard current != nil else { return }
        let p = clampCanvas(cp)
        if currentTool == .pen || currentTool == .highlighter {
            current?.points.append(p)
        } else {
            current?.points[1] = p
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        if dragIsMove {
            dragIsMove = false
            let movedTile: Bool = { if case .tile = selection { return didDragMove } else { return false } }()
            dragAnchor = nil
            dragTileSnapshot = nil
            dragAnnSnapshot = nil
            if movedTile {
                recomputeCanvas()
                onCanvasResized?()
            }
            needsDisplay = true
            return
        }

        guard let c = current else { return }
        current = nil
        let minLen = 3 / max(displayScale, 0.0001)
        if c.tool == .pen || c.tool == .highlighter {
            if c.points.count > 1 { annotations.append(c) }
        } else if c.points.count >= 2 {
            let d = hypot(c.points[0].x - c.points[1].x, c.points[0].y - c.points[1].y)
            if d > minLen { annotations.append(c) }
        }
        needsDisplay = true
    }

    // MARK: Text editing

    private func beginTextEditing(atCanvas p: NSPoint) {
        let fontCanvas = max(18, currentLineWidth * 6)
        let fontView = fontCanvas * displayScale
        let v = toView(p)
        let field = NSTextField(frame: NSRect(x: v.x, y: v.y, width: 240, height: fontView + 12))
        field.font = textAnnotationFont(ofSize: fontView)
        field.textColor = currentColor
        field.backgroundColor = NSColor.white.withAlphaComponent(0.85)
        field.isBordered = true
        field.focusRingType = .none
        field.placeholderString = "テキスト入力 → Enter"
        field.delegate = self
        addSubview(field)
        window?.makeFirstResponder(field)
        editingField = field
        editingOrigin = p
        editingFontCanvas = fontCanvas
    }

    func commitTextEditing() {
        guard let field = editingField else { return }
        // Clear the reference FIRST: removeFromSuperview() makes the field
        // resign first responder, which re-enters this method via
        // controlTextDidEndEditing. Without this, the text is added twice.
        editingField = nil
        let text = field.stringValue
        if !text.isEmpty {
            var a = Annotation(tool: .text, color: currentColor,
                               lineWidth: currentLineWidth, points: [editingOrigin])
            a.text = text
            a.fontSize = editingFontCanvas
            annotations.append(a)
        }
        field.removeFromSuperview()
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitTextEditing()
        textJustEnded = true
        DispatchQueue.main.async { [weak self] in self?.textJustEnded = false }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:))
            || selector == #selector(NSResponder.insertNewline(_:)) {
            commitTextEditing()
            return true
        }
        return false
    }

    // MARK: Keyboard

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            if selection != nil { selection = nil; needsDisplay = true; return }
            window?.performClose(nil)
            return
        }
        if event.keyCode == 51 || event.keyCode == 117 { // Delete / forward-delete
            deleteSelection()
            return
        }
        // Single-key tool shortcuts (no modifiers; not while editing text, since
        // then the field editor is first responder and receives the key).
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
           let ch = event.charactersIgnoringModifiers?.lowercased(),
           let tool = AnnotationView.toolKeyMap[ch] {
            currentTool = tool
            onToolChanged?(tool)
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "z":
                undo()
                return true
            case "w":
                window?.performClose(nil)
                return true
            case "c":
                copySelection()
                return true
            case "v":
                pasteObject()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    // Internal object clipboard (shared across windows), used by ⌘C / ⌘V.
    private static var copied: CopiedObject?

    func copySelection() {
        guard let sel = selection else {
            onCopyImage?()   // nothing selected → copy the whole image (old behavior)
            return
        }
        switch sel {
        case .annotation(let i):
            if annotations.indices.contains(i) { AnnotationView.copied = .annotation(annotations[i]) }
        case .tile(let i):
            if tiles.indices.contains(i) { AnnotationView.copied = .tile(tiles[i]) }
        }
    }

    func pasteObject() {
        guard let obj = AnnotationView.copied else { return }
        let off: CGFloat = 24   // offset the pasted copy down-right so it's visible
        switch obj {
        case .annotation(let a):
            annotations.append(shifted(a, dx: off, dy: -off))
            selection = .annotation(annotations.count - 1)
        case .tile(let t):
            tiles.append(ImageTile(image: t.image, frame: t.frame.offsetBy(dx: off, dy: -off)))
            recomputeCanvas()
            onCanvasResized?()
            selection = .tile(tiles.count - 1)
        }
        // Switch to the select tool so the pasted object can be moved right away.
        currentTool = .select
        onToolChanged?(.select)
        needsDisplay = true
    }

    private func deleteSelection() {
        guard let sel = selection else { return }
        switch sel {
        case .annotation(let i):
            if annotations.indices.contains(i) { annotations.remove(at: i) }
        case .tile(let i):
            guard tiles.count > 1, tiles.indices.contains(i) else { return } // keep at least one tile
            tiles.remove(at: i)
            recomputeCanvas()
            onCanvasResized?()
        }
        selection = nil
        needsDisplay = true
    }

    func undo() {
        if editingField != nil { commitTextEditing(); return }
        selection = nil
        if !annotations.isEmpty { annotations.removeLast(); needsDisplay = true }
    }

    func clearAll() {
        editingField?.removeFromSuperview()
        editingField = nil
        selection = nil
        annotations.removeAll()
        needsDisplay = true
    }

    // MARK: Export

    func renderComposite() -> NSBitmapImageRep? {
        commitTextEditing()
        let b = contentBounds()
        let pw = Int(b.width.rounded()), ph = Int(b.height.rounded())
        guard pw > 0, ph > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = NSSize(width: pw, height: ph)
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: pw, height: ph).fill()
        let tr = NSPoint(x: -b.minX, y: -b.minY)
        for t in tiles {
            t.image.draw(in: t.frame.offsetBy(dx: tr.x, dy: tr.y))
        }
        for a in annotations { drawAnnotation(a, scale: 1, translate: tr) }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    func compositePNG() -> Data? {
        renderComposite()?.representation(using: .png, properties: [:])
    }

    // Place a newly captured image below the current content as a new layer
    // (horizontally centered under the existing content). The user can then
    // drag it with the select tool.
    func appendBelow(_ newImage: NSImage, pixelSize newPx: NSSize) {
        commitTextEditing()
        selection = nil
        let u = tilesUnion()
        let x = u.midX - newPx.width / 2
        let y = u.minY - newPx.height
        tiles.append(ImageTile(image: newImage, frame: NSRect(x: x, y: y, width: newPx.width, height: newPx.height)))
        recomputeCanvas()
        needsDisplay = true
    }
}

// MARK: - Preview window controller

final class PreviewWindowController: NSWindowController, NSWindowDelegate {
    let annotationView: AnnotationView
    private let colors: [NSColor] = [.systemRed, .systemBlue, .systemGreen,
                                     .systemYellow, .black, .white]
    private let toolbarH: CGFloat = 48
    private var toolbarView: NSView!
    private var toolbarMinWidth: CGFloat = 0
    private weak var toolsControl: NSSegmentedControl?
    private weak var widthSlider: NSSlider?

    // Fit display size within the visible screen area (minus title bar,
    // toolbar and a margin) so the OS never shrinks an oversized window,
    // which would squash the image and break its aspect ratio.
    private static func displaySize(for pixelSize: NSSize, toolbarH: CGFloat) -> NSSize {
        let vis = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 850)
        let titleBarH: CGFloat = 28
        let margin: CGFloat = 24
        let maxW = min(1300, vis.width - margin)
        let maxH = min(900, vis.height - toolbarH - titleBarH - margin)
        let r = min(maxW / pixelSize.width, maxH / pixelSize.height, 1.0)
        return NSSize(width: (pixelSize.width * r).rounded(),
                      height: (pixelSize.height * r).rounded())
    }

    init(image: NSImage, pixelSize: NSSize) {
        let toolbarH: CGFloat = 48
        let disp = PreviewWindowController.displaySize(for: pixelSize, toolbarH: toolbarH)

        annotationView = AnnotationView(
            image: image, pixelSize: pixelSize,
            frame: NSRect(x: 0, y: 0, width: disp.width, height: disp.height))

        let contentRect = NSRect(x: 0, y: 0, width: disp.width, height: disp.height + toolbarH)
        let window = NSWindow(contentRect: contentRect,
                              styleMask: [.titled, .closable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.title = "スクリーンショット"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self

        let content = NSView(frame: contentRect)
        content.wantsLayer = true
        annotationView.frame = NSRect(x: 0, y: 0, width: disp.width, height: disp.height)
        content.addSubview(annotationView)

        toolbarView = buildToolbar(y: disp.height, width: disp.width, height: toolbarH)
        content.addSubview(toolbarView)

        window.contentView = content
        window.makeFirstResponder(annotationView)
        resizeForContent()   // lay out now that the toolbar's min width is known
        annotationView.onCanvasResized = { [weak self] in self?.resizeForContent() }
        annotationView.onCopyImage = { [weak self] in self?.copyAction() }
        annotationView.onToolChanged = { [weak self] tool in
            self?.toolsControl?.selectedSegment = tool.rawValue
        }
        annotationView.onSelectionChanged = { [weak self] value in
            if let v = value { self?.widthSlider?.doubleValue = Double(v) }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    // Append a freshly captured image below the current content and resize
    // the window to fit the new combined image.
    func appendImage(_ image: NSImage, pixelSize: NSSize) {
        annotationView.appendBelow(image, pixelSize: pixelSize)
        resizeForContent()
    }

    private func resizeForContent() {
        guard let window = window, let content = window.contentView else { return }
        let disp = PreviewWindowController.displaySize(for: annotationView.pixelSize, toolbarH: toolbarH)
        // Window must be at least as wide as the toolbar; the image is drawn
        // aspect-fit (letterboxed) within the extra width.
        let vis = NSScreen.main?.visibleFrame.size ?? NSSize(width: 1440, height: 850)
        let contentW = min(max(disp.width, toolbarMinWidth), vis.width - 24)
        window.setContentSize(NSSize(width: contentW, height: disp.height + toolbarH))
        content.frame = NSRect(x: 0, y: 0, width: contentW, height: disp.height + toolbarH)
        annotationView.frame = NSRect(x: 0, y: 0, width: contentW, height: disp.height)
        toolbarView.frame = NSRect(x: 0, y: disp.height, width: contentW, height: toolbarH)
        window.center()
        annotationView.needsDisplay = true
    }

    private func buildToolbar(y: CGFloat, width: CGFloat, height: CGFloat) -> NSView {
        let bar = NSVisualEffectView(frame: NSRect(x: 0, y: y, width: width, height: height))
        bar.material = .titlebar
        bar.blendingMode = .withinWindow
        bar.state = .active

        let stack = NSStackView(frame: bar.bounds)
        stack.autoresizingMask = [.width, .height]
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.autoresizingMask = [.width, .height]

        // Tool selector (SF Symbols). Order matches the Tool enum.
        let toolDefs: [(symbol: String, label: String, tip: String, key: String)] = [
            ("cursorarrow", "↖", "選択/移動", "V"),
            ("arrow.right", "→", "矢印", "A"),
            ("rectangle", "□", "四角形", "R"),
            ("circle", "○", "楕円", "O"),
            ("pencil", "ペン", "ペン", "P"),
            ("highlighter", "蛍光", "蛍光ペン", "H"),
            ("textformat", "T", "テキスト", "T"),
        ]
        let tools = NSSegmentedControl()
        tools.segmentCount = toolDefs.count
        tools.trackingMode = .selectOne
        tools.target = self
        tools.action = #selector(toolChanged(_:))
        for (i, d) in toolDefs.enumerated() {
            if let img = NSImage(systemSymbolName: d.symbol, accessibilityDescription: d.tip) {
                tools.setImage(img, forSegment: i)
                tools.setImageScaling(.scaleProportionallyDown, forSegment: i)
            } else {
                tools.setLabel(d.label, forSegment: i)
            }
            tools.setToolTip("\(d.tip) (\(d.key))", forSegment: i)
        }
        tools.selectedSegment = Tool.arrow.rawValue
        toolsControl = tools
        stack.addArrangedSubview(tools)

        // Color swatches
        for (i, c) in colors.enumerated() {
            let b = NSButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
            b.title = ""
            b.bezelStyle = .shadowlessSquare
            b.isBordered = false
            b.wantsLayer = true
            b.layer?.backgroundColor = c.cgColor
            b.layer?.cornerRadius = 4
            b.layer?.borderWidth = (i == 0) ? 2 : 1
            b.layer?.borderColor = NSColor.secondaryLabelColor.cgColor
            b.tag = i
            b.target = self
            b.action = #selector(colorChanged(_:))
            b.widthAnchor.constraint(equalToConstant: 22).isActive = true
            b.heightAnchor.constraint(equalToConstant: 22).isActive = true
            colorButtons.append(b)
            stack.addArrangedSubview(b)
        }

        // Line width
        let widthLabel = NSTextField(labelWithString: "太さ")
        widthLabel.font = .systemFont(ofSize: 11)
        stack.addArrangedSubview(widthLabel)
        let slider = NSSlider(value: 4, minValue: 1, maxValue: 16,
                              target: self, action: #selector(widthChanged(_:)))
        slider.widthAnchor.constraint(equalToConstant: 80).isActive = true
        widthSlider = slider
        stack.addArrangedSubview(slider)

        stack.addArrangedSubview(NSView()) // flexible spacer

        func makeButton(_ title: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            return b
        }
        stack.addArrangedSubview(makeButton("元に戻す ⌘Z", #selector(undoAction)))
        stack.addArrangedSubview(makeButton("全消去", #selector(clearAction)))
        stack.addArrangedSubview(makeButton("コピー", #selector(copyAction)))
        let save = makeButton("保存…", #selector(saveAction))
        save.keyEquivalent = "\r"
        stack.addArrangedSubview(save)

        bar.addSubview(stack)
        // Remember the toolbar's minimum width so the window never shrinks
        // narrower than its controls (which would hide the buttons).
        toolbarMinWidth = stack.fittingSize.width
        return bar
    }

    private var colorButtons: [NSButton] = []

    @objc private func toolChanged(_ sender: NSSegmentedControl) {
        annotationView.commitTextEditing()
        if let t = Tool(rawValue: sender.selectedSegment) { annotationView.currentTool = t }
    }
    @objc private func colorChanged(_ sender: NSButton) {
        annotationView.commitTextEditing()
        annotationView.currentColor = colors[sender.tag]
        for (i, b) in colorButtons.enumerated() {
            b.layer?.borderWidth = (i == sender.tag) ? 2 : 1
            b.layer?.borderColor = (i == sender.tag)
                ? NSColor.controlAccentColor.cgColor : NSColor.secondaryLabelColor.cgColor
        }
    }
    @objc private func widthChanged(_ sender: NSSlider) {
        annotationView.commitTextEditing()
        annotationView.applySliderValue(CGFloat(sender.doubleValue))
    }
    @objc private func undoAction() { annotationView.undo() }
    @objc private func clearAction() { annotationView.clearAll() }

    @objc private func copyAction() {
        guard let rep = annotationView.renderComposite(),
              let data = rep.representation(using: .png, properties: [:]) else { return }
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([img])
        pb.setData(data, forType: .png)
        flashTitle("コピーしました")
    }

    @objc private func saveAction() {
        guard let data = annotationView.compositePNG() else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = defaultFileName()
        panel.directoryURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        panel.begin { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            do {
                try data.write(to: url)
                self?.flashTitle("保存しました")
            } catch {
                let alert = NSAlert(error: error)
                alert.runModal()
            }
        }
    }

    private func defaultFileName() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Screenshot \(f.string(from: Date())).png"
    }

    private func flashTitle(_ msg: String) {
        let original = window?.title ?? ""
        window?.title = "✓ \(msg)"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.window?.title = original
        }
    }

    func windowWillClose(_ notification: Notification) {
        AppState.shared.previewClosed(self)
    }

    override func keyDown(with event: NSEvent) {
        super.keyDown(with: event)
    }
}

// MARK: - App state / menu bar

final class AppState {
    static let shared = AppState()
    private var controllers: Set<PreviewWindowController> = []
    // The window a new capture should be appended to (the most recent one).
    private(set) weak var active: PreviewWindowController?
    // The most recent capture session, kept alive even after its window is
    // closed, so "最後のキャプチャを開く" can reopen it with its full state.
    private(set) var mostRecent: PreviewWindowController?

    func keep(_ c: PreviewWindowController) {
        controllers.insert(c)
        active = c
        mostRecent = c
    }
    func reopen(_ c: PreviewWindowController) {
        controllers.insert(c)
        active = c
        mostRecent = c
    }
    func previewClosed(_ c: PreviewWindowController) {
        controllers.remove(c)
        if active === c { active = controllers.first }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "camera.viewfinder",
                                   accessibilityDescription: "Screenshot")
            button.image?.isTemplate = true
        }

        let menu = NSMenu()
        menu.addItem(makeItem("範囲を選択してキャプチャ", #selector(captureSelection), "1"))
        menu.addItem(makeItem("ウィンドウをキャプチャ", #selector(captureWindow), "2"))
        menu.addItem(makeItem("画面全体をキャプチャ", #selector(captureFull), "3"))
        menu.addItem(.separator())
        menu.addItem(makeItem("最後のキャプチャを開く", #selector(openLastCapture), "o"))
        menu.addItem(.separator())
        menu.addItem(makeItem("終了", #selector(quit), "q"))
        statusItem.menu = menu
    }

    @objc private func openLastCapture() {
        guard let c = AppState.shared.mostRecent else { return }
        AppState.shared.reopen(c)
        NSApp.activate(ignoringOtherApps: true)
        c.showWindow(nil)
        c.window?.makeKeyAndOrderFront(nil)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(openLastCapture) {
            return AppState.shared.mostRecent != nil
        }
        return true
    }

    private func makeItem(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func captureSelection() { capture(args: ["-i", "-s"]) }
    @objc private func captureWindow() { capture(args: ["-i", "-w"]) }
    @objc private func captureFull() { capture(args: []) }
    @objc private func quit() { NSApp.terminate(nil) }

    private func capture(args: [String]) {
        // If a preview window is open, append the next shot to it. Hide that
        // window first so it isn't included in the capture.
        let target = AppState.shared.active
        let appending = (target?.window?.isVisible == true)

        if appending {
            target?.window?.orderOut(nil)
            // Give the window a moment to leave the screen before capturing.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                self.runCapture(args: args, appendTo: target)
            }
        } else {
            runCapture(args: args, appendTo: nil)
        }
    }

    private func runCapture(args: [String], appendTo target: PreviewWindowController?) {
        let tmp = NSTemporaryDirectory() + "shot-\(UUID().uuidString).png"
        DispatchQueue.global().async {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            task.arguments = args + [tmp]
            try? task.run()
            task.waitUntilExit()

            let url = URL(fileURLWithPath: tmp)
            let data = try? Data(contentsOf: url)
            try? FileManager.default.removeItem(at: url)
            let image = (data?.isEmpty == false) ? NSImage(data: data!) : nil

            DispatchQueue.main.async {
                guard let image = image else {
                    // Cancelled or failed — just restore the hidden window.
                    if let t = target {
                        t.window?.makeKeyAndOrderFront(nil)
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    return
                }
                let px = pixelSizeOf(image)
                if let t = target {
                    t.appendImage(image, pixelSize: px)
                    t.window?.makeKeyAndOrderFront(nil)
                    NSApp.activate(ignoringOtherApps: true)
                } else {
                    let c = PreviewWindowController(image: image, pixelSize: px)
                    AppState.shared.keep(c)
                    NSApp.activate(ignoringOtherApps: true)
                    c.showWindow(nil)
                    c.window?.makeKeyAndOrderFront(nil)
                }
            }
        }
    }
}

func pixelSizeOf(_ image: NSImage) -> NSSize {
    var w = 0, h = 0
    for rep in image.representations {
        w = max(w, rep.pixelsWide)
        h = max(h, rep.pixelsHigh)
    }
    if w == 0 || h == 0 { return image.size }
    return NSSize(width: w, height: h)
}

// MARK: - Entry point

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
