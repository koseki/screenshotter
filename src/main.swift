import Cocoa

// MARK: - Annotation model

enum Tool: Int {
    case arrow, rect, ellipse, pen, highlighter, text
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

func drawAnnotation(_ a: Annotation, scale: CGFloat, offset: NSPoint = .zero) {
    let color = a.color
    let lw = a.lineWidth * scale
    func P(_ p: NSPoint) -> NSPoint {
        NSPoint(x: (p.x - offset.x) * scale, y: (p.y - offset.y) * scale)
    }

    switch a.tool {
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
        let font = NSFont.systemFont(ofSize: a.fontSize * scale, weight: .semibold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color
        ]
        a.text.draw(at: P(origin), withAttributes: attrs)
    }
}

func rectBetween(_ a: NSPoint, _ b: NSPoint) -> NSRect {
    NSRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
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
    private(set) var image: NSImage
    private(set) var pixelSize: NSSize
    var annotations: [Annotation] = []
    var current: Annotation?

    var currentTool: Tool = .arrow
    var currentColor: NSColor = .systemRed
    var currentLineWidth: CGFloat = 4
    var onCopy: (() -> Void)?

    private var editingField: NSTextField?
    private var editingOrigin: NSPoint = .zero
    private var textJustEnded = false

    init(image: NSImage, pixelSize: NSSize, frame: NSRect) {
        self.image = image
        self.pixelSize = pixelSize
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    // The image is drawn aspect-fit (letterboxed) within bounds, so it is
    // never distorted even when the view is wider/taller than the image
    // (e.g. the window is forced wide by the toolbar). Annotation points are
    // stored in view coordinates and map 1:1 onto this rect on screen.
    var imageRect: NSRect {
        let b = bounds
        guard pixelSize.width > 0, pixelSize.height > 0, b.width > 0, b.height > 0 else { return b }
        let s = min(b.width / pixelSize.width, b.height / pixelSize.height)
        let w = pixelSize.width * s, h = pixelSize.height * s
        return NSRect(x: (b.width - w) / 2, y: (b.height - h) / 2, width: w, height: h)
    }

    private func clamp(_ p: NSPoint) -> NSPoint {
        let r = imageRect
        return NSPoint(x: min(max(p.x, r.minX), r.maxX),
                       y: min(max(p.y, r.minY), r.maxY))
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
        image.draw(in: imageRect)
        for a in annotations { drawAnnotation(a, scale: 1) }
        if let c = current { drawAnnotation(c, scale: 1) }
    }

    // Mouse handling

    override func mouseDown(with event: NSEvent) {
        // If a text field is open, this click should just close it — not also
        // start a new annotation. `textJustEnded` covers the case where losing
        // focus already committed the field before this mouseDown ran.
        let wasEditing = editingField != nil || textJustEnded
        commitTextEditing()
        if wasEditing { return }

        let raw = convert(event.locationInWindow, from: nil)
        guard imageRect.contains(raw) else { return }
        let p = clamp(raw)

        if currentTool == .text {
            beginTextEditing(at: p)
            return
        }
        current = Annotation(tool: currentTool, color: currentColor,
                             lineWidth: currentLineWidth, points: [p, p])
    }

    override func mouseDragged(with event: NSEvent) {
        guard current != nil else { return }
        let p = clamp(convert(event.locationInWindow, from: nil))
        if currentTool == .pen || currentTool == .highlighter {
            current?.points.append(p)
        } else {
            current?.points[1] = p
        }
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard let c = current else { return }
        current = nil
        // discard tiny/empty shapes
        if c.tool == .pen || c.tool == .highlighter {
            if c.points.count > 1 { annotations.append(c) }
        } else if c.points.count >= 2 {
            let d = hypot(c.points[0].x - c.points[1].x, c.points[0].y - c.points[1].y)
            if d > 3 { annotations.append(c) }
        }
        needsDisplay = true
    }

    // Text editing

    private func beginTextEditing(at p: NSPoint) {
        let field = NSTextField(frame: NSRect(x: p.x, y: p.y, width: 220, height: currentLineWidth * 6 + 20))
        field.font = NSFont.systemFont(ofSize: max(18, currentLineWidth * 6), weight: .semibold)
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
    }

    func commitTextEditing() {
        guard let field = editingField else { return }
        let text = field.stringValue
        if !text.isEmpty {
            var a = Annotation(tool: .text, color: currentColor,
                               lineWidth: currentLineWidth, points: [editingOrigin])
            a.text = text
            a.fontSize = max(18, currentLineWidth * 6)
            annotations.append(a)
        }
        field.removeFromSuperview()
        editingField = nil
        window?.makeFirstResponder(self)
        needsDisplay = true
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        commitTextEditing()
        // Mark that a field was just closed, so a click that caused the focus
        // loss doesn't open a new field in the same event. Reset next runloop.
        textJustEnded = true
        DispatchQueue.main.async { [weak self] in self?.textJustEnded = false }
    }

    // Esc and Enter while editing text → commit and close the field.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:))
            || selector == #selector(NSResponder.insertNewline(_:)) {
            commitTextEditing()
            return true
        }
        return false
    }

    // Keyboard

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Esc
            window?.performClose(nil)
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
                onCopy?()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    func undo() {
        if editingField != nil { commitTextEditing(); return }
        if !annotations.isEmpty { annotations.removeLast(); needsDisplay = true }
    }

    func clearAll() {
        editingField?.removeFromSuperview()
        editingField = nil
        annotations.removeAll()
        needsDisplay = true
    }

    // Export: render base image + annotations at full pixel resolution

    func renderComposite() -> NSBitmapImageRep? {
        commitTextEditing()
        let pw = Int(pixelSize.width.rounded())
        let ph = Int(pixelSize.height.rounded())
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
        image.draw(in: NSRect(x: 0, y: 0, width: pw, height: ph))
        let r = imageRect
        let scale = r.width > 0 ? pixelSize.width / r.width : 1
        for a in annotations { drawAnnotation(a, scale: scale, offset: r.origin) }
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    func compositePNG() -> Data? {
        renderComposite()?.representation(using: .png, properties: [:])
    }

    // Combine a newly captured image below the current content. The existing
    // content (base image + annotations) is flattened into the new base image,
    // so there are no coordinate-mapping issues. Images are centered
    // horizontally when their widths differ.
    func appendBelow(_ newImage: NSImage, pixelSize newPx: NSSize) {
        guard let topRep = renderComposite() else { return }
        let topImg = NSImage(size: NSSize(width: topRep.pixelsWide, height: topRep.pixelsHigh))
        topImg.addRepresentation(topRep)
        let topPx = pixelSize

        let w = max(topPx.width, newPx.width)
        let h = topPx.height + newPx.height
        let pw = Int(w.rounded()), ph = Int(h.rounded())
        guard pw > 0, ph > 0,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pw, pixelsHigh: ph,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return }
        rep.size = NSSize(width: pw, height: ph)
        guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ctx
        ctx.imageInterpolation = .high
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: pw, height: ph).fill()
        // Non-flipped: y=0 is the bottom, so the new image goes at the bottom.
        newImage.draw(in: NSRect(x: (w - newPx.width) / 2, y: 0,
                                 width: newPx.width, height: newPx.height))
        topImg.draw(in: NSRect(x: (w - topPx.width) / 2, y: newPx.height,
                               width: topPx.width, height: topPx.height))
        NSGraphicsContext.restoreGraphicsState()

        let combined = NSImage(size: NSSize(width: pw, height: ph))
        combined.addRepresentation(rep)
        image = combined
        pixelSize = NSSize(width: pw, height: ph)
        annotations.removeAll()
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
        window.center()
        window.makeFirstResponder(annotationView)
        annotationView.onCopy = { [weak self] in self?.copyAction() }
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
        window.setContentSize(NSSize(width: disp.width, height: disp.height + toolbarH))
        content.frame = NSRect(x: 0, y: 0, width: disp.width, height: disp.height + toolbarH)
        annotationView.frame = NSRect(x: 0, y: 0, width: disp.width, height: disp.height)
        toolbarView.frame = NSRect(x: 0, y: disp.height, width: disp.width, height: toolbarH)
        window.center()
        annotationView.needsDisplay = true
    }

    private func buildToolbar(y: CGFloat, width: CGFloat, height: CGFloat) -> NSView {
        let bar = NSVisualEffectView(frame: NSRect(x: 0, y: y, width: width, height: height))
        bar.material = .titlebar
        bar.blendingMode = .withinWindow
        bar.state = .active

        let stack = NSStackView(frame: bar.bounds)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        stack.autoresizingMask = [.width, .height]

        // Tool selector
        let tools = NSSegmentedControl(labels: ["矢印", "□", "○", "ペン", "蛍光", "T"],
                                       trackingMode: .selectOne,
                                       target: self, action: #selector(toolChanged(_:)))
        tools.selectedSegment = 0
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
        stack.addArrangedSubview(slider)

        stack.addArrangedSubview(NSView()) // flexible spacer

        func makeButton(_ title: String, _ action: Selector) -> NSButton {
            let b = NSButton(title: title, target: self, action: action)
            b.bezelStyle = .rounded
            return b
        }
        stack.addArrangedSubview(makeButton("元に戻す ⌘Z", #selector(undoAction)))
        stack.addArrangedSubview(makeButton("全消去", #selector(clearAction)))
        stack.addArrangedSubview(makeButton("コピー ⌘C", #selector(copyAction)))
        let save = makeButton("保存…", #selector(saveAction))
        save.keyEquivalent = "\r"
        stack.addArrangedSubview(save)

        bar.addSubview(stack)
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
        annotationView.currentLineWidth = CGFloat(sender.doubleValue)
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
    func keep(_ c: PreviewWindowController) { controllers.insert(c); active = c }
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
        menu.addItem(makeItem("終了", #selector(quit), "q"))
        statusItem.menu = menu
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
