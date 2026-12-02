import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import Ollin

/// Invariants of the exports: the vector files a drawing program opens (SVG,
/// PDF, DXF), the files a machine reads (G-code, embroidery, a mesh for a
/// printer), the plates a press reads, and the pictures over time (GIF,
/// video, a sequence, an EXR). Each is a statement that holds whatever the
/// writer, checked by reading the written file back with a reader that does
/// not share it: the system's own SVG and PDF renderers, ImageIO, AVFoundation,
/// a G-code interpreter and a stitch decoder written here from the formats'
/// published rules, or the system's own color conversion.
///
/// A statement the framework does not keep yet is pinned: it runs inside
/// `withKnownIssue` with what was measured and when, so the day a fix lands
/// the pin fails and is taken out.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct ExportInvariantTests {

    // MARK: Support

    private final class Canvas: Sketch {
        var w = 200, h = 200
        var body: @MainActor (Sketch) -> Void = { _ in }
        override var canvasSize: CanvasSize { .size(w, h) }
        override func setup() { noLoop() }
        override func draw() { background(.white); body(self) }
    }

    private func canvas(_ w: Int = 200, _ h: Int = 200, _ body: @escaping @MainActor (Sketch) -> Void) -> Canvas {
        let c = Canvas()
        c.w = w; c.h = h; c.body = body
        return c
    }

    /// A white bitmap something outside the framework draws into.
    private func bitmap(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) throws -> Pixels {
        let context = try #require(CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: w, height: h))
        draw(context)
        return Pixels(try #require(context.makeImage()))
    }

    /// An SVG document drawn by the system's own renderer.
    private func drawn(svg: String, _ w: Int, _ h: Int) throws -> Pixels {
        let image = try #require(NSImage(data: Data(svg.utf8)), "the system does not read the SVG")
        return try bitmap(w, h) { context in
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// A PDF document drawn by the system's own renderer.
    private func drawn(pdf: Data, _ w: Int, _ h: Int) throws -> Pixels {
        let provider = try #require(CGDataProvider(data: pdf as CFData))
        let page = try #require(CGPDFDocument(provider)?.page(at: 1), "the system does not read the PDF")
        let media = page.getBoxRect(.mediaBox)
        return try bitmap(w, h) { context in
            context.scaleBy(x: CGFloat(w) / media.width, y: CGFloat(h) / media.height)
            context.drawPDFPage(page)
        }
    }

    /// One drawing three ways: the canvas, and its SVG and its PDF as the system draws them.
    private func three(_ w: Int = 200, _ h: Int = 200, _ body: @escaping @MainActor (Sketch) -> Void) throws -> (canvas: Pixels, svg: Pixels, pdf: Pixels) {
        (Pixels(try OllinApp.image(of: canvas(w, h, body))),
         try drawn(svg: try OllinApp.svg(of: canvas(w, h, body)), w, h),
         try drawn(pdf: try OllinApp.pdf(of: canvas(w, h, body)), w, h))
    }

    private func count(_ p: Pixels, _ accept: (Int, Int, Int) -> Bool) -> Int {
        var n = 0
        for y in 0..<p.height { for x in 0..<p.width where accept(p.channel(0, x, y), p.channel(1, x, y), p.channel(2, x, y)) { n += 1 } }
        return n
    }
    private func dark(_ p: Pixels) -> Int { count(p) { r, g, b in r < 128 && g < 128 && b < 128 } }
    private func red(_ p: Pixels) -> Int { count(p) { r, g, b in r > 180 && g < 90 && b < 90 } }
    private func rightmostDark(_ p: Pixels) -> Int {
        var x1 = -1
        for y in 0..<p.height { for x in 0..<p.width where p.gray(x, y) < 128 { x1 = max(x1, x) } }
        return x1
    }

    private func pinned(_ reason: Comment, when active: Bool = true, _ body: () throws -> Void) throws {
        if active { withKnownIssue(reason) { try body() } } else { try body() }
    }

    /// A folder of this suite's own for the files a test writes, removed when it is done.
    private func withFolder<T>(_ body: @MainActor (String) throws -> T) throws -> T {
        let folder = NSTemporaryDirectory() + "ollin-export-invariants-\(UUID().uuidString)/"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: folder) }
        return try body(folder)
    }

    // MARK: SVG and PDF, read by the system's renderers

    /// The files agree with the canvas: the ink a drawing lays is the ink the
    /// system's renderers find in its SVG and its PDF, in the same place.
    @Test(arguments: ["a dashed line", "a holed shape", "a clipped disc", "a stroke under an uneven scale", "a corner mark"])
    func theFilesAgreeWithTheCanvas(drawing: String) throws {
        let t = try three { s in
            switch drawing {
            case "a dashed line":
                s.noFill(); s.stroke(.black); s.strokeWeight(6); s.strokeDash([18, 10]); s.drawLine(20, 100, 180, 100)
            case "a holed shape":
                s.noStroke(); s.fill(.black)
                s.drawShape(Shape(contours: [
                    Contour([Vector2(30, 30), Vector2(170, 30), Vector2(170, 170), Vector2(30, 170)], closed: true),
                    // Wound the same way as the outline: it is a hole by the even-odd rule alone.
                    Contour([Vector2(70, 70), Vector2(130, 70), Vector2(130, 130), Vector2(70, 130)], closed: true),
                ]))
            case "a clipped disc":
                s.noStroke(); s.fill(.black); s.withClip(Rectangle(x: 40, y: 40, width: 70, height: 120)) { s.drawCircle(100, 100, 70) }
            case "a stroke under an uneven scale":
                s.noFill(); s.stroke(.black); s.strokeWeight(4); s.translate(100, 100); s.scale(2.5, 0.8); s.drawPolyline([Vector2(-30, -60), Vector2(30, -60), Vector2(30, 60), Vector2(-30, 60)], closed: true)
            default:
                s.noStroke(); s.fill(.black); s.drawRect(0, 0, 30, 12)
            }
        }
        let ink = dark(t.canvas)
        #expect(ink > 300, "the probe drew nothing")
        try pinned("measured 2026-12-02: a butt end on the canvas carries half a pixel of ink past the path's end, so each 18-point dash of a 6-point line is 19 long (its end columns half covered where the files' are bare): along the line the canvas lays 114.0 of ink and both files 108.0, and 677 pixels read dark against 648", when: drawing == "a dashed line") {
            #expect(abs(Double(dark(t.svg)) / Double(ink) - 1) < 0.03, "\(drawing): the SVG holds \(dark(t.svg)) dark pixels, the canvas \(ink)")
            #expect(abs(Double(dark(t.pdf)) / Double(ink) - 1) < 0.03, "\(drawing): the PDF holds \(dark(t.pdf)) dark pixels, the canvas \(ink)")
        }
        if drawing == "a corner mark" {
            // The mark is at the top left in all three: one flip of the y axis, and only one.
            for p in [t.canvas, t.svg, t.pdf] { #expect(p.gray(10, 5) < 64 && p.gray(10, 190) > 192) }
        }
    }

    /// The files are well formed for an empty frame and for a full one.
    @Test func theFilesAreWellFormed() throws {
        for shapes in [0, 2_000] {
            let sketch = canvas(400, 400) { s in
                s.noFill(); s.stroke(.black)
                for i in 0..<shapes { s.drawCircle(Double(i % 50) * 8 + 4, Double(i / 50) * 10 + 5, 3) }
            }
            let svg = try OllinApp.svg(of: sketch)
            #expect(XMLParser(data: Data(svg.utf8)).parse(), "the SVG of \(shapes) shapes does not parse")
            let pdf = try OllinApp.pdf(of: canvas(400, 400) { s in s.noFill(); s.stroke(.black); for i in 0..<shapes { s.drawCircle(Double(i % 50) * 8 + 4, Double(i / 50) * 10 + 5, 3) } })
            let provider = try #require(CGDataProvider(data: pdf as CFData))
            let page = try #require(CGPDFDocument(provider)?.page(at: 1))
            #expect(page.getBoxRect(.mediaBox) == CGRect(x: 0, y: 0, width: 400, height: 400))
        }
    }

    /// An open curve is not filled in the file: the canvas fills closed
    /// outlines only, and so do the files.
    @Test func anOpenCurveIsNotFilledInTheFile() throws {
        let t = try three { s in
            s.fill(.red); s.stroke(.black); s.strokeWeight(2)
            s.drawCurve([Vector2(40, 150), Vector2(100, 40), Vector2(160, 150)])
        }
        #expect(red(t.canvas) == 0)
        #expect(red(t.svg) == 0, "the SVG fills \(red(t.svg)) pixels")
        #expect(red(t.pdf) == 0, "the PDF fills \(red(t.pdf)) pixels")
        // With the fill a sketch starts with, white, the curve hides nothing under it.
        let over = try three { s in
            s.noStroke(); s.fill(.black); s.drawRect(60, 60, 80, 80)
            s.fill(.white); s.stroke(.black); s.strokeWeight(2)
            s.drawCurve([Vector2(40, 150), Vector2(100, 40), Vector2(160, 150)])
        }
        #expect(dark(over.canvas) > 6_000)
        #expect(abs(dark(over.svg) - dark(over.canvas)) < 60 && abs(dark(over.pdf) - dark(over.canvas)) < 60,
                "under an open curve the canvas keeps \(dark(over.canvas)) dark pixels, the SVG \(dark(over.svg)), the PDF \(dark(over.pdf))")
        // A shape with a closed outline and an open one fills the closed one alone.
        let mixed = try three { s in
            s.fill(.red); s.noStroke()
            s.drawShape(Shape(contours: [
                Contour([Vector2(20, 20), Vector2(90, 20), Vector2(90, 90), Vector2(20, 90)], closed: true),
                Contour([Vector2(110, 110), Vector2(180, 110), Vector2(180, 180)], closed: false),
            ]))
        }
        #expect(red(mixed.canvas) == 4_900)
        #expect(red(mixed.svg) == 4_900 && red(mixed.pdf) == 4_900, "the SVG fills \(red(mixed.svg)) pixels, the PDF \(red(mixed.pdf))")
    }

    /// The file puts geometry where the canvas did, whatever the scale it was
    /// drawn under.
    @Test func theFilePutsGeometryWhereTheCanvasDid() throws {
        let t = try three(1000, 1000) { s in
            s.scale(0.0123); s.noStroke(); s.fill(.black); s.drawRect(0, 0, 73_170, 73_170)
        }
        let edge = rightmostDark(t.canvas)
        #expect(abs(edge - 899) <= 1)
        #expect(abs(rightmostDark(t.pdf) - edge) <= 1)
        #expect(abs(rightmostDark(t.svg) - edge) <= 1, "the SVG's square ends at \(rightmostDark(t.svg))")
        // A stroke drawn in a unit square keeps its width, however small the number.
        let fine = try three { s in s.scale(1000); s.noFill(); s.stroke(.black); s.strokeWeight(0.004); s.drawLine(0.02, 0.1, 0.18, 0.1) }
        #expect(dark(fine.canvas) > 500)
        #expect(abs(Double(dark(fine.svg)) / Double(dark(fine.canvas)) - 1) < 0.05, "the SVG holds \(dark(fine.svg)) dark pixels, the canvas \(dark(fine.canvas))")
    }

    /// A hollow shape is a band in the file: the ring between two circles for
    /// a circle, as wide as was asked.
    @Test func aHollowShapeIsABandInTheFile() throws {
        let t = try three { s in s.fill(.black); s.noStroke(); s.hollow(10); s.drawCircle(100, 100, 60) }
        // The band's own area: its length around times its width.
        let band = 2 * Double.pi * 60 * 10
        for (name, file) in [("SVG", t.svg), ("PDF", t.pdf)] {
            #expect(file.gray(100, 100) > 192, "the \(name) fills the middle")
            #expect(abs(Double(dark(file)) / band - 1) < 0.02, "the \(name)'s band holds \(dark(file)) pixels of \(band)")
        }
        #expect(t.canvas.gray(100, 100) > 192, "the canvas draws a ring")
        // The canvas lays a filled region's soft edge outside the region, so a
        // thin band reads a little heavier there than its geometry (measured
        // 2026-12-02: 4,036 dark pixels for a band of 3,770).
        #expect(Double(dark(t.canvas)) > band && Double(dark(t.canvas)) < band * 1.1)
    }

    /// A hollow shape's two rims are where the canvas puts them, whatever the
    /// shape: with an outline on, the ink of the outline is the length of both
    /// rims, and the files lay the same.
    @Test(arguments: ["rect", "star", "heart", "ellipse", "triangle"])
    func aHollowShapesRimsAreTheCanvass(shape: String) throws {
        // A wide outline on a large shape, so the count reads the rims' length
        // and not how each renderer softens a thin line's edge.
        let t = try three(400, 400) { s in
            s.fill(Color(white: 0.7)); s.stroke(.black); s.strokeWeight(4); s.hollow(18)
            switch shape {
            case "rect": s.drawRect(81, 101, 240, 180)
            case "star": s.drawStar(200, 200, 160, 70, points: 5)
            case "heart": s.drawHeart(200, 200, 240)
            case "ellipse": s.drawEllipse(200, 200, 160, 80)
            default: s.drawTriangle(200, 220, 140)
            }
        }
        let rims = dark(t.canvas)
        #expect(rims > 3_000, "the probe drew no rims")
        #expect(abs(Double(dark(t.svg)) / Double(rims) - 1) < 0.02, "\(shape): the SVG's rims hold \(dark(t.svg)) dark pixels, the canvas's \(rims)")
        #expect(abs(Double(dark(t.pdf)) / Double(rims) - 1) < 0.02, "\(shape): the PDF's rims hold \(dark(t.pdf)) dark pixels, the canvas's \(rims)")
        // The band between the rims is filled, in the files as on the canvas.
        let filled = count(t.canvas) { r, _, _ in r > 150 && r < 210 }
        #expect(filled > 5_000)
        #expect(abs(Double(count(t.svg) { r, _, _ in r > 150 && r < 210 }) / Double(filled) - 1) < 0.05)
    }

    /// A thick outline has the canvas's corners in the file, and a sharp corner
    /// reaches as far.
    @Test func anOutlinesCornersAreTheCanvassCorners() throws {
        let box = try three(400, 400) { s in s.noFill(); s.stroke(.black); s.strokeWeight(40); s.drawRect(100, 100, 200, 150) }
        #expect(box.canvas.gray(83, 83) > 192, "the canvas rounds an outline's outer corner")
        #expect(box.svg.gray(83, 83) > 192 && box.pdf.gray(83, 83) > 192, "a file miters a built-in shape's outline")
        // The same for the shapes with sharper corners: the outline's ink is the canvas's.
        for shape in ["star", "triangle"] {
            let t = try three { s in
                s.noFill(); s.stroke(.black); s.strokeWeight(12)
                if shape == "star" { s.drawStar(100, 100, 70, 30, points: 5) } else { s.drawTriangle(100, 110, 70) }
            }
            #expect(abs(Double(dark(t.svg)) / Double(dark(t.canvas)) - 1) < 0.01 && abs(Double(dark(t.pdf)) / Double(dark(t.canvas)) - 1) < 0.01,
                    "a \(shape)'s outline: canvas \(dark(t.canvas)), SVG \(dark(t.svg)), PDF \(dark(t.pdf))")
        }
        let spike = try three(700, 700) { s in s.noFill(); s.stroke(.black); s.strokeWeight(20); s.drawPolyline([Vector2(100, 259.5), Vector2(500, 330), Vector2(100, 400.5)]) }
        let reach = rightmostDark(spike.canvas)
        #expect(abs(rightmostDark(spike.svg) - reach) <= 2 && abs(rightmostDark(spike.pdf) - reach) <= 2,
                "a 20-degree corner reaches \(reach) on the canvas, \(rightmostDark(spike.svg)) in the SVG, \(rightmostDark(spike.pdf)) in the PDF")
    }

    /// A blend mode survives into the file, or the file says it was dropped.
    /// The PDF is read back by the system's renderer; the system's SVG renderer
    /// draws every shape plain, so the SVG is read as text, for the name the
    /// format gives the mode.
    @Test(arguments: [BlendMode.multiply, .screen, .lightest, .darkest, .add, .subtract])
    func aBlendModeSurvivesOrIsNamed(mode: BlendMode) throws {
        // Two colors whose channels are full or empty: yellow under cyan for a
        // mode that darkens, and red under green on black for one that lightens.
        let lightens = mode == .add || mode == .screen || mode == .lightest
        func sketch() -> Canvas {
            canvas { s in
                s.noStroke()
                if lightens { s.fill(.black); s.drawRect(0, 0, 200, 200) }
                s.fill(lightens ? Color(red: 1, green: 0, blue: 0) : Color(red: 1, green: 1, blue: 0)); s.drawRect(20, 20, 120, 120)
                s.blendMode(mode)
                s.fill(lightens ? Color(red: 0, green: 1, blue: 0) : Color(red: 0, green: 1, blue: 1)); s.drawRect(60, 60, 120, 120)
            }
        }
        let shown = Pixels(try OllinApp.image(of: sketch()))
        let svg = try OllinApp.svg(of: sketch())
        let pdf = try drawn(pdf: try OllinApp.pdf(of: sketch()), 200, 200)
        // The overlap is not the first shape's own color: the mode did something.
        #expect((0..<3).contains { shown.channel($0, 100, 100) != shown.channel($0, 40, 40) }, "the mode changes nothing on the canvas")
        if let name = mode.svgName {
            #expect(svg.contains("mix-blend-mode:\(name)"), "the SVG does not name \(mode)")
        } else {
            #expect(svg.contains("blendMode(.subtract) are written unblended"), "the SVG says nothing of the mode it dropped")
        }
        // Full and empty channels blend the same in light and in encoded
        // values, so where the PDF has the mode its overlap is the canvas's.
        if mode.pdfMode != nil {
            for channel in 0..<3 {
                #expect(abs(pdf.channel(channel, 100, 100) - shown.channel(channel, 100, 100)) <= 6,
                        "\(mode): channel \(channel) of the overlap is \(shown.channel(channel, 100, 100)) on the canvas and \(pdf.channel(channel, 100, 100)) in the PDF")
            }
        }
    }

    /// What the canvas does not show is not in the file.
    @Test(arguments: ["a layer that was never drawn back", "a shape a later background wiped", "a subtract block"])
    func whatTheCanvasDoesNotShowIsNotInTheFile(drawing: String) throws {
        final class Hidden: Sketch {
            var drawing = ""
            override var canvasSize: CanvasSize { .square(200) }
            override func setup() { noLoop() }
            override func draw() {
                background(.white)
                fill(.black); noStroke()
                switch drawing {
                case "a layer that was never drawn back":
                    let layer = makeRenderTarget()
                    withTarget(layer) { drawRect(0, 0, 200, 200) }
                case "a shape a later background wiped":
                    drawRect(20, 20, 60, 60)
                    background(.white)
                    drawCircle(150, 150, 20)
                default:
                    subtract { drawCircle(100, 100, 60); drawCircle(130, 100, 60) }
                }
            }
        }
        func sketch() -> Hidden { let s = Hidden(); s.drawing = drawing; return s }
        let shown = dark(Pixels(try OllinApp.image(of: sketch())))
        let svg = dark(try drawn(svg: try OllinApp.svg(of: sketch()), 200, 200))
        let pdf = dark(try drawn(pdf: try OllinApp.pdf(of: sketch()), 200, 200))
        #expect(abs(svg - shown) <= max(40, shown / 20), "\(drawing): the SVG holds \(svg) dark pixels, the canvas \(shown)")
        #expect(abs(pdf - shown) <= max(40, shown / 20), "\(drawing): the PDF holds \(pdf) dark pixels, the canvas \(shown)")
    }

    /// One sketch of the layer statements below.
    private final class Layered: Sketch {
        var drawing = ""
        override var canvasSize: CanvasSize { .square(200) }
        override func setup() { noLoop() }
        override func draw() {
            background(.white)
            noStroke(); fill(.black)
            switch drawing {
            case "drawn back whole":
                let layer = makeRenderTarget()
                withTarget(layer) { drawRect(20, 20, 60, 60); drawCircle(150, 150, 30) }
                drawImage(layer.image, 0, 0)
            case "placed, and cut by its own edge":
                let layer = makeRenderTarget(width: 100, height: 100)
                withTarget(layer) { drawCircle(50, 50, 70) }   // the disc spills past the layer
                drawImage(layer.image, 60, 40, 120, 80)
            case "with a background of its own":
                let layer = makeRenderTarget(width: 80, height: 80)
                withTarget(layer) { background(.black); fill(.white); drawCircle(40, 40, 20) }
                drawImage(layer.image, 30, 30)
            case "drawn back before it is drawn into":
                let layer = makeRenderTarget()
                drawImage(layer.image, 0, 0)
                withTarget(layer) { drawRect(50, 50, 100, 100) }
            case "wiped by a background in a later block":
                let layer = makeRenderTarget()
                withTarget(layer) { drawRect(0, 0, 200, 200) }
                withTarget(layer) { background(.clear); drawCircle(100, 100, 30) }
                drawImage(layer.image, 0, 0)
            case "drawn into another layer":
                let inner = makeRenderTarget(width: 60, height: 60), outer = makeRenderTarget()
                withTarget(inner) { drawCircle(30, 30, 25) }
                withTarget(outer) { drawImage(inner.image, 20, 20); drawImage(inner.image, 110, 110) }
                drawImage(outer.image, 0, 0)
            case "see-through":
                let layer = makeRenderTarget()
                withTarget(layer) { drawRect(20, 20, 100, 100); drawRect(80, 80, 100, 100) }
                tint(Color.white.withAlpha(0.5))
                drawImage(layer.image, 0, 0)
            case "under a filter":
                let layer = makeRenderTarget()
                withTarget(layer) { drawRect(60, 60, 80, 80) }
                drawImage(layer.filtered(.gaussianBlur(radius: 2)).image, 0, 0)
            case "clipped by an open outline":
                withClip(Shape(contours: [Contour([Vector2(20, 20), Vector2(180, 20), Vector2(180, 180)], closed: false)])) {
                    drawRect(0, 0, 200, 200)
                }
            case "clipped by a closed outline and an open one":
                // Only the closed outline has a region to clip to.
                withClip(Shape(contours: [
                    Contour([Vector2(20, 20), Vector2(90, 20), Vector2(90, 90), Vector2(20, 90)], closed: true),
                    Contour([Vector2(110, 110), Vector2(180, 110), Vector2(180, 180)], closed: false),
                ])) { drawRect(0, 0, 200, 200) }
            case "wiped inside a clip":
                withClip(Rectangle(x: 50, y: 50, width: 100, height: 100)) {
                    drawRect(0, 0, 200, 200)
                    background(.white)
                    drawCircle(100, 100, 80)
                }
            default:   // wiped from inside an overlay
                drawRect(10, 10, 50, 50)
                withOverlay { drawRect(100, 100, 50, 50); background(.white); drawCircle(150, 50, 20) }
            }
        }
    }

    private func layered(_ drawing: String) throws -> (canvas: Pixels, svg: Pixels, pdf: Pixels) {
        func sketch() -> Layered { let s = Layered(); s.drawing = drawing; return s }
        return (Pixels(try OllinApp.image(of: sketch())),
                try drawn(svg: try OllinApp.svg(of: sketch()), 200, 200),
                try drawn(pdf: try OllinApp.pdf(of: sketch()), 200, 200))
    }

    /// A layer is in the file where the canvas shows it: its drawing where it
    /// was drawn back, at the size and inside the rectangle it was drawn back
    /// into, whenever in the frame it was drawn into; and what a clip or a
    /// later background took off the canvas is off the file.
    @Test(arguments: ["drawn back whole", "placed, and cut by its own edge", "with a background of its own",
                      "drawn back before it is drawn into", "wiped by a background in a later block",
                      "drawn into another layer", "clipped by an open outline",
                      "clipped by a closed outline and an open one", "wiped inside a clip",
                      "wiped from inside an overlay"])
    func aLayerIsInTheFileWhereTheCanvasShowsIt(drawing: String) throws {
        let t = try layered(drawing)
        let shown = dark(t.canvas)
        if drawing != "clipped by an open outline" { #expect(shown > 1_000, "the probe drew nothing") }
        #expect(abs(dark(t.svg) - shown) <= max(40, shown / 50), "\(drawing): the SVG holds \(dark(t.svg)) dark pixels, the canvas \(shown)")
        #expect(abs(dark(t.pdf) - shown) <= max(40, shown / 50), "\(drawing): the PDF holds \(dark(t.pdf)) dark pixels, the canvas \(shown)")
        // The same places, not only the same amount.
        for (x, y) in [(50, 50), (100, 100), (150, 150), (150, 50), (40, 140)] where t.canvas.gray(x, y) < 16 || t.canvas.gray(x, y) > 239 {
            #expect(abs(t.svg.gray(x, y) - t.canvas.gray(x, y)) < 16 && abs(t.pdf.gray(x, y) - t.canvas.gray(x, y)) < 16,
                    "\(drawing): (\(x), \(y)) is \(t.canvas.gray(x, y)) on the canvas, \(t.svg.gray(x, y)) in the SVG, \(t.pdf.gray(x, y)) in the PDF")
        }
    }

    /// A layer drawn back see-through is one picture: where two of its shapes
    /// overlap it is no darker than where one lies alone.
    @Test func aSeeThroughLayerIsOnePicture() throws {
        let t = try layered("see-through")
        for (name, p) in [("canvas", t.canvas), ("SVG", t.svg), ("PDF", t.pdf)] {
            #expect(p.gray(50, 50) > 60 && p.gray(50, 50) < 235, "the \(name)'s layer reads \(p.gray(50, 50)), neither see-through nor there")
            #expect(abs(p.gray(100, 100) - p.gray(50, 50)) <= 2, "the \(name)'s overlap reads \(p.gray(100, 100)) and one shape alone \(p.gray(50, 50))")
        }
    }

    /// A filter over a layer is a picture a vector file cannot hold; the file
    /// carries the layer's own drawing in its place, where it was drawn back.
    @Test func aFilteredLayerIsItsOwnDrawingInTheFile() throws {
        let t = try layered("under a filter")
        #expect(dark(t.svg) == 6_400 && dark(t.pdf) == 6_400, "the SVG holds \(dark(t.svg)) dark pixels, the PDF \(dark(t.pdf))")
        #expect(abs(dark(t.canvas) - 6_400) < 600)
    }

    /// A merged field is the same region in the file: its outline is traced
    /// where the canvas's fragment finds the field's edge.
    @Test(arguments: ["a smooth union", "an intersection", "a mirrored block", "a field built by hand",
                      "a unit field under a scale", "a stroked union", "a bridge between two discs",
                      "a stepped joint", "a ribbed joint", "a beveled cut", "a sculpted block"])
    func aMergedFieldIsTheSameRegionInTheFile(drawing: String) throws {
        let t = try three { s in
            s.fill(.black); s.noStroke()
            switch drawing {
            case "a smooth union": s.smoothUnion(k: 20) { s.drawCircle(70, 100, 40); s.drawRect(100, 70, 70, 60) }
            case "an intersection": s.intersect { s.drawCircle(80, 100, 60); s.drawStar(110, 100, 70, 30, points: 5) }
            case "a mirrored block": s.translate(100, 100); s.mirrored { s.drawCircle(40, 10, 25) }
            case "a field built by hand":
                s.translate(100, 100)
                s.drawSDF(SDF.circle(radius: 50).subtract(SDF.rect(width: 60, height: 20).at(20, 0))
                    .smoothUnion(SDF.star(outerRadius: 30, innerRadius: 12, points: 5).at(-50, -50), k: 10))
            case "a unit field under a scale":
                s.translate(100, 100); s.scale(60)
                s.subtract { s.drawCircle(0, 0, 1); s.drawCircle(0.5, 0, 1) }
            // Two discs that do not touch, joined by the blend alone: the
            // bridge lies outside both, where each is read from a distance.
            case "a bridge between two discs": s.smoothUnion(k: 60) { s.drawCircle(60, 100, 30); s.drawCircle(140, 100, 30) }
            case "a stepped joint": s.stairsUnion(radius: 24, steps: 3) { s.drawRect(30, 90, 140, 60); s.drawRect(80, 30, 50, 100) }
            case "a ribbed joint": s.columnsUnion(radius: 24, count: 3) { s.drawRect(30, 90, 140, 60); s.drawRect(80, 30, 50, 100) }
            case "a beveled cut": s.chamferSubtract(radius: 14) { s.drawRect(30, 40, 140, 120); s.drawCircle(100, 100, 40) }
            case "a sculpted block":
                s.sculpt { s.drawCircle(100, 100, 70); s.carve(); s.drawRect(60, 85, 80, 30); s.add(); s.blend(12); s.drawCircle(100, 40, 22) }
            default:
                s.noFill(); s.stroke(.black); s.strokeWeight(6)
                s.union { s.drawCircle(80, 100, 50); s.drawHeart(125, 100, 90) }
            }
        }
        let shown = dark(t.canvas)
        #expect(shown > 1_500, "the probe drew nothing")
        // The canvas lays a filled region's soft edge outside it, so it reads
        // a few percent heavier than the region itself; a stroke is exact.
        #expect(abs(Double(dark(t.svg)) / Double(shown) - 1) < 0.05, "\(drawing): the SVG holds \(dark(t.svg)) dark pixels, the canvas \(shown)")
        #expect(abs(Double(dark(t.pdf)) / Double(shown) - 1) < 0.05, "\(drawing): the PDF holds \(dark(t.pdf)) dark pixels, the canvas \(shown)")
    }

    /// A paper-sized sketch has one physical size in both files.
    @Test func aPaperSizedSketchHasOnePhysicalSize() throws {
        final class Sheet: Sketch {
            override var canvasSize: CanvasSize { .a4 }
            override func setup() { noLoop() }
            override func draw() { background(.white) }
        }
        let pdf = try OllinApp.pdf(of: Sheet())
        let provider = try #require(CGDataProvider(data: pdf as CFData))
        let media = try #require(CGPDFDocument(provider)?.page(at: 1)).getBoxRect(.mediaBox)
        #expect(abs(media.width / 72 * 25.4 - 210) < 0.5, "the PDF page is \(media.width / 72 * 25.4) mm wide")
        // The width an SVG reader gives the page: a bare number is CSS pixels, 96 to the inch.
        let svg = try OllinApp.svg(of: Sheet())
        let attribute = try #require(svg.range(of: " width=\""))
        let value = svg[attribute.upperBound...].prefix { $0 != "\"" }
        let number = try #require(Double(value.prefix { $0.isNumber || $0 == "." }))
        let unit = value.drop { $0.isNumber || $0 == "." }
        let millimeters = unit == "mm" ? number : unit == "pt" ? number / 72 * 25.4 : unit == "in" ? number * 25.4 : number / 96 * 25.4
        #expect(abs(millimeters - 210) < 0.5, "the SVG page is \(millimeters) mm wide (width=\"\(value)\")")
        // The system's reader takes the size the same way: one picture, whatever its units.
        #expect(try drawn(svg: svg, 200, 283).gray(100, 140) > 250)
        // A page at print resolution keeps its sheet, with its pixels as the drawing's own units.
        final class Fine: Sketch {
            override var canvasSize: CanvasSize { .a4.dpi(300) }
            override func setup() { noLoop() }
            override func draw() { background(.white) }
        }
        let fine = try OllinApp.svg(of: Fine())
        #expect(fine.contains("width=\"595pt\" height=\"842pt\" viewBox=\"0 0 2479 3508\""))
        // A canvas given in pixels has no sheet, and says its size in pixels.
        #expect(try OllinApp.svg(of: canvas { _ in }).contains("width=\"200\" height=\"200\""))
    }

    /// A stepped ramp keeps its hard edge in the file.
    @Test func aSteppedRampKeepsItsHardEdge() throws {
        let t = try three(400, 100) { s in
            s.noStroke(); s.fill(.linear(from: Vector2(0, 0), to: Vector2(400, 0), Ramp.stepped([.black, .white]))); s.drawRect(0, 0, 400, 100)
        }
        #expect(t.canvas.gray(180, 50) < 8 && t.canvas.gray(220, 50) > 247)
        #expect(t.svg.gray(180, 50) < 8 && t.pdf.gray(180, 50) < 8, "at 180 the SVG reads \(t.svg.gray(180, 50)), the PDF \(t.pdf.gray(180, 50))")
        #expect(t.svg.gray(220, 50) > 247 && t.pdf.gray(220, 50) > 247, "at 220 the SVG reads \(t.svg.gray(220, 50)), the PDF \(t.pdf.gray(220, 50))")
    }

    /// A line of no length is the same in the file as on the canvas.
    @Test func aLineOfNoLengthIsTheSameInTheFile() throws {
        let t = try three { s in s.stroke(.black); s.strokeCap(.round); s.strokeWeight(20); s.drawLine(100, 100, 100, 100) }
        #expect(abs(dark(t.svg) - dark(t.canvas)) < 20 && abs(dark(t.pdf) - dark(t.canvas)) < 20, "canvas \(dark(t.canvas)), SVG \(dark(t.svg)), PDF \(dark(t.pdf))")
    }

    /// Hatching covers what the fill covers.
    @Test func hatchingCoversWhatTheFillCovers() throws {
        let star: [Vector2] = (0..<5).map { i in
            let a = -Double.pi / 2 + Double(i) * 4 * Double.pi / 5
            return Vector2(100 + 80 * cos(a), 100 + 80 * sin(a))
        }
        func center(_ p: Pixels) -> Int { var n = 0; for y in 90..<110 { for x in 90..<110 where p.gray(x, y) < 128 { n += 1 } }; return n }
        let filled = Pixels(try OllinApp.image(of: canvas { s in s.noStroke(); s.fill(.black); s.drawPolygon(star) }))
        let hatched = try drawn(svg: try OllinApp.svg(of: canvas { s in s.noStroke(); s.fill(.black); s.drawPolygon(star) },
                                                      hatching: Hatching(spacing: 4, usesToneDensity: false, keepsOutline: false)), 200, 200)
        #expect(center(filled) == 400, "the canvas fills a pentagram's middle")
        #expect(center(hatched) > 40, "the middle of a hatched pentagram holds \(center(hatched)) dark pixels")
    }

    /// A DXF lists what was drawn in the order it was drawn.
    @Test func aDXFKeepsTheOrderOfTheDrawing() throws {
        let dxf = try OllinApp.dxf(of: canvas { s in
            s.noFill(); s.stroke(.red); s.drawCircle(50, 50, 20); s.stroke(.black); s.drawLine(10, 10, 90, 10); s.stroke(.red); s.drawLine(10, 90, 90, 90)
        }, settings: DXF(width: 100))
        // Group codes come in pairs: a code line, then its value.
        let lines = dxf.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        var entities: [String] = []
        var inEntities = false, current = ""
        for i in stride(from: 0, to: lines.count - 1, by: 2) {
            let code = lines[i], value = lines[i + 1]
            if code == "2", value == "ENTITIES" { inEntities = true; continue }
            if code == "0", value == "ENDSEC" { inEntities = false }
            guard inEntities else { continue }
            if code == "0" { current = value }
            if code == "8" { entities.append(current) }
        }
        #expect(entities.sorted() == ["CIRCLE", "LINE", "LINE"])
        try pinned("measured 2026-12-02: circles are gathered and written after the lines, and a layer is written whole, so a red circle, a black line, and a red line come out as the black line, the red line, the red circle") {
            #expect(entities == ["CIRCLE", "LINE", "LINE"], "the file lists \(entities)")
        }
    }

    // MARK: G-code, read by an interpreter

    private struct Plot {
        var drawn = 0.0, travel = 0.0
        var minX = Double.infinity, minY = Double.infinity, maxX = -Double.infinity, maxY = -Double.infinity
        var cutsWithThePenUp = 0
        var moves: [(x: Double, y: Double, down: Bool)] = []
    }

    /// A G-code interpreter for a pen: G0 and G1 in absolute millimeters from
    /// X0 Y0, the pen down while Z is at or under zero.
    private func interpret(_ program: String) -> Plot {
        var plot = Plot()
        var x = 0.0, y = 0.0, z = 1.0
        for raw in program.components(separatedBy: .newlines) {
            let line = raw.components(separatedBy: ";")[0].trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("G0 ") || line.hasPrefix("G1 ") else { continue }
            var nx = x, ny = y, nz = z
            for word in line.split(separator: " ").dropFirst() {
                guard let value = Double(word.dropFirst()) else { continue }
                switch word.first { case "X": nx = value; case "Y": ny = value; case "Z": nz = value; default: break }
            }
            let length = ((nx - x) * (nx - x) + (ny - y) * (ny - y)).squareRoot()
            if length > 0 {
                if z <= 0 {
                    plot.drawn += length
                    plot.minX = min(plot.minX, x, nx); plot.maxX = max(plot.maxX, x, nx); plot.minY = min(plot.minY, y, ny); plot.maxY = max(plot.maxY, y, ny)
                } else {
                    plot.travel += length
                    if line.hasPrefix("G1") { plot.cutsWithThePenUp += 1 }
                }
                plot.moves.append((nx, ny, z <= 0))
            }
            x = nx; y = ny; z = nz
        }
        return plot
    }

    /// The pen draws what was drawn: the length an interpreter adds up with the
    /// pen down is the length of the lines, inside the sheet, with no cut made
    /// in the air and no number a controller would misread.
    @Test func thePenDrawsWhatWasDrawn() throws {
        // Fixed lines, so a failure repeats: a spread of lengths and angles.
        let lines: [(Vector2, Vector2)] = (0..<24).map { i in
            let a = Double(i) * 0.61, r = 20 + Double(i * 7 % 60)
            let c = Vector2(100 + 50 * cos(Double(i) * 1.7), 100 + 50 * sin(Double(i) * 2.3))
            return (c - Vector2(cos(a), sin(a)) * r / 2, c + Vector2(cos(a), sin(a)) * r / 2)
        }
        let expected = lines.reduce(0.0) { $0 + ($1.1 - $1.0).length }
        let program = try OllinApp.gcode(of: canvas { s in
            s.noFill(); s.stroke(.black)
            for line in lines { s.drawLine(line.0, line.1) }
            s.drawPolyline([Vector2(20, 20), Vector2(60, 20), Vector2(60, 40)], closed: true)
        }, settings: GCode(.plotter(), width: 150, margin: 10, joinTolerance: 0))
        let plot = interpret(program)
        let diagonal: Double = (40.0 * 40.0 + 20.0 * 20.0).squareRoot()
        let triangle: Double = 60 + diagonal
        let scale = 150.0 / 200
        #expect(abs(plot.drawn - (expected + triangle) * scale) < 0.01 * expected * scale, "the pen drew \(plot.drawn) mm of \((expected + triangle) * scale)")
        #expect(plot.cutsWithThePenUp == 0)
        #expect(plot.minX >= 10 - 0.001 && plot.minY >= 10 - 0.001 && plot.maxX <= 160 + 0.001 && plot.maxY <= 160 + 0.001, "the drawing leaves its sheet")
        let words = program.components(separatedBy: .newlines).filter { $0.hasPrefix("G") }.map { $0.components(separatedBy: ";")[0] }.joined(separator: " ")
        #expect(!words.contains("e") && !words.contains("E") && !words.contains(","), "a number is written in a form a controller may not read")
    }

    /// The travel a program reports is the travel a machine makes.
    @Test func theHeadersTravelIsTheTravel() throws {
        let settings = GCode(.plotter(), width: 100, margin: 10)
        let tool = settings.toolpath([Contour([Vector2(0, 100), Vector2(100, 100)], closed: false)], in: Rectangle(x: 0, y: 0, width: 100, height: 100))
        let plot = interpret(tool.program)
        #expect(abs(plot.drawn - tool.drawnLength) < 0.01)
        try pinned("measured 2026-12-02: the plan measures travel from the drawing's corner and does not count the way home, where the program starts and ends at X0 Y0, so with a 10 mm margin one line along the sheet's edge reports 100 mm of travel and makes 124.6") {
            #expect(abs(plot.travel - tool.travelLength) < 0.01, "the header says \(tool.travelLength) mm, the machine travels \(plot.travel)")
        }
    }

    /// A circle is as round however its radius was reached.
    @Test func aCircleIsAsRoundHoweverItsRadiusWasReached() throws {
        let k = 300.0 / 1080
        func worst(_ program: String) -> Double {
            var worst = 0.0
            var previous: (x: Double, y: Double)?
            for move in interpret(program).moves {
                if move.down, let p = previous {
                    let mx = (move.x + p.x) / 2 - 540 * k, my = (move.y + p.y) / 2 - 540 * k
                    worst = max(worst, abs(400 * k - (mx * mx + my * my).squareRoot()))
                }
                previous = (move.x, move.y)
            }
            return worst
        }
        let direct = worst(try OllinApp.gcode(of: canvas(1080, 1080) { s in s.noFill(); s.stroke(.black); s.drawCircle(540, 540, 400) }, settings: GCode(.plotter(), width: 300)))
        let scaled = worst(try OllinApp.gcode(of: canvas(1080, 1080) { s in
            s.noFill(); s.stroke(.black); s.translate(540, 540); s.scale(400); s.strokeWeight(1 / 400.0); s.drawCircle(0, 0, 1)
        }, settings: GCode(.plotter(), width: 300)))
        #expect(direct < 0.02, "a circle drawn at its size strays \(direct) mm from round")
        try pinned("measured 2026-12-02: the number of sides is chosen from the radius before the transform, so a unit circle scaled to 400 is cut into 48 sides where the same circle drawn at 400 gets 320, and on a 300 mm plot it strays 0.24 mm from round against 0.006") {
            #expect(scaled < 0.02, "a unit circle scaled up strays \(scaled) mm from round")
        }
    }

    /// A stroke plots once, along its centerline, when it is there to plot.
    @Test func aStrokePlotsOnceAlongItsCenterline() throws {
        func plotted(_ style: @escaping @MainActor (Sketch) -> Void) throws -> Double {
            interpret(try OllinApp.gcode(of: canvas { s in s.noFill(); s.stroke(.black); s.strokeWeight(6); style(s); s.drawLine(20, 100, 180, 100) }, settings: GCode(.plotter(), width: 200))).drawn
        }
        #expect(abs(try plotted { _ in } - 160) < 0.01)
        try pinned("measured 2026-12-02: a stroke under a width profile is recorded as a filled outline and a fill's outline is what gets plotted, so a profiled line of 160 mm plots 439 mm, around the ribbon") {
            let profiled = try plotted { $0.strokeProfile { t in 0.2 + 0.8 * sin(t * .pi) } }
            #expect(abs(profiled - 160) < 1, "a profiled line of 160 plots \(profiled) mm")
        }
        try pinned("measured 2026-12-02: a stroke whose color is fully clear is still a stroke to the plotter, and its 160 mm are drawn") {
            let clear = try plotted { $0.stroke(Color.black.withAlpha(0)) }
            #expect(clear < 0.01, "a clear stroke plots \(clear) mm")
        }
    }

    /// A stroke lying on its clip's edge plots whole or not at all.
    @Test func aStrokeOnItsClipsEdgePlotsWholeOrNotAtAll() throws {
        let plot = interpret(try OllinApp.gcode(of: canvas { s in
            s.noFill(); s.stroke(.black); s.withClip(Rectangle(x: 20, y: 20, width: 60, height: 60)) { s.drawRect(20, 20, 60, 60) }
        }, settings: GCode(.plotter(), width: 200)))
        try pinned("measured 2026-12-02: a segment is kept by asking whether its midpoint is inside the clip, and the question is half open, so of a square drawn on its own clip the top and left sides plot and the bottom and right do not: 120 mm of 240, where the canvas shows all four") {
            #expect(abs(plot.drawn - 240) < 0.5 || plot.drawn < 0.5, "the pen drew \(plot.drawn) mm")
        }
    }

    // MARK: Embroidery, read by a stitch decoder

    /// The needle's path from a `.dst` file, decoded by the format's own rules:
    /// three bytes a record, each bit a step of 1, 3, 9, 27, or 81 tenths of a
    /// millimeter, the top two bits of the third byte a jump or a color change.
    private func stitches(_ data: Data) -> (penetrations: Int, sewn: Double) {
        let bytes = [UInt8](data)
        var x = 0, y = 0, penetrations = 0
        var sewn = 0.0
        var last: (Double, Double)?
        for i in stride(from: 512, to: bytes.count - 2, by: 3) {
            let b0 = bytes[i], b1 = bytes[i + 1], b2 = bytes[i + 2]
            if b2 == 0xF3 { break }
            func bit(_ byte: UInt8, _ n: UInt8, _ step: Int) -> Int { byte & (1 << n) != 0 ? step : 0 }
            let dx: [Int] = [bit(b0, 0, 1), bit(b0, 1, -1), bit(b0, 2, 9), bit(b0, 3, -9), bit(b1, 0, 3), bit(b1, 1, -3), bit(b1, 2, 27), bit(b1, 3, -27), bit(b2, 2, 81), bit(b2, 3, -81)]
            let dy: [Int] = [bit(b0, 7, 1), bit(b0, 6, -1), bit(b0, 5, 9), bit(b0, 4, -9), bit(b1, 7, 3), bit(b1, 6, -3), bit(b1, 5, 27), bit(b1, 4, -27), bit(b2, 5, 81), bit(b2, 4, -81)]
            x += dx.reduce(0, +)
            y += dy.reduce(0, +)
            if b2 & 0xC0 != 0 { last = nil; continue }
            let here = (Double(x) / 10, Double(y) / 10)
            if let l = last { sewn += ((here.0 - l.0) * (here.0 - l.0) + (here.1 - l.1) * (here.1 - l.1)).squareRoot() }
            penetrations += 1
            last = here
        }
        return (penetrations, sewn)
    }

    /// Every path is sewn from its first point: the thread laid down is as long
    /// as the line that was drawn.
    @Test func everyPathIsSewnFromItsFirstPoint() throws {
        let settings = Embroidery(width: 200)
        let sheet = Rectangle(x: 0, y: 0, width: 200, height: 100)
        let line = stitches(settings.data([Contour([Vector2(20, 50), Vector2(40, 50)], closed: false)], in: sheet))
        let rect = stitches(settings.data([Contour([Vector2(50, 25), Vector2(150, 25), Vector2(150, 75), Vector2(50, 75)], closed: true)], in: sheet))
        #expect(line.penetrations >= 8 && rect.penetrations >= 100, "the decoder read no stitches")
        try pinned("measured 2026-12-02: the needle is carried to a path's first point by a jump and comes down first one stitch along, so a 20 mm line is sewn for 17.5 mm with 8 penetrations where 9 make it whole, and a closed 100 by 50 rectangle for 297.5 of its 300") {
            #expect(abs(line.sewn - 20) < 0.15, "a 20 mm line is sewn for \(line.sewn) mm")
            #expect(abs(rect.sewn - 300) < 0.3, "a 300 mm outline is sewn for \(rect.sewn) mm")
        }
    }

    // MARK: A mesh for a printer

    private struct Solid { var triangles: [[SIMD3<Float>]] = []; var normals: [SIMD3<Float>] = [] }

    /// A binary STL read back: eighty bytes, a count, then fifty bytes a triangle.
    private func readSTL(_ data: Data) -> Solid {
        var solid = Solid()
        let count = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 80, as: UInt32.self) })
        for t in 0..<count {
            func vector(_ k: Int) -> SIMD3<Float> {
                data.withUnsafeBytes { raw in
                    SIMD3(raw.loadUnaligned(fromByteOffset: 84 + t * 50 + k * 12, as: Float.self),
                          raw.loadUnaligned(fromByteOffset: 84 + t * 50 + k * 12 + 4, as: Float.self),
                          raw.loadUnaligned(fromByteOffset: 84 + t * 50 + k * 12 + 8, as: Float.self))
                }
            }
            solid.normals.append(vector(0))
            solid.triangles.append([vector(1), vector(2), vector(3)])
        }
        return solid
    }

    private func cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    /// A closed solid is closed in its file: every edge is shared by two
    /// triangles going opposite ways, the normals face the way the winding
    /// says, and the file encloses the solid's volume.
    @Test(arguments: ["sphere", "torus", "box"])
    func aClosedSolidIsClosedInItsFile(name: String) throws {
        let mesh: Mesh, volume: Double
        switch name {
        case "sphere": mesh = .sphere(radius: 10, segments: 48, rings: 24); volume = 4.0 / 3 * .pi * 1000
        case "torus": mesh = .torus(radius: 10, tube: 3); volume = 2 * .pi * .pi * 10 * 9
        default: mesh = .box(width: 4, height: 6, depth: 10); volume = 240
        }
        let solid = readSTL(try #require(mesh.data(as: .stl)))
        var edges: [String: Int] = [:]
        var enclosed = 0.0
        var disagreeing = 0
        func key(_ v: SIMD3<Float>) -> String { "\(v.x.bitPattern),\(v.y.bitPattern),\(v.z.bitPattern)" }
        for (triangle, normal) in zip(solid.triangles, solid.normals) {
            let a = triangle[0], b = triangle[1], c = triangle[2]
            for (p, q) in [(a, b), (b, c), (c, a)] { edges[key(p) + ">" + key(q), default: 0] += 1 }
            let face = cross(b - a, c - a)
            enclosed += Double((a * cross(b, c)).sum()) / 6
            if (face * normal).sum() < 0 { disagreeing += 1 }
        }
        var open = 0
        for (edge, uses) in edges {
            let ends = edge.components(separatedBy: ">")
            if uses != 1 || edges[ends[1] + ">" + ends[0]] != 1 { open += 1 }
        }
        #expect(open == 0, "\(open) of \(edges.count) edges are not shared by two triangles going opposite ways")
        #expect(disagreeing == 0, "\(disagreeing) normals face against their triangle's winding")
        // A faceted solid falls short of the smooth one by its chords, and never passes it.
        #expect(enclosed > volume * 0.97 && enclosed <= volume * 1.0001, "the file encloses \(enclosed) of \(volume)")
    }

    /// An open mesh keeps the winding it was made with, wherever it sits.
    @Test func anOpenMeshKeepsItsWindingWhereverItSits() throws {
        func normal(at height: Double) throws -> Float {
            // A patch facing up: counterclockwise seen from above.
            let patch = Mesh(positions: [Vector3(0, height, 0), Vector3(0, height, 1), Vector3(1, height, 0)], indices: [0, 1, 2])
            let file = try #require(patch.data(as: .stl, upAxis: .y))
            let triangle = try #require(readSTL(file).triangles.first)
            return cross(triangle[1] - triangle[0], triangle[2] - triangle[0]).y
        }
        #expect(try normal(at: 1) > 0)
        try pinned("measured 2026-12-02: a mesh is turned inside out when its signed volume is negative, and an open patch has no volume to speak of, only a sign that follows where it sits, so the same upward patch is written facing down at y = -1 and up at y = 1") {
            let below = try normal(at: -1)
            #expect(below > 0)
        }
    }

    /// A vertex is the same vertex in every format.
    @Test func aVertexIsTheSameInEveryFormat() throws {
        let mesh = Mesh(positions: [Vector3(0.00005, 0, 0), Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, 1)], indices: [0, 2, 1, 0, 1, 3, 0, 3, 2, 1, 2, 3])
        let stl = readSTL(try #require(mesh.data(as: .stl))).triangles.flatMap { $0 }.map(\.x).filter { $0 != 0 }.map(abs).min()
        #expect(stl == 0.00005, "the STL keeps the small coordinate")
        let obj = String(decoding: try #require(mesh.data(as: .obj)), as: UTF8.self)
        let xs = obj.components(separatedBy: "\n").filter { $0.hasPrefix("v ") }.compactMap { Double($0.split(separator: " ")[1]) }
        try pinned("measured 2026-12-02: the text formats write a coordinate under a ten-thousandth as 0 where six decimals would hold it, so a vertex at x = 0.00005 is 0.00005 in the STL and 0 in the OBJ") {
            #expect(xs.contains { abs($0 - 0.00005) < 1e-6 }, "the OBJ's x values are \(xs)")
        }
    }

    // MARK: Plates

    /// One byte of a plate: 0 is full ink, 255 bare paper, -1 a plate with no pixels.
    private func byte(of plate: Image, at index: Int = 0) -> Int {
        plate.premultipliedPixels().map { Int($0[index]) } ?? -1
    }

    /// A halftone keeps its tone at every screen angle: a flat 30% is dots
    /// covering 30% of the plate.
    @Test(arguments: [0.0, 15, 45, 75, 90])
    func aHalftoneKeepsItsTone(degrees: Double) throws {
        for tone in [0.2, 0.3, 0.6] {
            var plane = [Double](repeating: tone, count: 256 * 256)
            PrintSeparation.halftonePlane(&plane, width: 256, height: 256, pitch: 8, angle: degrees * .pi / 180)
            let inked = plane.reduce(0, +) / Double(plane.count)
            try pinned("measured 2026-12-02: on the axes a whole-pixel pitch samples every cell at the same 64 places, so only nine tones exist: 20% prints as 18.75%, 30% as 25%, and 60% as 50%, at 0 degrees (the yellow plate of a four-color screen) and at 90", when: degrees == 0 || degrees == 90) {
                #expect(abs(inked - tone) < 0.01, "\(tone) at \(degrees) degrees inks \(inked) of the plate")
            }
        }
    }

    /// Process plates are the system's own separation of the color, on a
    /// standard canvas and on a wide one alike.
    @Test func processPlatesAreTheSameOnAWideCanvas() throws {
        final class Swatch: Sketch {
            var isWide = false
            override var canvasSize: CanvasSize { .square(32) }
            override var colorOutput: ColorOutput { isWide ? .wide : .standard }
            override func setup() { noLoop() }
            override func draw() { background(Color(red: 180 / 255.0, green: 120 / 255.0, blue: 90 / 255.0)) }
        }
        func plates(wide: Bool) throws -> [Int] {
            let sketch = Swatch()
            sketch.isWide = wide
            return try OllinApp.plates(of: sketch, profile: .genericCMYK).plates.map { byte(of: $0.master, at: (16 * 32 + 16) * 4) }
        }
        // The oracle: the system's conversion of the same sRGB color into the same profile.
        let color = try #require(CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [180 / 255.0, 120 / 255.0, 90 / 255.0, 1]))
        let converted = try #require(color.converted(to: CGColorSpace(name: CGColorSpace.genericCMYK)!, intent: .relativeColorimetric, options: nil)?.components)
        let expected = converted.prefix(4).map { Int((1 - $0) * 255 + 0.5) }
        let standard = try plates(wide: false)
        #expect(zip(standard, expected).allSatisfy { abs($0 - $1) <= 2 }, "the plates read \(standard), the system separates the color into \(expected)")
        let wide = try plates(wide: true)
        try pinned("measured 2026-12-02: a wide canvas's frame is flattened to 8 bits and then declared Display P3, so the plates of sRGB (180, 120, 90) read [214, 110, 80, 243] on a wide canvas where a standard one and the system's own conversion read [200, 120, 90, 241]") {
            #expect(zip(wide, expected).allSatisfy { abs($0 - $1) <= 2 }, "on a wide canvas the plates read \(wide)")
        }
    }

    /// A see-through pixel means the same thing to both separations: the color
    /// it makes over white paper, in light.
    @Test func aSeeThroughPixelMeansTheSameToBothSeparations() throws {
        func image(_ value: UInt8, alpha: UInt8) throws -> Image {
            try #require(Image(width: 4, height: 4, premultipliedRGBA: (0..<64).map { $0 % 4 == 3 ? alpha : value }))
        }
        // Half-clear black over white is half the light: the gray an opaque 188 is.
        let half = try image(0, alpha: 128), same = try image(188, alpha: 255)
        func spot(_ i: Image) -> Int { byte(of: i.separated(into: [.black]).layers[0].master) }
        func process(_ i: Image) -> [Int] { i.separated(into: .genericCMYK).plates.map { byte(of: $0.master) } }
        #expect(abs(spot(half) - spot(same)) <= 2)
        try pinned("measured 2026-12-02: the process separation lays a see-through pixel over white in encoded values, not in light, so half-clear black separates as the gray 128 does ([123, 145, 154, 250]) where the spot separation and the canvas make it the gray 188 ([193, 208, 215, 255])") {
            #expect(zip(process(half), process(same)).allSatisfy { abs($0 - $1) <= 3 }, "\(process(half)) against \(process(same))")
        }
    }

    /// White paper is bare on every plate, and an ink's own color is on its
    /// plate alone.
    @Test func anInksOwnColorIsOnItsPlateAlone() throws {
        let inks: [Ink] = [.blue, .brightRed]
        func masters(_ color: Color) throws -> [Int] {
            let image = try #require(Image(width: 4, height: 4, premultipliedRGBA: (0..<64).map { i -> UInt8 in
                let c = [color.red, color.green, color.blue, 1.0][i % 4]
                return UInt8((c * 255).rounded())
            }))
            return image.separated(into: inks).layers.map { byte(of: $0.master) }
        }
        #expect(try masters(.white) == [255, 255])
        let blue = try masters(Ink.blue.color), red = try masters(Ink.brightRed.color)
        #expect(blue[0] <= 2 && blue[1] >= 253, "blue ink's color reads \(blue)")
        #expect(red[1] <= 2 && red[0] >= 253, "red ink's color reads \(red)")
    }

    // MARK: GIF, read by ImageIO

    private func flat(_ side: Int, _ pixel: (Int, Int) -> Int) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side { for x in 0..<side { let v = UInt8(pixel(x, y)); let i = (y * side + x) * 4; bytes[i] = v; bytes[i + 1] = v; bytes[i + 2] = v } }
        return try #require(bytes.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)?.makeImage()
        })
    }

    private func readGIF(_ path: String) throws -> (frames: [Pixels], delays: [Double]) {
        let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil))
        var frames: [Pixels] = [], delays: [Double] = []
        for i in 0..<CGImageSourceGetCount(source) {
            frames.append(Pixels(try #require(CGImageSourceCreateImageAtIndex(source, i, nil))))
            let properties = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [CFString: Any]
            let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            delays.append(try #require(gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double))
        }
        return (frames, delays)
    }

    /// A small mark keeps its color in a GIF: a frame of two flat colors comes
    /// back as two colors, however little of the frame one of them covers.
    @Test func aSmallMarkKeepsItsColorInAGIF() throws {
        try withFolder { folder in
            @MainActor func mark(side: Int, size: Int, ground: Int, ink: Int) throws -> Int {
                let writer = try GIFWriter(path: folder + "mark.gif", width: side, height: side)
                let image = try flat(side) { x, y in x >= 100 && x < 100 + size && y >= 100 && y < 100 + size ? ink : ground }
                try writer.append(image, delay: 0.1); try writer.append(image, delay: 0.1); try writer.finish()
                return try readGIF(folder + "mark.gif").frames[0].gray(100 + size / 2, 100 + size / 2)
            }
            #expect(abs(try mark(side: 512, size: 24, ground: 0, ink: 255) - 255) <= 3)
            try pinned("measured 2026-12-02: the color table is not split while the frame's spread of colors stays under three levels, and a small mark moves that spread very little, so a 16-pixel square of gray 60 on a 512-pixel ground of 18 comes back 18, and a 3-pixel white square on black comes back black, under either palette") {
                let gray = try mark(side: 512, size: 16, ground: 18, ink: 60)
                #expect(abs(gray - 60) <= 3, "the gray mark reads \(gray)")
                let white = try mark(side: 512, size: 3, ground: 0, ink: 255)
                #expect(abs(white - 255) <= 3, "the white mark reads \(white)")
            }
        }
    }

    /// A color that arrives after the first frame shows, whatever the size of
    /// the mark that brings it.
    @Test func aColorThatArrivesLateShows() throws {
        try withFolder { folder in
            @MainActor func last(_ palette: GIFWriter.Palette) throws -> [Int] {
                let writer = try GIFWriter(path: folder + "late.gif", width: 160, height: 160, palette: palette)
                for frame in 0...10 {
                    try writer.append(try flat(160) { x, y in
                        (1...10).contains { $0 <= frame && x >= 10 + $0 * 12 && x < 12 + $0 * 12 && y >= 80 && y < 82 } ? 255 : 20
                    }, delay: 0.1)
                }
                try writer.finish()
                let end = try #require(try readGIF(folder + "late.gif").frames.last)
                return (1...10).map { end.gray(10 + $0 * 12, 80) }
            }
            #expect(try last(.perFrame).allSatisfy { $0 > 250 })
            try pinned("measured 2026-12-02: a frame joins the shared table only when eight pixels change or the whole frame moves, so ten 2-pixel white squares arriving one a frame after a flat first frame are all drawn in the ground's gray, 20, to the end") {
                let shared = try last(.shared)
                #expect(shared.allSatisfy { $0 > 250 }, "the late squares read \(shared)")
            }
        }
    }

    /// A GIF's delays add up to the time that was asked for.
    @Test func aGIFsDelaysAddUpToTheTimeAsked() throws {
        final class Counter: Sketch {
            override var canvasSize: CanvasSize { .square(32) }
            override func draw() { background(Color(white: Double(frameCount % 50) / 50)) }
        }
        try withFolder { folder in
            // The exporter retimes the sketch to a rate a GIF can hold.
            for (fps, frames) in [(60, 120), (30, 90), (25, 50)] {
                try OllinApp.exportGIF(Counter(), to: folder + "export.gif", frames: frames, fps: FrameRate(fps, per: 1))
                let total = try readGIF(folder + "export.gif").delays.reduce(0, +)
                #expect(abs(total - Double(frames) / Double(fps)) < 0.011, "\(frames) frames at \(fps) hold \(total) s")
            }
            let writer = try GIFWriter(path: folder + "writer.gif", width: 8, height: 8)
            for frame in 0..<90 { try writer.append(try flat(8) { _, _ in frame * 2 }, delay: 1.0 / 30) }
            try writer.finish()
            let total = try readGIF(folder + "writer.gif").delays.reduce(0, +)
            try pinned("measured 2026-12-02: the writer rounds each delay to a hundredth of a second on its own and carries nothing over, so ninety frames of a thirtieth each hold 2.7 s where 3.0 was asked, and sixty of a sixtieth 1.2 s for 1.0") {
                #expect(abs(total - 3) < 0.011, "ninety thirtieths hold \(total) s")
            }
        }
    }

    // MARK: Video and stills, read by AVFoundation and ImageIO

    private struct Movie { var size = CGSize.zero; var times: [CMTime] = []; var grays: [Int] = []; var duration = 0.0 }

    /// A movie read back frame by frame: each frame's time stamp and the gray
    /// at the middle of its picture.
    private func readMovie(_ path: String) async throws -> Movie {
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        let size = try await track.load(.naturalSize)
        let range = try await track.load(.timeRange)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA])
        reader.add(output)
        reader.startReading()
        var movie = Movie(size: size, duration: range.duration.seconds)
        while let sample = output.copyNextSampleBuffer() {
            movie.times.append(CMSampleBufferGetPresentationTimeStamp(sample))
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            CVPixelBufferLockBaseAddress(buffer, .readOnly)
            let row = CVPixelBufferGetBytesPerRow(buffer)
            let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            movie.grays.append(Int(base[(CVPixelBufferGetHeight(buffer) / 2) * row + (CVPixelBufferGetWidth(buffer) / 2) * 4 + 1]))
            CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
        }
        return movie
    }

    /// A folder for one test's movie, for the caller to remove.
    private func movieFolder() throws -> String {
        let folder = NSTemporaryDirectory() + "ollin-export-invariants-\(UUID().uuidString)/"
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Paints the frame's own number as a gray, so a file's frames can be told apart.
    private final class Numbered: Sketch {
        var w = 64, h = 64
        override var canvasSize: CanvasSize { .size(w, h) }
        override func draw() { background(Color(white: Double(frameCount) * 20 / 255)) }
    }

    /// Every frame of a video is stamped with its time, and holds its own
    /// picture: frame n is at n ticks of the rate, the first is the first frame
    /// drawn, and none is dropped or doubled.
    @Test(arguments: [FrameRate(30, per: 1), FrameRate(60, per: 1), FrameRate.ntsc, FrameRate(25, per: 2)])
    func everyFrameIsStampedWithItsTime(rate: FrameRate) async throws {
        let folder = try movieFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        try OllinApp.exportVideo(Numbered(), to: folder + "numbered.mp4", frames: 10, fps: rate)
        let movie = try await readMovie(folder + "numbered.mp4")
        #expect(movie.times.count == 10)
        for (n, time) in movie.times.enumerated() {
            #expect(CMTimeCompare(time, CMTime(value: CMTimeValue(n * rate.seconds), timescale: CMTimeScale(rate.frames))) == 0,
                    "frame \(n) is stamped \(time.value)/\(time.timescale)")
        }
        #expect(abs(movie.duration - 10 * Double(rate.seconds) / Double(rate.frames)) < 0.002)
        for (n, gray) in movie.grays.enumerated() {
            #expect(abs(gray - (n + 1) * 20) <= 8, "frame \(n) shows gray \(gray)")
        }
    }

    /// A video is its canvas's size, to the pixel.
    @Test(arguments: VideoCodec.allCases)
    func aVideoIsItsCanvassSize(codec: VideoCodec) async throws {
        let folder = try movieFolder()
        defer { try? FileManager.default.removeItem(atPath: folder) }
        func size(_ w: Int, _ h: Int) async throws -> CGSize {
            let sketch = Numbered()
            sketch.w = w; sketch.h = h
            try OllinApp.exportVideo(sketch, to: folder + "sized.mov", frames: 3, fps: 30, codec: codec)
            return try await readMovie(folder + "sized.mov").size
        }
        let even = try await size(100, 76)
        #expect(even == CGSize(width: 100, height: 76))
        let odd = try await size(101, 75)
        try pinned("measured 2026-12-02: the two HEVC codecs and H.264 hold even sizes only, and nothing refuses or names an odd one, so a 101 by 75 canvas is resampled into a 100 by 74 picture (the ProRes codecs keep 101 by 75); the A4 preset, 595 wide, is such a canvas", when: [.h264, .hevc, .hevcWithAlpha].contains(codec)) {
            #expect(odd == CGSize(width: 101, height: 75), "a 101 by 75 canvas is a \(Int(odd.width)) by \(Int(odd.height)) picture")
        }
    }

    /// A flat color is the same color in every file, and a still says which
    /// color space its numbers are in.
    @Test func aFlatColorIsTheSameInEveryFile() throws {
        final class Flat: Sketch {
            override var canvasSize: CanvasSize { .square(64) }
            override func draw() { background(Color(red: 200 / 255.0, green: 60 / 255.0, blue: 30 / 255.0)) }
        }
        try withFolder { folder in
            try OllinApp.export(Flat(), to: folder + "flat.png")
            let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: folder + "flat.png") as CFURL, nil))
            let png = Pixels(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
            #expect(abs(png.channel(0, 32, 32) - 200) <= 1 && abs(png.channel(1, 32, 32) - 60) <= 1 && abs(png.channel(2, 32, 32) - 30) <= 1)
            // The chunks of the file: a length, four letters, the data, a checksum.
            let bytes = [UInt8](try Data(contentsOf: URL(fileURLWithPath: folder + "flat.png")))
            var chunks: [String] = []
            var at = 8
            while at + 8 <= bytes.count {
                chunks.append(String(decoding: bytes[(at + 4)..<(at + 8)], as: UTF8.self))
                at += 12 + (Int(bytes[at]) << 24 | Int(bytes[at + 1]) << 16 | Int(bytes[at + 2]) << 8 | Int(bytes[at + 3]))
            }
            #expect(chunks.contains("sRGB") || chunks.contains("iCCP"), "the PNG's chunks are \(chunks)")

            try OllinApp.exportGIF(Flat(), to: folder + "flat.gif", frames: 2, fps: 25)
            let gif = try readGIF(folder + "flat.gif").frames[0]
            #expect(abs(gif.channel(0, 32, 32) - 200) <= 2 && abs(gif.channel(1, 32, 32) - 60) <= 2 && abs(gif.channel(2, 32, 32) - 30) <= 2)
        }
    }

    /// A sequence is numbered from the start it was given, one file a frame.
    @Test func aSequenceIsNumberedFromItsStart() throws {
        try withFolder { folder in
            try OllinApp.exportSequence(Numbered(), to: folder, frames: 3, fps: 10, startFrame: 7)
            let files = try FileManager.default.contentsOfDirectory(atPath: folder).filter { $0.hasSuffix(".png") }.sorted()
            #expect(files == ["frame-00007.png", "frame-00008.png", "frame-00009.png"])
            for (n, file) in files.enumerated() {
                let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: folder + file) as CFURL, nil))
                let gray = Pixels(try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))).gray(32, 32)
                #expect(abs(gray - (n + 1) * 20) <= 1, "\(file) holds gray \(gray)")
            }
        }
    }

    /// A value written to an EXR is the value read from it: linear light, the
    /// three channels in their places.
    @Test func aLinearValueSurvivesTheEXR() throws {
        final class Flat: Sketch {
            override var canvasSize: CanvasSize { .square(16) }
            override func setup() { noLoop() }
            override func draw() { background(Color(red: 0.8, green: 0.4, blue: 0.2)) }
        }
        try withFolder { folder in
            try OllinApp.exportEXR(Flat(), to: folder + "flat.exr")
            let source = try #require(CGImageSourceCreateWithURL(URL(fileURLWithPath: folder + "flat.exr") as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil), "ImageIO does not read the EXR")
            var floats = [Float](repeating: 0, count: 16 * 16 * 4)
            try floats.withUnsafeMutableBytes { raw in
                let context = try #require(CGContext(data: raw.baseAddress, width: 16, height: 16, bitsPerComponent: 32, bytesPerRow: 16 * 16,
                                                     space: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!,
                                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
                context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 16))
            }
            func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            let at = (8 * 16 + 8) * 4
            for (channel, value) in [0.8, 0.4, 0.2].enumerated() {
                #expect(abs(Double(floats[at + channel]) - linear(value)) < 0.004, "channel \(channel) reads \(floats[at + channel]), written \(linear(value))")
            }
        }
    }
}
