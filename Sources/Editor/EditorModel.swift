import AppKit
import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

enum EditorTool: String, CaseIterable, Identifiable {
    case select, arrow, line, rect, ellipse, freehand, highlight, text, counter, redact, pixelate, crop
    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .select: return "cursorarrow"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rect: return "rectangle"
        case .ellipse: return "circle"
        case .freehand: return "scribble"
        case .highlight: return "highlighter"
        case .text: return "textformat"
        case .counter: return "1.circle"
        case .redact: return "rectangle.fill"
        case .pixelate: return "checkerboard.rectangle"
        case .crop: return "crop"
        }
    }

    var help: String {
        let name: String
        switch self {
        case .select: name = "Select and move"
        case .arrow: name = "Arrow"
        case .line: name = "Line"
        case .rect: name = "Rectangle"
        case .ellipse: name = "Ellipse"
        case .freehand: name = "Freehand pen"
        case .highlight: name = "Highlighter"
        case .text: name = "Text"
        case .counter: name = "Numbered counter"
        case .redact: name = "Redact with a solid bar"
        case .pixelate: name = "Pixelate area"
        case .crop: name = "Crop"
        }
        return "\(name) (\(key.uppercased()))"
    }

    /// Single key that switches to the tool while the canvas has focus.
    var key: String {
        switch self {
        case .select: return "v"
        case .arrow: return "a"
        case .line: return "l"
        case .rect: return "r"
        case .ellipse: return "o"
        case .freehand: return "p"
        case .highlight: return "h"
        case .text: return "t"
        case .counter: return "n"
        case .redact: return "b"
        case .pixelate: return "x"
        case .crop: return "c"
        }
    }
}

struct Annotation: Identifiable {
    /// `redact` is an opaque bar. `pixelate` is a mosaic that only looks like
    /// pixelation: its squares are made from the area's background colour and
    /// noise, never from the pixels underneath, so nothing can be read back.
    enum Kind { case arrow, line, rect, ellipse, freehand, highlight, text, counter, redact, pixelate }

    let id: UUID
    var kind: Kind
    /// All geometry lives in image pixel space with a top left origin.
    var start: CGPoint
    var end: CGPoint
    var path: [CGPoint] = []
    var text: String = ""
    var number: Int = 0
    var color: NSColor = .systemRed
    var lineWidth: CGFloat = 6
    var fontSize: CGFloat = 34
    /// Fixes the mosaic's noise, so a pixelated area looks the same on every
    /// redraw and in the exported file.
    var seed = UInt64.random(in: .min ... .max)

    init(kind: Kind, start: CGPoint, end: CGPoint) {
        self.id = UUID()
        self.kind = kind
        self.start = start
        self.end = end
    }

    var boundingRect: CGRect {
        switch kind {
        case .freehand:
            guard !path.isEmpty else { return CGRect(origin: start, size: .zero) }
            let xs = path.map(\.x), ys = path.map(\.y)
            return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        case .text:
            let size = textSize
            return CGRect(x: start.x, y: start.y, width: size.width, height: size.height)
        case .counter:
            let r = counterRadius
            return CGRect(x: start.x - r, y: start.y - r, width: r * 2, height: r * 2)
        default:
            return CGRect(x: min(start.x, end.x), y: min(start.y, end.y),
                          width: abs(end.x - start.x), height: abs(end.y - start.y))
        }
    }

    var counterRadius: CGFloat { fontSize * 0.72 }

    /// Blur of the soft shadow under the ink, in image pixels. Zero for the
    /// kinds that are drawn flat.
    var shadowBlur: CGFloat {
        switch kind {
        case .line, .arrow, .rect, .ellipse, .freehand: return max(3, lineWidth * 1.1)
        case .text: return fontSize * 0.14
        case .counter: return counterRadius * 0.35
        case .highlight, .redact, .pixelate: return 0
        }
    }

    /// Everything the mark paints, ink and shadow. The canvas repaints only
    /// this much while a mark is drawn or moved, and the renderer sizes the
    /// shadow layer to it instead of to the whole shot.
    var drawBounds: CGRect {
        let reach: CGFloat
        switch kind {
        case .arrow: reach = max(lineWidth * 1.9, 8) + lineWidth
        case .line, .rect, .ellipse, .freehand: reach = lineWidth
        case .text, .counter: reach = 2
        case .highlight, .redact, .pixelate: reach = 1
        }
        let margin = reach + shadowBlur * 2.5 + 2
        return boundingRect.insetBy(dx: -margin, dy: -margin)
    }

    var textSize: CGSize {
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize, weight: .semibold)]
        let measured = (text.isEmpty ? "Text" : text).size(withAttributes: attributes)
        return CGSize(width: measured.width + 8, height: measured.height + 4)
    }

    func hitTest(_ point: CGPoint, tolerance: CGFloat) -> Bool {
        switch kind {
        case .line, .arrow:
            return distanceToSegment(point, start, end) <= tolerance + lineWidth
        case .rect, .ellipse:
            let outer = boundingRect.insetBy(dx: -tolerance, dy: -tolerance)
            let inner = boundingRect.insetBy(dx: tolerance + lineWidth, dy: tolerance + lineWidth)
            return outer.contains(point) && !(inner.width > 0 && inner.height > 0 && inner.contains(point))
        case .highlight, .redact, .pixelate:
            return boundingRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        case .freehand:
            return path.contains { hypot($0.x - point.x, $0.y - point.y) <= tolerance + lineWidth * 2 }
        case .text, .counter:
            return boundingRect.insetBy(dx: -tolerance, dy: -tolerance).contains(point)
        }
    }

    private func distanceToSegment(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let abx = b.x - a.x, aby = b.y - a.y
        let lengthSquared = abx * abx + aby * aby
        guard lengthSquared > 0 else { return hypot(p.x - a.x, p.y - a.y) }
        var t = ((p.x - a.x) * abx + (p.y - a.y) * aby) / lengthSquared
        t = max(0, min(1, t))
        let proj = CGPoint(x: a.x + t * abx, y: a.y + t * aby)
        return hypot(p.x - proj.x, p.y - proj.y)
    }

    mutating func translate(by delta: CGPoint) {
        start.x += delta.x; start.y += delta.y
        end.x += delta.x; end.y += delta.y
        path = path.map { CGPoint(x: $0.x + delta.x, y: $0.y + delta.y) }
    }
}

struct BackgroundConfig {
    var enabled = false
    var presetIndex = 0
    /// Padding in image points, multiplied by the capture scale on render.
    var padding: CGFloat = 48
    var cornerRadius: CGFloat = 12
    var shadow = true

    static let presets: [[NSColor]] = [
        [NSColor(red: 0.35, green: 0.32, blue: 0.98, alpha: 1), NSColor(red: 0.85, green: 0.32, blue: 0.85, alpha: 1)],
        [NSColor(red: 0.10, green: 0.55, blue: 0.95, alpha: 1), NSColor(red: 0.15, green: 0.90, blue: 0.75, alpha: 1)],
        [NSColor(red: 0.98, green: 0.55, blue: 0.25, alpha: 1), NSColor(red: 0.95, green: 0.25, blue: 0.45, alpha: 1)],
        [NSColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 1), NSColor(red: 0.22, green: 0.24, blue: 0.30, alpha: 1)],
        [NSColor(red: 0.92, green: 0.92, blue: 0.94, alpha: 1), NSColor(red: 0.80, green: 0.82, blue: 0.88, alpha: 1)],
        [NSColor(red: 0.16, green: 0.55, blue: 0.35, alpha: 1), NSColor(red: 0.55, green: 0.85, blue: 0.40, alpha: 1)]
    ]
}

/// Observable editor document.
final class EditorState: ObservableObject {
    @Published var baseImage: CGImage { didSet { documentRevision &+= 1 } }
    /// Goes up whenever what would be exported changes. Switching tools,
    /// selecting, and typing do not count, so a result rendered ahead of time
    /// stays good through them.
    private(set) var documentRevision = 0
    let captureScale: CGFloat
    var savedURL: URL?
    /// The on-disk file the capture came in as, saved folder or internal cache.
    /// Done and drag out write the edited result back over it, so everything
    /// that already points at this capture hands out the edited image.
    var sourceFileURL: URL?

    @Published var annotations: [Annotation] = [] { didSet { documentRevision &+= 1 } }
    // The last tool, colour, and stroke carry over to the next capture, so a
    // run of shots marked up the same way needs no setup each time.
    @Published var tool: EditorTool = EditorState.remembered.tool {
        didSet { if tool != .crop { UserDefaults.standard.set(tool.rawValue, forKey: "editorLastTool") } }
    }
    @Published var color: NSColor = EditorState.remembered.color {
        didSet {
            if let index = EditorState.palette.firstIndex(of: color) {
                UserDefaults.standard.set(index, forKey: "editorLastColor")
            }
        }
    }
    @Published var strokeChoice: CGFloat = EditorState.remembered.stroke {
        didSet { UserDefaults.standard.set(Double(strokeChoice), forKey: "editorLastStroke") }
    }
    @Published var selectedID: UUID?
    /// A shot smaller than the window is enlarged to fill it, which is the
    /// easier size to mark up. Off shows it at its real size. Remembered.
    @Published var fillsWindow: Bool = UserDefaults.standard.object(forKey: "editorFillsWindow") as? Bool ?? true {
        didSet { UserDefaults.standard.set(fillsWindow, forKey: "editorFillsWindow") }
    }
    @Published var cropDraft: CGRect?
    @Published var background = BackgroundConfig() { didSet { documentRevision &+= 1 } }
    @Published var editingTextID: UUID?
    /// What the text field holds while `editingTextID` is set.
    @Published var editingText = ""

    var counterNext = 1

    static let palette: [NSColor] = [
        .systemRed, .systemOrange, .systemYellow, .systemGreen,
        .systemBlue, .systemPurple, .systemPink, .white, .black
    ]

    private static var remembered: (tool: EditorTool, color: NSColor, stroke: CGFloat) {
        let defaults = UserDefaults.standard
        let tool = defaults.string(forKey: "editorLastTool").flatMap(EditorTool.init(rawValue:)) ?? .arrow
        let colorIndex = defaults.object(forKey: "editorLastColor") as? Int ?? 0
        let color = palette.indices.contains(colorIndex) ? palette[colorIndex] : .systemRed
        let stroke = defaults.object(forKey: "editorLastStroke") as? Double ?? 3
        return (tool == .crop ? .arrow : tool, color, CGFloat(stroke))
    }

    /// Switches tools the way the toolbar does: leaving crop drops the draft,
    /// and leaving select drops the selection.
    func choose(_ newTool: EditorTool) {
        tool = newTool
        if newTool != .crop { cropDraft = nil }
        if newTool != .select { selectedID = nil }
    }

    private struct Snapshot {
        var image: CGImage
        var annotations: [Annotation]
        var counterNext: Int
    }

    private var undoStack: [Snapshot] = []
    private var redoStack: [Snapshot] = []
    private var cachedSampler: ColorSampler?
    private var lastNudge: (id: UUID, time: TimeInterval)?

    init(capture: Capture) {
        self.baseImage = capture.image
        self.captureScale = max(1, capture.scale)
        self.savedURL = capture.savedURL
        self.sourceFileURL = capture.fileURL
    }

    var pixelWidth: CGFloat { CGFloat(baseImage.width) }
    var pixelHeight: CGFloat { CGFloat(baseImage.height) }

    /// Effective stroke width in pixels.
    var strokePixels: CGFloat { strokeChoice * captureScale }
    var fontPixels: CGFloat { (strokeChoice * 5 + 8) * captureScale }

    /// Built the first time a pixelated area needs it, then kept until the
    /// image itself changes.
    var sampler: ColorSampler? {
        if let cachedSampler { return cachedSampler }
        cachedSampler = ColorSampler(image: baseImage)
        return cachedSampler
    }

    // MARK: Undo

    func pushUndo() {
        undoStack.append(Snapshot(image: baseImage, annotations: annotations, counterNext: counterNext))
        if undoStack.count > 60 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func undo() {
        guard let snapshot = undoStack.popLast() else { return }
        redoStack.append(Snapshot(image: baseImage, annotations: annotations, counterNext: counterNext))
        restore(snapshot)
    }

    func redo() {
        guard let snapshot = redoStack.popLast() else { return }
        undoStack.append(Snapshot(image: baseImage, annotations: annotations, counterNext: counterNext))
        restore(snapshot)
    }

    private func restore(_ snapshot: Snapshot) {
        if baseImage !== snapshot.image { cachedSampler = nil }
        baseImage = snapshot.image
        annotations = snapshot.annotations
        counterNext = snapshot.counterNext
        selectedID = nil
        editingTextID = nil
        cropDraft = nil
    }

    // MARK: Mutations

    func commit(_ annotation: Annotation) {
        pushUndo()
        annotations.append(annotation)
    }

    func deleteSelected() {
        guard let selectedID else { return }
        pushUndo()
        annotations.removeAll { $0.id == selectedID }
        self.selectedID = nil
        editingTextID = nil
    }

    func updateSelected(_ transform: (inout Annotation) -> Void) {
        guard let selectedID, let index = annotations.firstIndex(where: { $0.id == selectedID }) else { return }
        transform(&annotations[index])
    }

    func annotation(with id: UUID) -> Annotation? {
        annotations.first { $0.id == id }
    }

    /// Arrow keys move the selected mark. A run of presses on the same mark
    /// is one undo step, not one per press.
    func nudgeSelected(by delta: CGPoint) {
        guard let selectedID, editingTextID == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if lastNudge?.id != selectedID || now - (lastNudge?.time ?? 0) > 0.8 { pushUndo() }
        lastNudge = (selectedID, now)
        updateSelected { $0.translate(by: delta) }
    }

    // MARK: Text editing

    func beginTextEditing(_ id: UUID) {
        editingText = annotation(with: id)?.text ?? ""
        selectedID = id
        editingTextID = id
    }

    func commitTextEditing() {
        guard let editingID = editingTextID else { return }
        let trimmed = editingText.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = annotations.firstIndex(where: { $0.id == editingID }) {
            let old = annotations[index].text
            // A new label was given its undo step when it was placed; editing
            // an existing one needs its own.
            if !old.isEmpty, old != trimmed { pushUndo() }
            if trimmed.isEmpty {
                annotations.remove(at: index)
                if selectedID == editingID { selectedID = nil }
            } else if old != trimmed {
                annotations[index].text = trimmed
            }
        }
        editingTextID = nil
    }

    func applyCrop() {
        guard let cropDraft else { return }
        let rect = cropDraft.intersection(CGRect(x: 0, y: 0, width: pixelWidth, height: pixelHeight)).integral
        guard rect.width >= 8, rect.height >= 8, let cropped = baseImage.cropping(to: rect) else {
            self.cropDraft = nil
            return
        }
        pushUndo()
        baseImage = cropped
        cachedSampler = nil
        let delta = CGPoint(x: -rect.origin.x, y: -rect.origin.y)
        annotations = annotations.map { annotation in
            var copy = annotation
            copy.translate(by: delta)
            return copy
        }
        self.cropDraft = nil
        tool = .select
    }
}

/// A thumbnail of the shot that pixelated areas take their colour from.
/// Immutable once built, so the export can read it off the main thread.
final class ColorSampler {
    private let width: Int
    private let height: Int
    private let pixels: [UInt8]
    /// Thumbnail pixels per image pixel.
    private let scaleX: CGFloat
    private let scaleY: CGFloat

    init?(image: CGImage, maxSide: CGFloat = 200) {
        guard image.width > 0, image.height > 0 else { return nil }
        let factor = min(1, maxSide / CGFloat(max(image.width, image.height)))
        let width = max(1, Int((CGFloat(image.width) * factor).rounded()))
        let height = max(1, Int((CGFloat(image.height) * factor).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        self.width = width
        self.height = height
        self.pixels = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self),
                                                count: width * height * 4))
        self.scaleX = CGFloat(width) / CGFloat(image.width)
        self.scaleY = CGFloat(height) / CGFloat(image.height)
    }

    /// The middle colour of an area given in image pixels, top left origin.
    /// For text on a plain backdrop that is the backdrop: the letters are the
    /// minority of the pixels, so they do not move it.
    func median(in rect: CGRect) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let x0 = min(width - 1, max(0, Int((rect.minX * scaleX).rounded(.down))))
        let y0 = min(height - 1, max(0, Int((rect.minY * scaleY).rounded(.down))))
        let x1 = min(width, max(x0 + 1, Int((rect.maxX * scaleX).rounded(.up))))
        let y1 = min(height, max(y0 + 1, Int((rect.maxY * scaleY).rounded(.up))))
        var histogram = [[Int]](repeating: [Int](repeating: 0, count: 256), count: 3)
        for y in y0..<y1 {
            var offset = (y * width + x0) * 4
            for _ in x0..<x1 {
                histogram[0][Int(pixels[offset])] += 1
                histogram[1][Int(pixels[offset + 1])] += 1
                histogram[2][Int(pixels[offset + 2])] += 1
                offset += 4
            }
        }
        let half = ((x1 - x0) * (y1 - y0) + 1) / 2
        func middle(_ bins: [Int]) -> CGFloat {
            var seen = 0
            for (value, count) in bins.enumerated() {
                seen += count
                if seen >= half { return CGFloat(value) / 255 }
            }
            return 0.5
        }
        return (middle(histogram[0]), middle(histogram[1]), middle(histogram[2]))
    }
}
