import AppKit
import Combine
import QuartzCore
import CoreImage
import SwiftUI

// Stand-ins for the parts of the app the editor's drawing code only names.
struct Capture {
    let image: CGImage
    let scale: CGFloat
    var savedURL: URL?
    var fileURL: URL?
}

enum EditorPalette {
    static let canvas = NSColor(srgbRed: 0.071, green: 0.075, blue: 0.086, alpha: 1)
}

struct EditorZoomKey: PreferenceKey {
    static var defaultValue: CGFloat = 1
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

/// Records what the canvas asks to repaint, so the test can repaint exactly that.
final class RecordingCanvas: EditorCanvasNSView {
    var invalidated: [CGRect] = []
    override func setNeedsDisplay(_ invalidRect: NSRect) {
        invalidated.append(invalidRect)
        super.setNeedsDisplay(invalidRect)
    }
}

@main
struct EditorCanvasTest {
    static var failures = 0

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() {
            print("ok    \(message)")
        } else {
            print("FAIL  \(message)")
            failures += 1
        }
    }

    // MARK: Fixtures

    /// A screenshot-like image: a light page of text with a chat bubble
    /// holding a code, in the given pixel size.
    static func shot(width: Int, height: Int, code: String, scale: CGFloat = 2) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.translateBy(x: 0, y: CGFloat(height))
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        NSColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1).setFill()
        CGRect(x: 0, y: 0, width: width, height: height).fill()
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 13 * scale),
                                                   .foregroundColor: NSColor(white: 0.15, alpha: 1)]
        var y = 40 * scale
        var line = 0
        while y < CGFloat(height) - 40 * scale {
            ("Line \(line): the quick brown fox jumps over the lazy dog, again and again and again."
                as NSString).draw(at: CGPoint(x: 40 * scale, y: y), withAttributes: body)
            y += 22 * scale
            line += 1
        }
        let bubble = CGRect(x: 60 * scale, y: 90 * scale, width: 190 * scale, height: 44 * scale)
        NSColor(srgbRed: 0.16, green: 0.16, blue: 0.44, alpha: 1).setFill()
        NSBezierPath(roundedRect: bubble, xRadius: 22 * scale, yRadius: 22 * scale).fill()
        ("Code is \(code)" as NSString).draw(
            at: CGPoint(x: bubble.minX + 22 * scale, y: bubble.minY + 9 * scale),
            withAttributes: [.font: NSFont.systemFont(ofSize: 20 * scale), .foregroundColor: NSColor.white])
        NSGraphicsContext.current = nil
        return context.makeImage()!
    }

    /// Where the digits of the code sit in `shot`, in image pixels.
    static func codeRect(scale: CGFloat = 2) -> CGRect {
        CGRect(x: 158 * scale, y: 96 * scale, width: 80 * scale, height: 32 * scale)
    }

    static func pixels(_ image: CGImage) -> [UInt8] {
        let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
                                bytesPerRow: image.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Array(UnsafeBufferPointer(start: context.data!.assumingMemoryBound(to: UInt8.self),
                                         count: image.width * image.height * 4))
    }

    /// Largest per-channel difference between two images inside `rect` (top left origin).
    static func maxDifference(_ a: CGImage, _ b: CGImage, in rect: CGRect) -> Int {
        let pa = pixels(a), pb = pixels(b)
        var worst = 0
        for y in Int(rect.minY)..<Int(rect.maxY) {
            for x in Int(rect.minX)..<Int(rect.maxX) {
                let offset = (y * a.width + x) * 4
                for channel in 0..<3 { worst = max(worst, abs(Int(pa[offset + channel]) - Int(pb[offset + channel]))) }
            }
        }
        return worst
    }

    static func write(_ image: CGImage, _ name: String) {
        let directory = URL(fileURLWithPath: "build/Tests/out", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let rep = NSBitmapImageRep(cgImage: image)
        try? rep.representation(using: .png, properties: [:])?.write(to: directory.appendingPathComponent(name))
    }

    static func mark(_ kind: Annotation.Kind, _ start: CGPoint, _ end: CGPoint, color: NSColor = .systemRed,
                     configure: (inout Annotation) -> Void = { _ in }) -> Annotation {
        var annotation = Annotation(kind: kind, start: start, end: end)
        annotation.color = color
        annotation.lineWidth = 6
        annotation.fontSize = 46
        configure(&annotation)
        return annotation
    }

    static func sampleMarks(scale s: CGFloat = 2) -> [Annotation] {
        [
            mark(.arrow, CGPoint(x: 500 * s, y: 300 * s), CGPoint(x: 270 * s, y: 130 * s)),
            mark(.rect, CGPoint(x: 30 * s, y: 190 * s), CGPoint(x: 420 * s, y: 250 * s), color: .systemBlue),
            mark(.ellipse, CGPoint(x: 460 * s, y: 60 * s), CGPoint(x: 640 * s, y: 150 * s), color: .systemGreen),
            mark(.line, CGPoint(x: 40 * s, y: 330 * s), CGPoint(x: 400 * s, y: 330 * s), color: .systemOrange),
            mark(.highlight, CGPoint(x: 36 * s, y: 256 * s), CGPoint(x: 330 * s, y: 280 * s), color: .systemYellow),
            mark(.freehand, CGPoint(x: 60 * s, y: 380 * s), CGPoint(x: 400 * s, y: 380 * s), color: .systemPurple) {
                $0.path = stride(from: 0, through: 34, by: 1).map { step in
                    CGPoint(x: (60 + CGFloat(step) * 10) * s, y: (380 + sin(CGFloat(step) * 0.7) * 22) * s)
                }
            },
            mark(.text, CGPoint(x: 440 * s, y: 200 * s), CGPoint(x: 440 * s, y: 200 * s)) { $0.text = "Look here" },
            mark(.counter, CGPoint(x: 600 * s, y: 300 * s), CGPoint(x: 600 * s, y: 300 * s), color: .systemPink) { $0.number = 3 },
            mark(.redact, CGPoint(x: 36 * s, y: 300 * s), CGPoint(x: 300 * s, y: 322 * s), color: .black),
            mark(.pixelate, CGPoint(x: 36 * s, y: 410 * s), CGPoint(x: 420 * s, y: 440 * s))
        ]
    }

    // MARK: Canvas plumbing

    @MainActor static func host(_ state: EditorState, size: CGSize) -> (NSWindow, RecordingCanvas) {
        // Never ordered in: the test draws into bitmaps and nothing reaches the screen.
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: true)
        let canvas = RecordingCanvas(state: state)
        canvas.frame = CGRect(origin: .zero, size: size)
        window.contentView = canvas
        canvas.refresh()
        return (window, canvas)
    }

    @MainActor static func snapshot(_ canvas: NSView, rect: CGRect? = nil, into rep: NSBitmapImageRep? = nil) -> NSBitmapImageRep {
        let target = rep ?? canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds)!
        canvas.cacheDisplay(in: rect ?? canvas.bounds, to: target)
        return target
    }

    @MainActor static func mouse(_ type: NSEvent.EventType, at px: CGPoint, on canvas: EditorCanvasNSView,
                                 shift: Bool = false, clicks: Int = 1) -> NSEvent {
        let inView = canvas.layout.viewPoint(fromPX: px)
        let inWindow = canvas.convert(inView, to: nil)
        return NSEvent.mouseEvent(with: type, location: inWindow, modifierFlags: shift ? [.shift] : [],
                                  timestamp: ProcessInfo.processInfo.systemUptime,
                                  windowNumber: canvas.window?.windowNumber ?? 0, context: nil,
                                  eventNumber: 0, clickCount: clicks, pressure: 1)!
    }

    /// Lets work the canvas put off to the next turn of the run loop happen.
    @MainActor static func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
    }

    static func milliseconds(_ body: () -> Void) -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    // MARK: Tests

    @MainActor static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        testRedactionCarriesNothing()
        testExportAndScreenAgree()
        testInteraction()
        testFillsWindow()
        benchmark()
        print(failures == 0 ? "\nAll editor checks passed" : "\n\(failures) editor check(s) FAILED")
        exit(failures == 0 ? 0 : 1)
    }

    /// The point of the solid bar and the mosaic: what they paint must not
    /// depend on the text they cover. Two shots that differ only in the code
    /// have to come out identical where the code was.
    @MainActor static func testRedactionCarriesNothing() {
        print("\nRedaction")
        let rect = codeRect()
        let a = shot(width: 1400, height: 900, code: "4829")
        let b = shot(width: 1400, height: 900, code: "1730")
        check(maxDifference(a, b, in: rect) > 100, "the two fixtures really differ under the redaction")

        for kind in [Annotation.Kind.redact, .pixelate] {
            let cover = mark(kind, rect.origin, CGPoint(x: rect.maxX, y: rect.maxY), color: .black)
            var outputs: [CGImage] = []
            for image in [a, b] {
                let state = EditorState(capture: Capture(image: image, scale: 2))
                state.annotations = [cover]
                outputs.append(EditorRenderer.render(state: state)!)
            }
            write(outputs[0], "redaction-\(kind).png")
            check(maxDifference(outputs[0], outputs[1], in: rect) == 0,
                  "\(kind): output is identical whatever code is underneath")
            check(maxDifference(outputs[0], a, in: rect.insetBy(dx: 12, dy: 6)) > 0 || kind == .pixelate,
                  "\(kind): the area is actually covered")
        }

        // What the old tool did, for the record: a real pixelation of the same
        // area differs between the two codes, which is what makes it readable.
        func oldPixelate(_ image: CGImage) -> CGImage {
            let filter = CIFilter(name: "CIPixellate")!
            filter.setValue(CIImage(cgImage: image), forKey: kCIInputImageKey)
            filter.setValue(max(10, CGFloat(image.width) / 70), forKey: kCIInputScaleKey)
            filter.setValue(CIVector(x: 0, y: 0), forKey: kCIInputCenterKey)
            return CIContext().createCGImage(filter.outputImage!, from: CGRect(x: 0, y: 0, width: image.width, height: image.height))!
        }
        let leak = maxDifference(oldPixelate(a), oldPixelate(b), in: rect)
        print("      old pixelation differed by up to \(leak) of 255 between the two codes")
        check(leak > 8, "old pixelation depended on the code (the weakness being fixed)")
    }

    @MainActor static func testExportAndScreenAgree() {
        print("\nExport and screen")
        for background in [false, true] {
            let state = EditorState(capture: Capture(image: shot(width: 1400, height: 900, code: "4829"), scale: 2))
            state.annotations = sampleMarks()
            state.tool = .arrow
            state.background.enabled = background
            let exported = EditorRenderer.render(state: state)!
            write(exported, "export-\(background ? "background" : "plain").png")
            check(exported.width == Int(state.documentSize.width) && exported.height == Int(state.documentSize.height),
                  "export is the document's size (background \(background))")

            // A canvas large enough to show the shot at full size: one image
            // pixel per screen pixel at 2x, so the two can be compared directly.
            let (window, canvas) = host(state, size: CGSize(width: state.documentSize.width / 2 + 48,
                                                            height: state.documentSize.height / 2 + 48))
            let rep = snapshot(canvas)
            let onScreen = rep.cgImage!
            write(onScreen, "screen-\(background ? "background" : "plain").png")
            let backing = CGFloat(onScreen.width) / canvas.bounds.width
            check(canvas.layout.scale == 0.5, "shot is shown at full size")
            if backing == 2 {
                let origin = canvas.layout.docOrigin
                let crop = onScreen.cropping(to: CGRect(x: origin.x * 2, y: origin.y * 2,
                                                        width: CGFloat(exported.width), height: CGFloat(exported.height)))!
                let pa = pixels(crop), pb = pixels(exported)
                var total = 0, off = 0
                for index in stride(from: 0, to: pa.count, by: 4) {
                    let d = max(abs(Int(pa[index]) - Int(pb[index])), abs(Int(pa[index + 1]) - Int(pb[index + 1])),
                                abs(Int(pa[index + 2]) - Int(pb[index + 2])))
                    total += d
                    if d > 24 { off += 1 }
                }
                let mean = Double(total) / Double(pa.count / 4)
                let share = Double(off) / Double(pa.count / 4) * 100
                print(String(format: "      mean difference %.3f of 255, %.3f%% of pixels off by more than 24", mean, share))
                check(mean < 1.0 && share < 0.5, "canvas matches the exported file (background \(background))")
            } else {
                print("      skipped the pixel comparison: backing scale is \(backing)")
            }
            // The same view drawn the way it is in the app: by AppKit into the
            // view's layer. The window sits far outside every screen and is
            // never activated, so nothing shows and focus stays put.
            window.setFrameOrigin(CGPoint(x: -20_000, y: -20_000))
            window.orderFrontRegardless()
            canvas.needsDisplay = true
            canvas.displayIfNeeded()
            CATransaction.flush()
            if let layer = canvas.layer, backing == 2,
               let context = CGContext(data: nil, width: onScreen.width, height: onScreen.height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.scaleBy(x: 2, y: 2)
                if layer.isGeometryFlipped || canvas.isFlipped {
                    context.translateBy(x: 0, y: canvas.bounds.height)
                    context.scaleBy(x: 1, y: -1)
                }
                layer.render(in: context)
                let live = context.makeImage()!
                write(live, "layer-\(background ? "background" : "plain").png")
                let origin = canvas.layout.docOrigin
                let crop = live.cropping(to: CGRect(x: origin.x * 2, y: origin.y * 2,
                                                    width: CGFloat(exported.width), height: CGFloat(exported.height)))!
                let pa = pixels(crop), pb = pixels(exported)
                var total = 0, off = 0
                for index in stride(from: 0, to: pa.count, by: 4) {
                    let d = max(abs(Int(pa[index]) - Int(pb[index])), abs(Int(pa[index + 1]) - Int(pb[index + 1])),
                                abs(Int(pa[index + 2]) - Int(pb[index + 2])))
                    total += d
                    if d > 24 { off += 1 }
                }
                let mean = Double(total) / Double(pa.count / 4)
                let share = Double(off) / Double(pa.count / 4) * 100
                print(String(format: "      layer drawn by AppKit: mean difference %.3f of 255, %.3f%% of pixels off by more than 24", mean, share))
                check(mean < 1.0 && share < 0.5, "the layer AppKit draws matches the exported file (background \(background))")
            }
            window.orderOut(nil)
        }
    }

    @MainActor static func testInteraction() {
        print("\nInteraction")
        let state = EditorState(capture: Capture(image: shot(width: 1400, height: 900, code: "4829"), scale: 2))
        // Exact pixel arithmetic below, so at the shot's real size.
        state.fillsWindow = false
        defer { state.fillsWindow = true }
        let (window, canvas) = host(state, size: CGSize(width: 800, height: 560))
        var published = 0
        let watcher = state.objectWillChange.sink { _ in published += 1 }

        // Draw an arrow.
        state.choose(.arrow)
        settle()
        published = 0
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 200, y: 200), on: canvas))
        for step in 1...40 {
            canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 200 + step * 10, y: 200 + step * 6), on: canvas))
        }
        check(published == 0, "drawing publishes nothing until the mouse comes up")
        check(state.annotations.isEmpty, "the mark in hand is not in the document yet")
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 600, y: 440), on: canvas))
        check(state.annotations.count == 1 && state.annotations[0].kind == .arrow, "mouse up commits the arrow")
        check(state.annotations.first?.end == CGPoint(x: 600, y: 440), "the arrow ends where the drag ended")
        check(state.canUndo, "the arrow is one undo step")

        // Shift keeps a line straight.
        state.choose(.line)
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 100, y: 600), on: canvas))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 500, y: 630), on: canvas, shift: true))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 500, y: 630), on: canvas, shift: true))
        check(state.annotations.count == 2 && abs(state.annotations[1].end.y - 600) < 0.001, "Shift snaps a line to horizontal")

        // Shift makes a square.
        state.choose(.rect)
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 700, y: 100), on: canvas))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 900, y: 180), on: canvas, shift: true))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 900, y: 180), on: canvas, shift: true))
        let square = state.annotations[2].boundingRect
        check(abs(square.width - square.height) < 0.001 && square.width == 200, "Shift makes a rectangle square")

        // A new bar is black, whatever the pen colour.
        state.color = .systemRed
        state.choose(.redact)
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 300, y: 700), on: canvas))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 600, y: 760), on: canvas))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 600, y: 760), on: canvas))
        check(state.annotations.last?.kind == .redact && state.annotations.last?.color == .black, "the redact bar is black")

        // Move the bar with the select tool.
        state.choose(.select)
        settle()
        published = 0
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 450, y: 730), on: canvas))
        check(state.selectedID == state.annotations.last?.id, "clicking a mark selects it")
        published = 0
        for step in 1...30 {
            canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 450 + step * 4, y: 730 + step * 2), on: canvas))
        }
        check(published == 0, "moving publishes nothing until the mouse comes up")
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 570, y: 790), on: canvas))
        check(state.annotations.last?.start == CGPoint(x: 420, y: 760), "the bar moved by the drag distance")
        state.undo()
        check(state.annotations.last?.start == CGPoint(x: 300, y: 700), "undo puts it back")
        state.redo()

        // Resize by a corner handle.
        state.selectedID = state.annotations.last?.id
        settle()
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 720, y: 820), on: canvas))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 800, y: 860), on: canvas))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 800, y: 860), on: canvas))
        check(state.annotations.last?.boundingRect == CGRect(x: 420, y: 760, width: 380, height: 100), "a corner handle resizes the bar")

        // Arrow keys nudge, as one undo step.
        let before = state.annotations.last!.start
        state.nudgeSelected(by: CGPoint(x: 2, y: 0))
        state.nudgeSelected(by: CGPoint(x: 2, y: 0))
        check(state.annotations.last?.start == CGPoint(x: before.x + 4, y: before.y), "nudging moves the selected mark")
        state.undo()
        check(state.annotations.last?.start == before, "a run of nudges is one undo step")

        // Crop.
        state.choose(.crop)
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 100, y: 100), on: canvas))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 5000, y: 500), on: canvas))
        check(state.cropDraft == nil, "the crop is not in the document while it is dragged")
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 5000, y: 500), on: canvas))
        check(state.cropDraft == CGRect(x: 100, y: 100, width: 1300, height: 400), "the crop stops at the edge of the shot")
        state.applyCrop()
        check(state.pixelWidth == 1300 && state.pixelHeight == 400, "applying the crop resizes the shot")
        state.undo()

        // Text: place, type, commit, then edit again with a double click.
        state.choose(.text)
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 900, y: 500), on: canvas))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 900, y: 500), on: canvas))
        check(state.editingTextID != nil, "clicking with the text tool starts a label")
        state.editingText = "Hello"
        state.commitTextEditing()
        check(state.annotations.last?.text == "Hello" && state.editingTextID == nil, "committing keeps the text")
        state.choose(.select)
        settle()
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 910, y: 510), on: canvas, clicks: 2))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 910, y: 510), on: canvas, clicks: 2))
        check(state.editingTextID == state.annotations.last?.id && state.editingText == "Hello", "a double click edits a label again")
        state.editingText = ""
        state.commitTextEditing()
        check(!state.annotations.contains { $0.kind == .text }, "an emptied label is removed")

        write(snapshot(canvas).cgImage!, "interaction.png")
        _ = (window, watcher)
    }

    /// A shot smaller than the window is enlarged to fill it, the mouse still
    /// lands on the right pixel when it is, and drawing on it stays cheap.
    @MainActor static func testFillsWindow() {
        print("\nFilling the window")
        let size = CGSize(width: 1300, height: 860)
        let state = EditorState(capture: Capture(image: shot(width: 1000, height: 600, code: "4829"), scale: 2))
        state.fillsWindow = true
        state.choose(.rect)
        let (window, canvas) = host(state, size: size)
        check(abs(canvas.layout.docSize.width - (size.width - 48)) < 0.01, "a small shot is enlarged to the window's width")
        check(canvas.layout.docSize.height <= size.height - 48, "and stays inside its height")
        check(abs(canvas.layout.docOrigin.x - 24) < 0.51, "it is centred with the usual margin")

        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 100, y: 80), on: canvas))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 500, y: 300), on: canvas))
        canvas.mouseDragged(with: mouse(.leftMouseDragged, at: CGPoint(x: 900, y: 520), on: canvas))
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 900, y: 520), on: canvas))
        let drawn = state.annotations.last?.boundingRect ?? .zero
        check(abs(drawn.minX - 100) < 0.01 && abs(drawn.minY - 80) < 0.01
              && abs(drawn.maxX - 900) < 0.01 && abs(drawn.maxY - 520) < 0.01,
              "the mouse lands on the same image pixel when the shot is enlarged")
        write(snapshot(canvas).cgImage!, "fills-window.png")

        // The enlarged shot against the exported file, brought to the same size.
        let exported = EditorRenderer.render(state: state)!
        let onScreen = snapshot(canvas).cgImage!
        let backing = CGFloat(onScreen.width) / canvas.bounds.width
        let origin = canvas.layout.docOrigin, shown = canvas.layout.docSize
        let crop = onScreen.cropping(to: CGRect(x: origin.x * backing, y: origin.y * backing,
                                                width: shown.width * backing, height: shown.height * backing).integral)!
        let scaled = CGContext(data: nil, width: crop.width, height: crop.height, bitsPerComponent: 8, bytesPerRow: 0,
                               space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        scaled.interpolationQuality = .high
        scaled.draw(exported, in: CGRect(x: 0, y: 0, width: crop.width, height: crop.height))
        let pa = pixels(crop), pb = pixels(scaled.makeImage()!)
        var total = 0
        for index in 0..<min(pa.count, pb.count) { total += abs(Int(pa[index]) - Int(pb[index])) }
        let mean = Double(total) / Double(max(1, min(pa.count, pb.count)))
        print(String(format: "      enlarged canvas against the enlarged export: mean difference %.3f of 255", mean))
        check(mean < 2.0, "the enlarged shot is the same picture as the exported file")

        // A tiny shot stops at four times its size instead of turning to mush.
        let tiny = EditorState(capture: Capture(image: shot(width: 200, height: 120, code: "4829"), scale: 2))
        tiny.fillsWindow = true
        let (tinyWindow, tinyCanvas) = host(tiny, size: size)
        check(tinyCanvas.layout.scale == 2, "a tiny shot is enlarged four times at most")

        // Speed: a mouse move while drawing on the enlarged shot.
        state.choose(.arrow)
        settle()
        let bitmap = CGContext(data: nil, width: Int(size.width * 2), height: Int(size.height * 2),
                               bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.translateBy(x: 0, y: CGFloat(bitmap.height))
        bitmap.scaleBy(x: 2, y: -2)
        func paint(_ rect: CGRect) {
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
            bitmap.saveGState()
            bitmap.clip(to: rect)
            canvas.draw(rect)
            bitmap.restoreGState()
            NSGraphicsContext.current = nil
        }
        paint(canvas.bounds)
        let full = (0..<5).map { _ in milliseconds { paint(canvas.bounds) } }.min()!
        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 150, y: 120), on: canvas))
        var times: [Double] = []
        for step in 1...120 {
            canvas.invalidated.removeAll()
            canvas.mouseDragged(with: mouse(.leftMouseDragged,
                                            at: CGPoint(x: 150 + CGFloat(step) * 4, y: 120 + CGFloat(step) * 2.5), on: canvas))
            let dirty = canvas.invalidated.reduce(CGRect.null) { $0.union($1) }.intersection(canvas.bounds)
            guard !dirty.isNull else { continue }
            times.append(milliseconds { paint(dirty) })
        }
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 630, y: 420), on: canvas))
        times.sort()
        let median = times[times.count / 2], worst = times[Int(Double(times.count) * 0.95)]
        print(String(format: "      enlarged: whole canvas %.2f ms, per mouse move median %.2f ms, 95th %.2f ms", full, median, worst))
        check(median < 4, "a mouse move on an enlarged shot repaints in well under a frame")

        // Turned off, the shot is back at one image pixel per screen pixel.
        state.fillsWindow = false
        settle()
        check(canvas.layout.scale == 0.5, "with filling off the shot is shown at its real size")
        state.fillsWindow = true
        settle()
        check(canvas.layout.scale > 0.5, "and turning it back on enlarges it again")
        _ = (window, tinyWindow)
    }

    /// Times what one mouse move costs while drawing on a full screen Retina
    /// shot that already has marks on it.
    @MainActor static func benchmark() {
        print("\nSpeed (2880 x 1800 shot, 10 marks already on it)")
        let image = shot(width: 2880, height: 1800, code: "4829")
        let state = EditorState(capture: Capture(image: image, scale: 2))
        state.annotations = sampleMarks().map { mark in
            var copy = mark
            copy.translate(by: CGPoint(x: 400, y: 300))
            return copy
        }
        state.choose(.arrow)
        let (window, canvas) = host(state, size: CGSize(width: 1300, height: 860))

        // The canvas's own draw call into a 2x bitmap, the way AppKit calls it
        // for a Retina window, clipped to the rectangle being repainted.
        let bitmap = CGContext(data: nil, width: Int(canvas.bounds.width * 2), height: Int(canvas.bounds.height * 2),
                               bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                               bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        bitmap.translateBy(x: 0, y: CGFloat(bitmap.height))
        bitmap.scaleBy(x: 2, y: -2)
        func paint(_ rect: CGRect) {
            NSGraphicsContext.current = NSGraphicsContext(cgContext: bitmap, flipped: true)
            bitmap.saveGState()
            bitmap.clip(to: rect)
            canvas.draw(rect)
            bitmap.restoreGState()
            NSGraphicsContext.current = nil
        }
        paint(canvas.bounds)

        let full = (0..<5).map { _ in milliseconds { paint(canvas.bounds) } }.min()!
        print(String(format: "      whole canvas repaint: %.2f ms", full))

        canvas.mouseDown(with: mouse(.leftMouseDown, at: CGPoint(x: 600, y: 500), on: canvas))
        var times: [Double] = []
        var area = 0.0
        for step in 1...120 {
            canvas.invalidated.removeAll()
            canvas.mouseDragged(with: mouse(.leftMouseDragged,
                                            at: CGPoint(x: 600 + CGFloat(step) * 9, y: 500 + CGFloat(step) * 5), on: canvas))
            let dirty = canvas.invalidated.reduce(CGRect.null) { $0.union($1) }.intersection(canvas.bounds)
            guard !dirty.isNull else { continue }
            area += Double(dirty.width * dirty.height) / Double(canvas.bounds.width * canvas.bounds.height)
            times.append(milliseconds { paint(dirty) })
        }
        canvas.mouseUp(with: mouse(.leftMouseUp, at: CGPoint(x: 1680, y: 1100), on: canvas))
        write(bitmap.makeImage()!, "benchmark.png")
        times.sort()
        let median = times[times.count / 2], worst = times[Int(Double(times.count) * 0.95)]
        print(String(format: "      per mouse move while drawing an arrow: median %.2f ms, 95th %.2f ms, repainting %.0f%% of the canvas on average",
                     median, worst, area / Double(times.count) * 100))
        check(median < 4, "a mouse move repaints in well under a frame")

        let export = (0..<3).map { _ in milliseconds { _ = EditorRenderer.render(state: state) } }.min()!
        print(String(format: "      full resolution export render: %.2f ms", export))
        _ = window
    }
}
