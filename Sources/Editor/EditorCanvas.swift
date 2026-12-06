import SwiftUI
import AppKit
import Combine

/// Where the document sits inside the canvas, and the maths between view
/// points and image pixels.
struct CanvasLayout: Equatable {
    var scale: CGFloat = 1
    var docOrigin: CGPoint = .zero
    var docSize: CGSize = .zero
    /// Padding in pixels around the image inside the document.
    var pad: CGFloat = 0

    /// How many times its real size a small shot may be enlarged to.
    static let maxEnlargement: CGFloat = 4

    func viewPoint(fromPX px: CGPoint) -> CGPoint {
        CGPoint(x: docOrigin.x + (px.x + pad) * scale, y: docOrigin.y + (px.y + pad) * scale)
    }

    func pxPoint(fromView view: CGPoint) -> CGPoint {
        CGPoint(x: (view.x - docOrigin.x) / scale - pad, y: (view.y - docOrigin.y) / scale - pad)
    }

    func viewRect(fromPX rect: CGRect) -> CGRect {
        CGRect(origin: viewPoint(fromPX: rect.origin),
               size: CGSize(width: rect.width * scale, height: rect.height * scale))
    }

    static func compute(for state: EditorState, in size: CGSize, backingScale: CGFloat) -> CanvasLayout {
        let pad = state.padding
        let doc = state.documentSize
        let margin: CGFloat = 24
        let availW = max(100, size.width - margin * 2)
        let availH = max(100, size.height - margin * 2)
        // A shot larger than the window is shrunk to fit. A smaller one is
        // enlarged to fill it, since a small shot left at its real size in
        // the middle of a big window is hard to mark up, but only so far: a
        // tiny shot blown up without limit is mush. With filling off, a shot
        // is never shown past one image pixel per screen pixel.
        let actual = 1 / max(1, state.captureScale)
        let limit = state.fillsWindow ? actual * CanvasLayout.maxEnlargement : actual
        let scale = min(availW / doc.width, availH / doc.height, limit)
        let viewW = doc.width * scale
        let viewH = doc.height * scale
        // On whole screen pixels, so a shot shown at full size is copied to
        // the screen pixel for pixel instead of being resampled.
        let backing = max(1, backingScale)
        let origin = CGPoint(x: ((size.width - viewW) / 2 * backing).rounded() / backing,
                             y: ((size.height - viewH) / 2 * backing).rounded() / backing)
        return CanvasLayout(scale: scale, docOrigin: origin,
                            docSize: CGSize(width: viewW, height: viewH), pad: pad)
    }
}

/// The canvas and, while a label is being typed, the text field over it.
struct EditorCanvasView: View {
    @ObservedObject var state: EditorState
    @FocusState private var textFocused: Bool
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        GeometryReader { geo in
            let layout = CanvasLayout.compute(for: state, in: geo.size, backingScale: displayScale)
            ZStack(alignment: .topLeading) {
                CanvasHost(state: state)
                textEditingOverlay(layout: layout)
            }
            .preference(key: EditorZoomKey.self, value: layout.scale)
        }
    }

    @ViewBuilder
    private func textEditingOverlay(layout: CanvasLayout) -> some View {
        if let editingID = state.editingTextID, let annotation = state.annotation(with: editingID) {
            let origin = layout.viewPoint(fromPX: annotation.start)
            TextField("Text", text: $state.editingText, axis: .horizontal)
                .textFieldStyle(.plain)
                .font(.system(size: annotation.fontSize * layout.scale, weight: .semibold))
                .foregroundColor(Color(nsColor: annotation.color))
                .background(Color.black.opacity(0.25))
                .focused($textFocused)
                .fixedSize()
                .offset(x: origin.x, y: origin.y)
                .onAppear { textFocused = true }
                .onSubmit { state.commitTextEditing() }
                .onExitCommand { state.commitTextEditing() }
        }
    }
}

private struct CanvasHost: NSViewRepresentable {
    let state: EditorState

    func makeNSView(context: Context) -> EditorCanvasNSView { EditorCanvasNSView(state: state) }
    func updateNSView(_ view: EditorCanvasNSView, context: Context) {}
}

/// The bitmap the canvas paints into. It owns its memory so the part that was
/// just painted can be handed to the view as an image without copying it.
final class CanvasBuffer {
    let width: Int
    let height: Int
    let backing: CGFloat
    let context: CGContext
    private let memory: UnsafeMutableRawPointer
    private let bytesPerRow: Int
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

    init?(width: Int, height: Int, backing: CGFloat) {
        let bytesPerRow = width * 4
        let memory = UnsafeMutableRawPointer.allocate(byteCount: bytesPerRow * height, alignment: 64)
        guard let context = CGContext(data: memory, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: bytesPerRow, space: CanvasBuffer.colorSpace,
                                      bitmapInfo: CanvasBuffer.bitmapInfo) else {
            memory.deallocate()
            return nil
        }
        // View points, top left origin, with the view's corner at the bitmap's.
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: backing, y: -backing)
        self.width = width
        self.height = height
        self.backing = backing
        self.context = context
        self.memory = memory
        self.bytesPerRow = bytesPerRow
    }

    deinit { memory.deallocate() }

    /// Copies `device` (device pixels, top left origin) from a buffer of the
    /// same size, row by row.
    func copy(_ device: CGRect, from other: CanvasBuffer) {
        guard other.width == width, other.height == height else { return }
        let x = max(0, Int(device.minX)), y = max(0, Int(device.minY))
        let w = min(width - x, Int(device.width)), h = min(height - y, Int(device.height))
        guard w > 0, h > 0 else { return }
        for row in y..<(y + h) {
            let offset = row * bytesPerRow + x * 4
            memcpy(memory + offset, other.memory + offset, w * 4)
        }
    }

    /// The pixels of `device` (device pixels, top left origin) as an image
    /// that reads straight from the buffer. Only good until the next paint,
    /// which is all the caller needs: it is drawn to the view and dropped.
    func image(of device: CGRect) -> CGImage? {
        let x = max(0, Int(device.minX)), y = max(0, Int(device.minY))
        let w = min(width - x, Int(device.width)), h = min(height - y, Int(device.height))
        guard w > 0, h > 0,
              let provider = CGDataProvider(dataInfo: nil, data: memory + y * bytesPerRow + x * 4,
                                            size: (h - 1) * bytesPerRow + w * 4,
                                            releaseData: { _, _, _ in }) else { return nil }
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
                       space: CanvasBuffer.colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CanvasBuffer.bitmapInfo),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Draws the document and turns the mouse into marks.
///
/// This is an AppKit view on purpose. While a mark is drawn or moved, only the
/// mark being worked on changes, so only the rectangle around it is repainted
/// and nothing is published: the toolbar, the status bar, and the rest of the
/// shot are left alone until the mouse comes up. The SwiftUI canvas this
/// replaces redrew the whole shot and every mark, and re-evaluated the whole
/// window, on every mouse move.
class EditorCanvasNSView: NSView {
    private enum DragMode {
        case none
        case draft
        case move
        case handle(Int) // 0 start, 1 end, or corner index for boxes
        case crop
    }

    let state: EditorState
    private(set) var layout = CanvasLayout()
    private var subscription: AnyCancellable?
    private var refreshPending = false
    private var cursorTool: EditorTool?

    // The mark in hand. It lives here, not in the document, until the mouse
    // comes up: that is what keeps a drag from publishing a change per move.
    private var dragMode: DragMode = .none
    private var draft: Annotation?
    /// A working copy of the selected mark while it is moved or resized.
    private var live: Annotation?
    private var liveChanged = false
    private var liveCrop: CGRect?
    private var gestureStartPX: CGPoint = .zero
    private var lastPX: CGPoint = .zero

    init(state: EditorState) {
        self.state = state
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        // objectWillChange fires before the change lands, so the repaint is
        // put off to the next turn of the run loop, and a burst of changes
        // costs one repaint.
        subscription = state.objectWillChange.sink { [weak self] _ in self?.scheduleRefresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    // MARK: Layout

    private func scheduleRefresh() {
        guard !refreshPending else { return }
        refreshPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshPending = false
            self.refresh()
        }
    }

    func refresh() {
        layout = CanvasLayout.compute(for: state, in: bounds.size,
                                      backingScale: window?.backingScaleFactor ?? 2)
        needsDisplay = true
        if cursorTool != state.tool {
            cursorTool = state.tool
            window?.invalidateCursorRects(for: self)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        refresh()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        refresh()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        // Resizing draws the shot at draft quality; this is the clean pass.
        needsDisplay = true
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: state.tool == .select ? .arrow : .crosshair)
    }

    // MARK: Drawing

    /// Stored marks from `first` up as they should be painted right now: the
    /// one being typed is left to the text field, the one in hand replaces
    /// its stored self, and a new one goes on top.
    private func painted(from first: Int) -> [Annotation] {
        var visible = state.annotations[first...].filter { $0.id != state.editingTextID }
        if let live, let index = visible.firstIndex(where: { $0.id == live.id }) {
            visible[index] = live
        }
        if let draft { visible.append(draft) }
        return visible
    }

    /// The canvas paints into its own bitmap and copies the repainted part to
    /// the view. Shadows are why: Core Graphics sizes them in the context's
    /// base space, which in a view's context is whatever AppKit set up (in a
    /// Retina window, device pixels, so half the intended size). A bitmap of
    /// our own is the same kind of context the export draws into, so the
    /// screen shows exactly what the saved file will hold.
    private var buffer: CanvasBuffer?

    private func buffer(backing: CGFloat) -> CanvasBuffer? {
        let width = Int((bounds.width * backing).rounded(.up))
        let height = Int((bounds.height * backing).rounded(.up))
        guard width > 0, height > 0 else { return nil }
        if let buffer, buffer.backing == backing, buffer.width >= width, buffer.height >= height,
           buffer.width - width < 512, buffer.height - height < 512 {
            return buffer
        }
        // Some slack, so resizing the window does not allocate on every step.
        buffer = CanvasBuffer(width: width + 128, height: height + 128, backing: backing)
        return buffer
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let target = NSGraphicsContext.current?.cgContext else { return }
        let backing = window?.backingScaleFactor ?? 2
        guard let buffer = buffer(backing: backing) else { return }
        // Whole device pixels, so the copy below is a straight copy.
        let rect = dirtyRect.intersection(bounds)
        let device = CGRect(x: rect.minX * backing, y: rect.minY * backing,
                            width: rect.width * backing, height: rect.height * backing).integral
        let area = CGRect(x: device.minX / backing, y: device.minY / backing,
                          width: device.width / backing, height: device.height / backing)
        guard !area.isEmpty else { return }

        paint(area, device: device, into: buffer)

        guard let image = buffer.image(of: device) else { return }
        target.saveGState()
        target.interpolationQuality = .none
        target.translateBy(x: area.minX, y: area.maxY)
        target.scaleBy(x: 1, y: -1)
        target.draw(image, in: CGRect(origin: .zero, size: area.size))
        target.restoreGState()
    }

    /// The canvas colour, the backdrop, the shot, and every mark under the
    /// one in hand, at the size shown. Scaling the shot well and laying soft
    /// shadows under large marks are what a repaint costs, more so when a
    /// small shot is enlarged, and none of that changes while a mark is drawn
    /// or moved. So it is painted once per change to the document, and a
    /// repaint copies the part it needs and draws only what is in hand.
    private var kept: CanvasBuffer?
    private var keptFor: (image: CGImage, layout: CanvasLayout, revision: Int, marks: Int, typing: UUID?)?

    private func kept(matching buffer: CanvasBuffer, marks: Int) -> CanvasBuffer? {
        let fits = kept.map { $0.width == buffer.width && $0.height == buffer.height && $0.backing == buffer.backing } ?? false
        if fits, let kept, let made = keptFor, made.image === state.baseImage, made.layout == layout,
           made.revision == state.documentRevision, made.marks == marks, made.typing == state.editingTextID {
            return kept
        }
        guard let fresh = fits ? kept : CanvasBuffer(width: buffer.width, height: buffer.height,
                                                     backing: buffer.backing) else { return nil }
        let cg = fresh.context
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        defer { NSGraphicsContext.current = previous }
        cg.saveGState()
        cg.setFillColor(EditorPalette.canvas.cgColor)
        cg.fill(CGRect(x: 0, y: 0, width: CGFloat(fresh.width) / fresh.backing,
                       height: CGFloat(fresh.height) / fresh.backing))
        if layout.scale > 0 {
            cg.translateBy(x: layout.docOrigin.x, y: layout.docOrigin.y)
            cg.scaleBy(x: layout.scale, y: layout.scale)
            cg.clip(to: CGRect(origin: .zero, size: state.documentSize))
            EditorRenderer.drawDocument(state, annotations: state.annotations[..<marks].filter { $0.id != state.editingTextID },
                                        shadowScale: layout.scale * fresh.backing)
        }
        cg.restoreGState()
        kept = fresh
        keptFor = (state.baseImage, layout, state.documentRevision, marks, state.editingTextID)
        return fresh
    }

    private func paint(_ area: CGRect, device: CGRect, into buffer: CanvasBuffer) {
        // Marks under the one being moved are kept; it and those over it are
        // drawn fresh. With nothing being moved, every stored mark is kept.
        let stored = state.annotations.count
        let inHand = live.flatMap { live in state.annotations.firstIndex { $0.id == live.id } } ?? stored
        // While the window is resized the zoom changes on every step, so the
        // shot is drawn straight in at draft quality and nothing is kept.
        let kept = inLiveResize ? nil : kept(matching: buffer, marks: inHand)
        let cg = buffer.context
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: true)
        defer { NSGraphicsContext.current = previous }

        cg.saveGState()
        defer { cg.restoreGState() }
        cg.clip(to: area)
        if let kept {
            buffer.copy(device, from: kept)
        } else {
            cg.setFillColor(EditorPalette.canvas.cgColor)
            cg.fill(area)
        }
        guard layout.scale > 0 else { return }

        cg.translateBy(x: layout.docOrigin.x, y: layout.docOrigin.y)
        cg.scaleBy(x: layout.scale, y: layout.scale)
        let visible = CGRect(x: (area.minX - layout.docOrigin.x) / layout.scale,
                             y: (area.minY - layout.docOrigin.y) / layout.scale,
                             width: area.width / layout.scale, height: area.height / layout.scale)
        cg.clip(to: CGRect(origin: .zero, size: state.documentSize))
        let shadowScale = layout.scale * buffer.backing
        if kept == nil {
            EditorRenderer.drawBackdrop(state, shadowScale: shadowScale, visible: visible, quality: .low)
        }
        EditorRenderer.drawMarks(state, annotations: painted(from: kept == nil ? 0 : inHand),
                                 shadowScale: shadowScale, visible: visible)
        drawCropOverlay(in: cg)
        drawSelectionChrome(in: cg)
    }

    private func drawCropOverlay(in cg: CGContext) {
        guard state.tool == .crop, let crop = liveCrop ?? state.cropDraft else { return }
        let pad = layout.pad
        let rect = crop.offsetBy(dx: pad, dy: pad)
        cg.saveGState()
        cg.addRect(CGRect(origin: .zero, size: state.documentSize))
        cg.addRect(rect)
        cg.setFillColor(NSColor.black.withAlphaComponent(0.5).cgColor)
        cg.fillPath(using: .evenOdd)
        let unit = 1 / layout.scale
        cg.setStrokeColor(NSColor.white.cgColor)
        cg.setLineWidth(1.5 * unit)
        cg.setLineDash(phase: 0, lengths: [6 * unit, 4 * unit])
        cg.stroke(rect)
        cg.restoreGState()
    }

    private func drawSelectionChrome(in cg: CGContext) {
        guard state.tool == .select, let annotation = selectedAnnotation else { return }
        let pad = layout.pad
        let unit = 1 / layout.scale
        let accent = NSColor.controlAccentColor
        cg.saveGState()
        if !isPointKind(annotation.kind) {
            let box = annotation.boundingRect.insetBy(dx: -6 * unit, dy: -6 * unit).offsetBy(dx: pad, dy: pad)
            cg.setStrokeColor(accent.withAlphaComponent(0.8).cgColor)
            cg.setLineWidth(unit)
            cg.setLineDash(phase: 0, lengths: [5 * unit, 4 * unit])
            cg.stroke(box)
            cg.setLineDash(phase: 0, lengths: [])
        }
        let radius = handleRadiusPX
        for handle in handlePoints(for: annotation) {
            let rect = CGRect(x: handle.x + pad - radius, y: handle.y + pad - radius,
                              width: radius * 2, height: radius * 2)
            cg.setFillColor(NSColor.white.cgColor)
            cg.fillEllipse(in: rect)
            cg.setStrokeColor(accent.cgColor)
            cg.setLineWidth(1.5 * unit)
            cg.strokeEllipse(in: rect)
        }
        cg.restoreGState()
    }

    /// The selected mark as it is right now, mid drag included.
    private var selectedAnnotation: Annotation? {
        if let live { return live }
        return state.selectedID.flatMap { state.annotation(with: $0) }
    }

    private func isPointKind(_ kind: Annotation.Kind) -> Bool {
        kind == .text || kind == .counter
    }

    /// Handles keep their size on screen however far the shot is zoomed out,
    /// so they stay easy to grab on a large capture.
    private var handleRadiusPX: CGFloat { 5.5 / layout.scale }

    private func handlePoints(for annotation: Annotation) -> [CGPoint] {
        switch annotation.kind {
        case .line, .arrow:
            return [annotation.start, annotation.end]
        case .rect, .ellipse, .highlight, .redact, .pixelate:
            let rect = annotation.boundingRect
            return [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                    CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)]
        default:
            return []
        }
    }

    /// Repaints the part of the view that covers `rect`, given in image pixels.
    private func invalidate(px rect: CGRect) {
        // Room for the handles and the dashed box around a selection.
        setNeedsDisplay(layout.viewRect(fromPX: rect).insetBy(dx: -14, dy: -14).integral)
    }

    // MARK: Mouse

    private func pxPoint(of event: NSEvent) -> CGPoint {
        layout.pxPoint(fromView: convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        let px = pxPoint(of: event)
        beginDrag(at: px, clickCount: event.clickCount)
        continueDrag(to: px, constrain: event.modifierFlags.contains(.shift))
    }

    override func mouseDragged(with event: NSEvent) {
        continueDrag(to: pxPoint(of: event), constrain: event.modifierFlags.contains(.shift))
    }

    override func mouseUp(with event: NSEvent) {
        endDrag(at: pxPoint(of: event))
    }

    private func beginDrag(at px: CGPoint, clickCount: Int) {
        gestureStartPX = px
        lastPX = px
        liveChanged = false
        dragMode = .none

        if state.editingTextID != nil {
            state.commitTextEditing()
        }

        switch state.tool {
        case .select:
            if let annotation = selectedAnnotation {
                for (index, handle) in handlePoints(for: annotation).enumerated()
                where hypot(handle.x - px.x, handle.y - px.y) <= handleRadiusPX * 1.6 {
                    live = annotation
                    dragMode = .handle(index)
                    return
                }
            }
            let tolerance = 6 / layout.scale
            if let hit = state.annotations.reversed().first(where: { $0.hitTest(px, tolerance: tolerance) }) {
                if hit.kind == .text, clickCount == 2 {
                    state.beginTextEditing(hit.id)
                    return
                }
                if state.selectedID != hit.id { state.selectedID = hit.id }
                live = hit
                dragMode = .move
            } else if state.selectedID != nil {
                state.selectedID = nil
            }

        case .crop:
            let start = clampToImage(px)
            gestureStartPX = start
            liveCrop = CGRect(origin: start, size: .zero)
            dragMode = .crop

        case .text, .counter:
            break

        default:
            var draft = Annotation(kind: kind(for: state.tool), start: px, end: px)
            // A bar starts black whatever colour the pen is; it can be
            // recoloured like any other mark once it is selected.
            draft.color = state.tool == .redact ? .black : state.color
            draft.lineWidth = state.strokePixels
            draft.fontSize = state.fontPixels
            if state.tool == .freehand { draft.path = [px] }
            self.draft = draft
            dragMode = .draft
        }
    }

    private func continueDrag(to point: CGPoint, constrain: Bool) {
        switch dragMode {
        case .draft:
            guard var draft else { break }
            let before = draft.drawBounds
            if draft.kind == .freehand {
                // Points closer than a screen point apart only add jitter.
                if let last = draft.path.last, hypot(point.x - last.x, point.y - last.y) < 1 / layout.scale { break }
                draft.path.append(point)
                draft.end = point
                self.draft = draft
                // Only the tail of the stroke changed.
                let tail = draft.path.suffix(4)
                let xs = tail.map(\.x), ys = tail.map(\.y)
                let margin = draft.lineWidth + draft.shadowBlur * 2.5 + 2
                invalidate(px: CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!,
                                      height: ys.max()! - ys.min()!).insetBy(dx: -margin, dy: -margin))
            } else {
                draft.end = constrain ? constrained(point, from: draft.start, kind: draft.kind) : point
                self.draft = draft
                invalidate(px: before.union(draft.drawBounds))
            }

        case .move:
            guard var live else { break }
            let delta = CGPoint(x: point.x - lastPX.x, y: point.y - lastPX.y)
            guard delta.x != 0 || delta.y != 0 else { break }
            let before = live.drawBounds
            live.translate(by: delta)
            self.live = live
            liveChanged = true
            invalidate(px: before.union(live.drawBounds))

        case .handle(let index):
            guard var live else { break }
            guard point != lastPX else { break }
            let before = live.drawBounds
            switch live.kind {
            case .line, .arrow:
                if index == 0 {
                    live.start = constrain ? constrained(point, from: live.end, kind: live.kind) : point
                } else {
                    live.end = constrain ? constrained(point, from: live.start, kind: live.kind) : point
                }
            default:
                let rect = live.boundingRect
                var minX = rect.minX, minY = rect.minY, maxX = rect.maxX, maxY = rect.maxY
                switch index {
                case 0: minX = point.x; minY = point.y
                case 1: maxX = point.x; minY = point.y
                case 2: minX = point.x; maxY = point.y
                default: maxX = point.x; maxY = point.y
                }
                live.start = CGPoint(x: min(minX, maxX), y: min(minY, maxY))
                live.end = CGPoint(x: max(minX, maxX), y: max(minY, maxY))
            }
            self.live = live
            liveChanged = true
            invalidate(px: before.union(live.drawBounds))

        case .crop:
            let px = clampToImage(point)
            let before = liveCrop ?? .zero
            let crop = CGRect(x: min(gestureStartPX.x, px.x), y: min(gestureStartPX.y, px.y),
                              width: abs(px.x - gestureStartPX.x), height: abs(px.y - gestureStartPX.y))
            liveCrop = crop
            if state.cropDraft != nil {
                // An earlier crop is still on screen; the whole dim layer moves.
                needsDisplay = true
            } else {
                invalidate(px: before.union(crop))
            }

        case .none:
            break
        }
        lastPX = point
    }

    private func endDrag(at px: CGPoint) {
        let mode = dragMode
        dragMode = .none

        switch state.tool {
        case .text:
            let clamped = clampToImage(px)
            state.pushUndo()
            var annotation = Annotation(kind: .text, start: clamped, end: clamped)
            annotation.color = state.color
            annotation.fontSize = state.fontPixels
            state.annotations.append(annotation)
            state.beginTextEditing(annotation.id)
            return

        case .counter:
            let clamped = clampToImage(px)
            var annotation = Annotation(kind: .counter, start: clamped, end: clamped)
            annotation.color = state.color
            annotation.fontSize = state.fontPixels
            annotation.number = state.counterNext
            // Commit snapshots counterNext before it advances so undo restores the number.
            state.commit(annotation)
            state.counterNext += 1
            return

        default:
            break
        }

        switch mode {
        case .draft:
            guard let draft else { break }
            self.draft = nil
            let size = draft.boundingRect
            let bigEnough = draft.kind == .freehand
                ? draft.path.count > 2
                : (size.width > 3 || size.height > 3 || hypot(draft.end.x - draft.start.x, draft.end.y - draft.start.y) > 3)
            if bigEnough {
                state.commit(draft)
            } else {
                invalidate(px: draft.drawBounds)
            }

        case .move, .handle:
            guard let live else { break }
            self.live = nil
            if liveChanged, let index = state.annotations.firstIndex(where: { $0.id == live.id }) {
                state.pushUndo()
                state.annotations[index] = live
            }

        case .crop:
            let crop = liveCrop
            liveCrop = nil
            // Too small to be a crop: a stray click clears the last one instead.
            if let crop, crop.width >= 8, crop.height >= 8 {
                state.cropDraft = crop
            } else if state.cropDraft != nil {
                state.cropDraft = nil
            } else {
                needsDisplay = true
            }

        case .none:
            break
        }
    }

    /// With Shift held, lines and arrows snap to 45 degree steps, and
    /// rectangles and ellipses become squares and circles.
    private func constrained(_ point: CGPoint, from anchor: CGPoint, kind: Annotation.Kind) -> CGPoint {
        let dx = point.x - anchor.x, dy = point.y - anchor.y
        switch kind {
        case .line, .arrow:
            let step = CGFloat.pi / 4
            let angle = (atan2(dy, dx) / step).rounded() * step
            let length = hypot(dx, dy)
            return CGPoint(x: anchor.x + cos(angle) * length, y: anchor.y + sin(angle) * length)
        case .rect, .ellipse:
            let side = max(abs(dx), abs(dy))
            return CGPoint(x: anchor.x + (dx < 0 ? -side : side), y: anchor.y + (dy < 0 ? -side : side))
        default:
            return point
        }
    }

    private func clampToImage(_ px: CGPoint) -> CGPoint {
        CGPoint(x: min(max(0, px.x), state.pixelWidth), y: min(max(0, px.y), state.pixelHeight))
    }

    private func kind(for tool: EditorTool) -> Annotation.Kind {
        switch tool {
        case .arrow: return .arrow
        case .line: return .line
        case .rect: return .rect
        case .ellipse: return .ellipse
        case .freehand: return .freehand
        case .highlight: return .highlight
        case .redact: return .redact
        case .pixelate: return .pixelate
        default: return .rect
        }
    }
}
