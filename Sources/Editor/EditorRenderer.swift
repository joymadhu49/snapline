import AppKit

/// What drawing needs from the document: the live editor state on the
/// canvas, an immutable snapshot for the export.
protocol RenderSource {
    var baseImage: CGImage { get }
    var captureScale: CGFloat { get }
    var background: BackgroundConfig { get }
    /// Where pixelated areas read their colour. Nil when nothing needs it.
    var sampler: ColorSampler? { get }
}

extension RenderSource {
    var pixelWidth: CGFloat { CGFloat(baseImage.width) }
    var pixelHeight: CGFloat { CGFloat(baseImage.height) }
    /// Padding around the shot in image pixels, zero without a background.
    var padding: CGFloat { background.enabled ? background.padding * captureScale : 0 }
    var documentSize: CGSize { CGSize(width: pixelWidth + padding * 2, height: pixelHeight + padding * 2) }
}

extension EditorState: RenderSource {}

/// An immutable copy of everything the export renders. Taking one is cheap
/// (the image is shared, annotations are values), and it lets the full
/// resolution render run in the background.
struct EditorDocument: RenderSource {
    let baseImage: CGImage
    let captureScale: CGFloat
    let annotations: [Annotation]
    let background: BackgroundConfig
    let sampler: ColorSampler?
}

extension EditorState {
    func document() -> EditorDocument {
        EditorDocument(baseImage: baseImage, captureScale: captureScale, annotations: annotations,
                       background: background,
                       sampler: annotations.contains { $0.kind == .pixelate } ? sampler : nil)
    }
}

/// Flattens the editor document into a final image, and draws it on the canvas.
enum EditorRenderer {

    /// Renders the full document at native pixel size.
    static func render(state: EditorState) -> CGImage? {
        render(state.document())
    }

    /// Renders a snapshot. It shares nothing with the live editor, so this is
    /// safe to run off the main thread while editing carries on.
    static func render(_ state: EditorDocument) -> CGImage? {
        let size = state.documentSize
        guard let cgContext = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                        bitsPerComponent: 8, bytesPerRow: 0,
                                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }

        // Flip into a top left origin coordinate system and route AppKit drawing into it.
        cgContext.translateBy(x: 0, y: CGFloat(cgContext.height))
        cgContext.scaleBy(x: 1, y: -1)
        let previous = NSGraphicsContext.current
        NSGraphicsContext.current = NSGraphicsContext(cgContext: cgContext, flipped: true)
        defer { NSGraphicsContext.current = previous }

        drawDocument(state, annotations: state.annotations)
        return cgContext.makeImage()
    }

    /// Draws the backdrop, the shot, and the marks into the current
    /// NSGraphicsContext, which must be flipped to a top left origin in
    /// document pixels. The export and the editor canvas both come through
    /// here, so the screen and the saved file can never disagree.
    ///
    /// `shadowScale` converts image pixels to the context's base space: 1 for
    /// the export, zoom times backing scale for the canvas. Core Graphics
    /// shadows ignore the current transform, so without it a shadow would not
    /// shrink with the shot. The context has to be a plain bitmap context,
    /// base space in its own pixels with y up: what base space means inside a
    /// view's context depends on how AppKit happens to be drawing it.
    ///
    /// `visible` is the part being repainted, in document pixels. Marks and
    /// backdrop work outside it are skipped, which is what keeps a drag cheap.
    static func drawDocument(_ source: some RenderSource, annotations: [Annotation],
                             shadowScale: CGFloat = 1, visible: CGRect? = nil,
                             quality: CGInterpolationQuality = .high) {
        drawBackdrop(source, shadowScale: shadowScale, visible: visible, quality: quality)
        drawMarks(source, annotations: annotations, shadowScale: shadowScale, visible: visible)
    }

    /// The backdrop and the shot, with no marks. On its own so the canvas can
    /// keep the result: scaling the shot is most of what a repaint costs, and
    /// it only changes when the shot, the background, or the zoom does.
    static func drawBackdrop(_ source: some RenderSource, shadowScale: CGFloat = 1, visible: CGRect? = nil,
                             quality: CGInterpolationQuality = .high) {
        guard let context = NSGraphicsContext.current else { return }
        let cg = context.cgContext
        let pad = source.padding
        let size = source.documentSize
        let fullRect = CGRect(origin: .zero, size: size)
        let imageRect = CGRect(x: pad, y: pad, width: source.pixelWidth, height: source.pixelHeight)
        cg.interpolationQuality = quality

        if source.background.enabled {
            let radius = source.background.cornerRadius * source.captureScale
            // A repaint that stays inside the shot never shows the backdrop,
            // the shadow, or the rounded corners.
            let inside = visible.map { imageRect.insetBy(dx: radius, dy: radius).contains($0) } ?? false
            if inside {
                drawImage(source.baseImage, in: imageRect)
            } else {
                let colors = BackgroundConfig.presets[min(source.background.presetIndex,
                                                          BackgroundConfig.presets.count - 1)]
                if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                             colors: colors.map(\.cgColor) as CFArray, locations: nil) {
                    cg.saveGState()
                    cg.clip(to: fullRect)
                    // Top left to bottom right, the way the swatch in the panel shows it.
                    cg.drawLinearGradient(gradient, start: .zero,
                                          end: CGPoint(x: size.width, y: size.height), options: [])
                    cg.restoreGState()
                }
                let shape = CGPath(roundedRect: imageRect, cornerWidth: radius, cornerHeight: radius,
                                   transform: nil)
                if source.background.shadow {
                    cg.saveGState()
                    cg.setShadow(offset: CGSize(width: 0, height: -8 * source.captureScale * shadowScale),
                                 blur: 24 * source.captureScale * shadowScale,
                                 color: NSColor.black.withAlphaComponent(0.4).cgColor)
                    cg.setFillColor(NSColor.black.cgColor)
                    cg.addPath(shape)
                    cg.fillPath()
                    cg.restoreGState()
                }
                cg.saveGState()
                cg.addPath(shape)
                cg.clip()
                drawImage(source.baseImage, in: imageRect)
                cg.restoreGState()
            }
        } else {
            drawImage(source.baseImage, in: imageRect)
        }
    }

    /// The marks, over whatever is already in the context.
    static func drawMarks(_ source: some RenderSource, annotations: [Annotation],
                          shadowScale: CGFloat = 1, visible: CGRect? = nil) {
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        let pad = source.padding
        // Annotations are stored relative to the image, offset by the padding.
        cg.saveGState()
        cg.translateBy(x: pad, y: pad)
        let visibleInImage = visible?.offsetBy(dx: -pad, dy: -pad)
        for annotation in annotations {
            if let visibleInImage, !annotation.drawBounds.intersects(visibleInImage) { continue }
            draw(annotation, state: source, shadowScale: shadowScale)
        }
        cg.restoreGState()
    }

    private static func drawImage(_ image: CGImage, in rect: CGRect) {
        // The context is flipped to a top left origin; CGImage drawing needs a local
        // counter flip or the bitmap lands mirrored vertically.
        guard let cg = NSGraphicsContext.current?.cgContext else { return }
        cg.saveGState()
        cg.translateBy(x: rect.minX, y: rect.maxY)
        cg.scaleBy(x: 1, y: -1)
        cg.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        cg.restoreGState()
    }

    /// Draws one annotation into the current NSGraphicsContext, which must be
    /// flipped to a top left origin in image pixels.
    static func draw(_ annotation: Annotation, state: some RenderSource, shadowScale: CGFloat = 1) {
        let color = annotation.color
        guard let context = NSGraphicsContext.current else { return }
        let cg = context.cgContext

        /// A soft shadow under the ink keeps marks readable on light and busy
        /// shots alike, the way CleanShot and Skitch annotations sit on top.
        func withShadow(_ blur: CGFloat, _ body: () -> Void) {
            cg.saveGState()
            cg.setShadow(offset: .zero, blur: blur * shadowScale,
                         color: NSColor.black.withAlphaComponent(0.38).cgColor)
            // One transparency layer per mark, so overlapping parts of the same
            // mark cast a single shadow instead of doubling up. Sized to the
            // mark: an unbounded layer is as large as the whole shot, and
            // allocating and blurring that for every mark was most of the cost
            // of drawing them.
            cg.beginTransparencyLayer(in: annotation.drawBounds, auxiliaryInfo: nil)
            body()
            cg.endTransparencyLayer()
            cg.restoreGState()
        }
        let strokeBlur = annotation.shadowBlur

        switch annotation.kind {
        case .line:
            withShadow(strokeBlur) {
                let path = NSBezierPath()
                path.move(to: annotation.start)
                path.line(to: annotation.end)
                path.lineWidth = annotation.lineWidth
                path.lineCapStyle = .round
                color.setStroke()
                path.stroke()
            }

        case .arrow:
            withShadow(strokeBlur) {
                drawArrow(from: annotation.start, to: annotation.end, width: annotation.lineWidth, color: color)
            }

        case .rect:
            withShadow(strokeBlur) {
                let radius = annotation.lineWidth * 0.9
                let path = NSBezierPath(roundedRect: annotation.boundingRect, xRadius: radius, yRadius: radius)
                path.lineWidth = annotation.lineWidth
                color.setStroke()
                path.stroke()
            }

        case .ellipse:
            withShadow(strokeBlur) {
                let path = NSBezierPath(ovalIn: annotation.boundingRect)
                path.lineWidth = annotation.lineWidth
                color.setStroke()
                path.stroke()
            }

        case .freehand:
            guard annotation.path.count > 1 else { break }
            withShadow(strokeBlur) {
                cg.addPath(smoothPath(through: annotation.path))
                cg.setLineWidth(annotation.lineWidth)
                cg.setLineCap(.round)
                cg.setLineJoin(.round)
                cg.setStrokeColor(color.cgColor)
                cg.strokePath()
            }

        case .highlight:
            context.saveGraphicsState()
            context.compositingOperation = .multiply
            color.withAlphaComponent(0.4).setFill()
            let radius = min(annotation.boundingRect.height, annotation.boundingRect.width) * 0.12
            NSBezierPath(roundedRect: annotation.boundingRect, xRadius: radius, yRadius: radius).fill()
            context.restoreGraphicsState()

        case .redact:
            // Opaque, square, and snapped outward to whole pixels: no soft
            // edge and no rounded corner leaves any of what is under it.
            cg.saveGState()
            cg.setShouldAntialias(false)
            cg.setFillColor((color.usingColorSpace(.sRGB) ?? .black).withAlphaComponent(1).cgColor)
            cg.fill(annotation.boundingRect.integral)
            cg.restoreGState()

        case .pixelate:
            drawMosaic(annotation, sampler: state.sampler, in: cg)

        case .text:
            withShadow(annotation.fontSize * 0.14) {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: NSFont.systemFont(ofSize: annotation.fontSize, weight: .semibold),
                    .foregroundColor: color
                ]
                (annotation.text as NSString).draw(at: annotation.start, withAttributes: attributes)
            }

        case .counter:
            let radius = annotation.counterRadius
            let circleRect = CGRect(x: annotation.start.x - radius, y: annotation.start.y - radius,
                                    width: radius * 2, height: radius * 2)
            withShadow(radius * 0.35) {
                // A white ring separates the badge from whatever it sits on.
                NSColor.white.setFill()
                NSBezierPath(ovalIn: circleRect).fill()
                color.setFill()
                NSBezierPath(ovalIn: circleRect.insetBy(dx: radius * 0.13, dy: radius * 0.13)).fill()
            }
            let label = "\(annotation.number)"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: radius * 1.05, weight: .bold).withMonospacedDigits,
                .foregroundColor: contrastColor(for: color)
            ]
            let size = label.size(withAttributes: attributes)
            (label as NSString).draw(at: CGPoint(x: annotation.start.x - size.width / 2,
                                                 y: annotation.start.y - size.height / 2),
                                     withAttributes: attributes)
        }
    }

    /// Squares in shades of the area's backdrop colour, placed by noise.
    ///
    /// Real pixelation averages the pixels under each square, and those
    /// averages are enough to work out what the text was: type a guess in the
    /// same font, pixelate it the same way, compare, repeat. Here no square
    /// depends on the text at all, so there is nothing to compare against.
    private static func drawMosaic(_ annotation: Annotation, sampler: ColorSampler?, in cg: CGContext) {
        let rect = annotation.boundingRect.integral
        guard rect.width >= 1, rect.height >= 1 else { return }
        let base = sampler?.median(in: rect) ?? (red: 0.5, green: 0.5, blue: 0.5)
        let luminance = 0.299 * base.red + 0.587 * base.green + 0.114 * base.blue
        // Squares drift toward the opposite end, as ink would pull them.
        let toward: CGFloat = luminance > 0.5 ? 0 : 1

        var cell = max(6, annotation.lineWidth * 4)
        // A very large area gets larger squares rather than tens of thousands of them.
        while (rect.width / cell) * (rect.height / cell) > 12_000 { cell *= 1.5 }
        let columns = Int((rect.width / cell).rounded(.up))
        let rows = Int((rect.height / cell).rounded(.up))

        cg.saveGState()
        cg.clip(to: rect)
        cg.setShouldAntialias(false)
        for row in 0..<rows {
            for column in 0..<columns {
                let mix = noise(annotation.seed, column, row) * 0.34
                cg.setFillColor(red: base.red + (toward - base.red) * mix,
                                green: base.green + (toward - base.green) * mix,
                                blue: base.blue + (toward - base.blue) * mix, alpha: 1)
                cg.fill(CGRect(x: rect.minX + CGFloat(column) * cell, y: rect.minY + CGFloat(row) * cell,
                               width: cell, height: cell))
            }
        }
        cg.restoreGState()
    }

    /// A repeatable value from 0 up to 1 for one square of one mosaic.
    private static func noise(_ seed: UInt64, _ x: Int, _ y: Int) -> CGFloat {
        var z = seed &+ UInt64(truncatingIfNeeded: x) &* 0x9E37_79B9_7F4A_7C15
            &+ UInt64(truncatingIfNeeded: y) &* 0xC2B2_AE3D_27D4_EB4F
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        z ^= z >> 31
        return CGFloat(z >> 11) / CGFloat(UInt64(1) << 53)
    }

    /// A pen stroke as curves through the midpoints of the recorded points,
    /// so a fast stroke reads as a line and not as a chain of straight pieces.
    private static func smoothPath(through points: [CGPoint]) -> CGPath {
        let path = CGMutablePath()
        guard let first = points.first else { return path }
        path.move(to: first)
        guard points.count > 2 else {
            points.dropFirst().forEach { path.addLine(to: $0) }
            return path
        }
        for index in 1..<(points.count - 1) {
            let current = points[index], next = points[index + 1]
            path.addQuadCurve(to: CGPoint(x: (current.x + next.x) / 2, y: (current.y + next.y) / 2),
                              control: current)
        }
        path.addLine(to: points[points.count - 1])
        return path
    }

    /// A tapered arrow drawn as one filled shape: a shaft that thickens from a
    /// fine tail into a broad, slightly swept head, with softened corners.
    /// Reads as deliberate at any size instead of a line with a triangle on it.
    private static func drawArrow(from start: CGPoint, to end: CGPoint, width: CGFloat, color: NSColor) {
        let dx = end.x - start.x, dy = end.y - start.y
        let length = hypot(dx, dy)
        guard length > 0.5 else { return }
        let ux = dx / length, uy = dy / length // along the arrow
        let nx = -uy, ny = ux // across it

        let headLength = min(max(width * 3.6, 14), length * 0.6)
        let headHalf = max(width * 1.9, 8)
        let neckHalf = width * 0.62
        let tailHalf = max(width * 0.22, 0.75)
        // The barbs sweep back a little past the neck, which gives the head its point.
        let sweep = headLength * 0.18

        func point(_ along: CGFloat, _ across: CGFloat) -> CGPoint {
            CGPoint(x: start.x + ux * along + nx * across, y: start.y + uy * along + ny * across)
        }
        let neck = length - headLength
        let path = NSBezierPath()
        path.move(to: point(0, tailHalf))
        path.line(to: point(neck, neckHalf))
        path.line(to: point(neck - sweep, headHalf))
        path.line(to: end)
        path.line(to: point(neck - sweep, -headHalf))
        path.line(to: point(neck, -neckHalf))
        path.line(to: point(0, -tailHalf))
        path.close()
        color.setFill()
        path.fill()
        // A thin stroke in the same colour rounds every corner, tail included.
        path.lineWidth = max(1, width * 0.3)
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
    }

    static func contrastColor(for color: NSColor) -> NSColor {
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let luminance = 0.299 * rgb.redComponent + 0.587 * rgb.greenComponent + 0.114 * rgb.blueComponent
        return luminance > 0.6 ? .black : .white
    }
}

private extension NSFont {
    /// Keeps counter numbers from shifting as they go from 1 to 10.
    var withMonospacedDigits: NSFont {
        let descriptor = fontDescriptor.addingAttributes([
            .featureSettings: [[NSFontDescriptor.FeatureKey.typeIdentifier: kNumberSpacingType,
                                NSFontDescriptor.FeatureKey.selectorIdentifier: kMonospacedNumbersSelector]]
        ])
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}
