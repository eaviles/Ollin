import Testing
import Foundation
import CoreGraphics
import ImageIO
import OllinWebGate
@testable import Ollin

/// The asset door of the web page: a picture drawn with `drawImage` travels
/// once as its file or a PNG of its pixels, text through the glyph atlas
/// travels as its quads over the font's page read at the end of the
/// recording, and a gradient on an analytic shape travels as its row of the
/// page's strip. The recorder is checked on its own (what an item holds, that
/// a picture drawn every frame is one asset, that an edit makes a second, that
/// a file crosses as its own bytes), then the page against the Mac in the
/// shared browser gate.
@Suite @MainActor struct WebAssetTests {

    // MARK: Fixtures

    /// A picture painted in memory: a checkered ramp with a translucent corner.
    static func paint() -> Image {
        let picture = Image(width: 96, height: 64, color: .white)
        for y in 0 ..< 64 {
            for x in 0 ..< 96 {
                let checker = (x / 8 + y / 8) % 2 == 0
                picture[x, y] = Color(red: Double(x) / 95, green: Double(y) / 63, blue: checker ? 0.9 : 0.2, alpha: 1)
            }
        }
        for y in 0 ..< 16 { for x in 0 ..< 16 { picture[x, y] = Color(red: 1, green: 0, blue: 0, alpha: 0.5) } }
        return picture
    }

    /// The picture drawn whole, at half size (a smaller level), tinted, under
    /// multiply, covering a box of another shape, and turning with the clock.
    final class Pictured: Sketch {
        override var canvasSize: CanvasSize { .square(240) }
        let picture = WebAssetTests.paint()
        override func draw() {
            background(Color(hex: 0xF0EEE8))
            drawImage(picture, 10, 10, 96, 64)
            drawImage(picture, 120, 10, 48, 32)
            tint(Color(red: 0.5, green: 1, blue: 0.5, alpha: 0.8))
            drawImage(picture, 10, 90, 96, 64)
            noTint()
            blendMode(.multiply)
            drawImage(picture, 120, 60, 96, 64)
            blendMode(.normal)
            drawImage(picture, in: Rectangle(x: 10, y: 170, width: 60, height: 60), fit: .cover)
            withState {
                translate(150, 190)
                rotate(time * 0.5)
                drawImage(picture, -48, -32, 96, 64)
            }
        }
    }

    /// A sheet of four 16-pixel cells, each its own ramp, so a cell that read
    /// its neighbor would show that neighbor's colors along its border.
    static func sheet() -> Image {
        let sheet = Image(width: 32, height: 32, color: .white)
        for y in 0 ..< 32 {
            for x in 0 ..< 32 {
                let cell = (x / 16) + 2 * (y / 16), u = Double(x % 16) / 15, v = Double(y % 16) / 15
                sheet[x, y] = [Color(red: 1, green: u * 0.6, blue: v * 0.3, alpha: 1),
                               Color(red: u * 0.3, green: 0.9, blue: v * 0.5, alpha: 1),
                               Color(red: v * 0.4, green: u * 0.4, blue: 1, alpha: 1),
                               Color(red: 0.1, green: 0.1, blue: 0.1 + u * 0.3, alpha: 1)][cell]
            }
        }
        return sheet
    }

    /// The sheet's cells drawn one at a time, four times their size, and one
    /// turning: a page that read past a cell would put a band of its
    /// neighbor's color down every edge.
    final class Sprites: Sketch {
        override var canvasSize: CanvasSize { .square(240) }
        let sheet = WebAssetTests.sheet()
        override func draw() {
            background(Color(hex: 0xF0EEE8))
            for cell in 0 ..< 4 {
                let sx = Double(cell % 2) * 16, sy = Double(cell / 2) * 16
                drawImage(sheet, 10 + Double(cell) * 56, 10, 52, 52, sx, sy, 16, 16)
            }
            drawImage(sheet, in: Rectangle(x: 10, y: 70, width: 96, height: 96),
                      source: Rectangle(x: 16, y: 16, width: 16, height: 16))
            withState {
                translate(170, 170)
                rotate(time * 0.5)
                drawImage(sheet, -40, -40, 80, 80, 16, 0, 16, 16)
            }
        }
    }

    /// A small layer of four stripes drawn fifteen times its size under
    /// `.nearest`, then drawn again beside it under the linear default: the
    /// first copy's stripes meet at hard edges, the second's run into each
    /// other.
    final class EnlargedLayer: Sketch {
        override var canvasSize: CanvasSize { .size(240, 120) }
        /// The stripes as a picture, drawn into the layer a pixel to a pixel,
        /// so each of the layer's pixels is one color or the other.
        let stripes: Image = {
            let picture = Image(width: 8, height: 8)
            for y in 0 ..< 8 {
                for x in 0 ..< 8 { picture[x, y] = (x / 2) % 2 == 0 ? Color(hex: 0x1B2A49) : Color(hex: 0xF2B544) }
            }
            return picture
        }()
        override func draw() {
            background(Color(hex: 0xF0EEE8))
            let layer = makeRenderTarget(width: 8, height: 8)
            withTarget(layer) { drawImage(stripes, 0, 0) }
            imageSampling(.nearest)
            drawImage(layer.image, 0, 0, 120, 120)
            imageSampling(.linear)
            drawImage(layer.image, 120, 0, 120, 120)
        }
    }

    /// Two images with the same pixels, one of them edited on the third frame.
    final class Repainted: Sketch {
        override var canvasSize: CanvasSize { .square(120) }
        let a = Image(width: 8, height: 8, color: .red)
        let b = Image(width: 8, height: 8, color: .red)
        override func draw() {
            background(.white)
            if frameCount == 3 { a[0, 0] = .blue }
            drawImage(a, 0, 0, 60, 60)
            drawImage(b, 60, 0, 60, 60)
        }
    }

    /// A picture loaded from a file (`Loaded.url`, set before the sketch is made).
    final class Loaded: Sketch {
        static var url: URL?
        let picture: Image
        required init() { picture = try! Image(contentsOf: Loaded.url!); super.init() }
        override var canvasSize: CanvasSize { .square(160) }
        override func draw() {
            background(.white)
            drawImage(picture, 20, 30, 120, 80)
        }
    }

    /// Text through the glyph atlas at three sizes, one moving, one under a
    /// gradient, one turned.
    final class AtlasText: Sketch {
        override var canvasSize: CanvasSize { .square(240) }
        override func draw() {
            background(.white)
            textMode(.atlas)
            fill(.black)
            textSize(40)
            drawText("Atlas", 16, 60)
            textSize(18)
            fill(Color(hex: 0x2040A0))
            drawText("body text on the page", 16, 100 + sin(time) * 4)
            fill(Gradient.linear(from: Vector2(16, 0), to: Vector2(220, 0), [.red, .blue]))
            textSize(32)
            drawText("gradient", 16, 160)
            withState {
                translate(120, 200)
                rotate(0.3)
                fill(.black)
                textSize(24)
                drawText("turned", -50, 0)
            }
        }
    }

    /// Gradients on analytic shapes: a linear fill, a radial fill, a stroke
    /// along the path, a linear stroke, and a ramp that moves with the clock.
    final class Graded: Sketch {
        override var canvasSize: CanvasSize { .square(240) }
        override func draw() {
            background(.white)
            noStroke()
            fill(Gradient.linear(from: Vector2(10, 10), to: Vector2(110, 110), [.red, .blue]))
            drawRect(10, 10, 100, 100)
            fill(Gradient.radial(center: Vector2(170, 60), radius: 50, [.yellow, .black]))
            drawCircle(170, 60, 50)
            noFill()
            strokeWeight(10)
            stroke(Gradient.alongPath([.red, .green, .blue]))
            drawCircle(60, 170, 40)
            strokeWeight(6)
            stroke(Gradient.linear(from: Vector2(120, 130), to: Vector2(220, 230), [.black, .white]))
            drawRect(120, 130, 100, 100)
            noStroke()
            fill(Gradient.linear(from: Vector2(0, 0), to: Vector2(40, 0), [Color(hex: 0x208040), .white]))
            drawCircle(200 + sin(time) * 10, 200, 20)
        }
    }

    /// The conic paint and a radius per corner on the wire: a wheel as a disk's
    /// fill, a sweep from twelve as a ring's stroke, a conic on a tessellated
    /// square whose triangles cross the seam, a tab and a card with four
    /// different radii, and a per-corner leaf in a merged field.
    final class Swept: Sketch {
        override var canvasSize: CanvasSize { .square(240) }
        override func draw() {
            background(.white)
            noStroke()
            let wheel = Ramp((0...8).map { Color(hue: Double($0) / 8, saturation: 0.85, brightness: 0.95) })
            fill(Gradient.conic(center: Vector2(60, 60), wheel))
            drawCircle(60, 60, 48)
            noFill()
            strokeWeight(12)
            stroke(Gradient.conic(center: Vector2(180, 60), startAngle: -.pi / 2, wheel))
            drawCircle(180, 60, 40)
            noStroke()
            fill(Gradient.conic(center: Vector2(60, 180), startAngle: .pi, [Color(hex: 0xFFB36B), Color(hex: 0x2B3A67)]))
            drawPolygon([Vector2(14, 134), Vector2(106, 134), Vector2(106, 226), Vector2(14, 226)])
            fill(Color(hex: 0x2BB3A3))
            drawRect(126, 130, 100, 40, cornerRadii: .top(18))
            fill(Color(hex: 0xD03060))
            drawRect(126, 180, 100, 48, cornerRadii: CornerRadii(topLeft: 4, topRight: 12, bottomRight: 24, bottomLeft: 36))
            fill(Color(hex: 0x2B3A67))
            drawSDF(SDF.rect(width: 30, height: 40, cornerRadii: .bottom(14)).at(120, 100)
                .smoothUnion(SDF.circle(radius: 12).at(120, 78), k: 8))
        }
    }

    /// Atlas text and a picture inside a recording, replayed turning.
    final class Batched: Sketch {
        override var canvasSize: CanvasSize { .square(200) }
        let picture = WebAssetTests.paint()
        var batch: Batch?
        override func setup() {
            batch = makeBatch {
                textMode(.atlas)
                fill(.black)
                textSize(28)
                drawText("Ollin", -40, -10)
                drawImage(picture, -48, 0, 96, 64)
                noStroke()
                fill(Color(hex: 0xC03060))
                drawCircle(60, -40, 10)
            }
        }
        override func draw() {
            background(.white)
            guard let batch else { return }
            withState {
                translate(100, 100)
                rotate(Double(frameCount) * 0.15)
                drawBatch(batch)
            }
        }
    }

    /// The paper alone, for the sabotage.
    final class Paper: Sketch {
        override var canvasSize: CanvasSize { .square(240) }
        override func draw() { background(Color(hex: 0xF0EEE8)) }
    }

    /// Writes `image` to `path` as a PNG.
    static func dump(_ image: CGImage, to path: String) {
        guard let destination = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }

    /// Writes `image` to a temporary file as `type` (`public.png`,
    /// `public.jpeg`) and returns the URL.
    static func write(_ image: Image, as type: String, name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ollin-web-asset-\(UUID().uuidString)-\(name)")
        let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image.currentCGImage(), nil)
        #expect(CGImageDestinationFinalize(destination))
        return url
    }

    // MARK: The recorder

    /// A painted picture crosses as a PNG of its own bytes: every color as the
    /// picture holds it, down to the lowest coverage, and said to be opaque
    /// only when it is.
    @Test func aPaintedPictureCrossesWithItsColorsAtEveryCoverage() throws {
        var bytes: [UInt8] = []
        for coverage in [0, 1, 2, 3, 26, 128, 254, 255] {
            for value in stride(from: 0, through: 255, by: 17) {
                bytes += [UInt8(value), UInt8(255 - value), UInt8((value * 7) % 256), UInt8(coverage)]
            }
        }
        func crossed(_ picture: Image) throws -> [UInt8]? {
            let asset = try #require(WebAssetEncoder.picture(of: picture))
            #expect(asset.mime == "image/png" && !asset.isOpaque)
            let source = try #require(CGImageSourceCreateWithData(asset.data as CFData, nil))
            return Image.straightBytes(of: try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)))
        }
        // Handed over as bytes: every color as handed over, the ones under no
        // coverage included.
        #expect(try crossed(Image(width: 16, height: 8, straightRGBA: bytes)) == bytes)
        // Painted through the subscript: the same, with no color kept where
        // there is no coverage.
        let painted = Image(width: 16, height: 8)
        for i in 0 ..< 16 * 8 {
            painted[i % 16, i / 16] = Color(red: Double(bytes[i * 4]) / 255, green: Double(bytes[i * 4 + 1]) / 255,
                                            blue: Double(bytes[i * 4 + 2]) / 255, alpha: Double(bytes[i * 4 + 3]) / 255)
        }
        var cleared = bytes
        for i in 0 ..< 16 * 4 { cleared[i] = 0 }
        #expect(try crossed(painted) == cleared)

        let solid = try #require(WebAssetEncoder.picture(of: Image(width: 4, height: 4, color: .red)))
        #expect(solid.isOpaque)
    }

    /// A file that crosses as its own bytes is asked whether it is opaque
    /// without its pixels being kept: an exported photograph holds no buffer
    /// for having been exported.
    @Test func aFileCrossesWithoutItsPixelsBeingKept() throws {
        let photo = try Self.write(Image(width: 64, height: 48, color: .orange), as: "public.jpeg", name: "kept-jpeg")
        let veil = ollinTempURL("kept-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: photo); try? FileManager.default.removeItem(at: veil) }
        try TranslucentPictureTests.writePNG(red: 255, green: 255, blue: 255, alpha: 128, side: 8, to: veil)
        for (url, opaque) in [(photo, true), (veil, false)] {
            let picture = try Image(contentsOf: url)
            let asset = try #require(WebAssetEncoder.picture(of: picture))
            #expect(asset.isOpaque == opaque, "\(url.lastPathComponent)")
            #expect(asset.data == (try Data(contentsOf: url)))
            #expect(!picture.holdsPixelBuffer, "\(url.lastPathComponent): the export left a pixel buffer behind")
        }
    }

    @Test func aPictureCrossesOnceHoweverOftenItIsDrawn() throws {
        let sketch = Pictured()
        let recording = try OllinApp.recordWebFrames(of: sketch, frames: 4, fps: 30)
        // One asset, a PNG of the painted pixels.
        #expect(recording.pictures.count == 1)
        let picture = try #require(recording.pictures.first)
        #expect(picture.mime == "image/png" && picture.width == 96 && picture.height == 64)
        #expect(WebAssetEncoder.browserFormat(of: picture.data) == "image/png")
        // Six draws, each its own quad sampling picture 0, in call order.
        // Draws of the picture in a row are one item, so the six cross as three
        // runs: three quads, the multiply one under its blend, and two.
        let g = recording.frames[0].graph
        #expect(g.quadCount == 6 && g.instanceCount == 0 && g.vertexCount == 0)
        var quads: [Int] = [], counts: [Int] = [], blends: [Int] = []
        for item in g.canvas {
            guard case let .image(source, quad, count, blend, _, _) = item else { Issue.record("\(item)"); continue }
            #expect(source == .picture(0))
            quads.append(quad); counts.append(count); blends.append(blend)
        }
        #expect(quads == [0, 3, 4] && counts == [3, 1, 2])
        #expect(blends == [0, WebBlend.index(of: .multiply), 0])
        // A quad on the wire is the drawer's six vertices, position, uv, and tint.
        let v = sketch.drawer.imageVertices[0]
        let onWire = Array(recording.frames[3].vector[g.quadOffset ..< g.quadOffset + 8])
        #expect(onWire == [v.position.x, v.position.y, v.uv.x, v.uv.y, v.tint.x, v.tint.y, v.tint.z, v.tint.w])
        // The tinted quad carries its tint; the turning one moves the frames.
        #expect(recording.frames[0].vector[g.quadOffset + 2 * WebQuad.floats + 4] == 0.5)
        #expect(recording.frames[0].vector != recording.frames[3].vector)
        #expect(recording.frames[0].graph == recording.frames[3].graph)
        #expect(WebTrack(recording).stable)
    }

    @Test func aSourceRectangleCrossesAsTheBoundsOfItsPart() throws {
        // Every cell carries the part of the texture it may read, in texture
        // coordinates; a whole picture's item keeps its five fields. The six
        // draws are one run on the Mac, and the page binds a part per draw, so
        // they cross as an item for each stretch of quads that read one part:
        // the fourth cell and the larger draw of it after are one item of two.
        let recording = try OllinApp.recordWebFrames(of: Sprites(), frames: 1, fps: 30)
        var bounds: [SIMD4<Float>] = [], counts: [Int] = [], quads: [Int] = []
        for item in recording.frames[0].graph.canvas {
            guard case let .image(source, quad, count, _, held, _) = item else { continue }
            #expect(source == .picture(0))
            if let held { bounds.append(held); counts.append(count); quads.append(quad) }
        }
        #expect(counts == [1, 1, 1, 2, 1] && quads == [0, 1, 2, 3, 5])
        try #require(bounds.count == 5)
        #expect(bounds.first == SIMD4(0, 0, 0.5, 0.5))
        #expect(bounds[3] == SIMD4(0.5, 0.5, 1, 1))
        #expect(bounds[4] == SIMD4(0.5, 0, 1, 0.5))
        let pictured = try OllinApp.recordWebFrames(of: Pictured(), frames: 1, fps: 30)
        for item in pictured.frames[0].graph.canvas {
            guard case let .image(_, _, _, _, held, nearest) = item else { continue }
            #expect(held == nil, "a whole picture, a smaller one and a cover crop read the whole texture")
            #expect(!nearest)
        }
    }

    /// A picture drawn under `imageSampling(.nearest)` crosses with the flag:
    /// its row on the page carries the whole picture's box and a 1 after it,
    /// where a plain draw keeps the five fields it always had.
    final class Crisp: Sketch {
        let cells = try! Image(width: 2, height: 2, premultipliedRGBA: [0, 0, 0, 255, 255, 255, 255, 255, 255, 0, 0, 255, 0, 0, 255, 255])
        override var canvasSize: CanvasSize { .size(64, 64) }
        override func draw() {
            background(.white)
            drawImage(cells, 0, 0, 16, 16)
            withState {
                imageSampling(.nearest)
                drawImage(cells, 32, 32, 16, 16)
            }
            drawImage(cells, 0, 32, 16, 16)
        }
    }

    @Test func aNearestSampledPictureCrossesWithItsFlag() throws {
        let recording = try OllinApp.recordWebFrames(of: Crisp(), frames: 1, fps: 30)
        let items = recording.frames[0].graph.canvas.compactMap { item -> Bool? in
            if case let .image(_, _, _, _, _, nearest) = item { return nearest }
            return nil
        }
        #expect(items == [false, true, false])
        let rows = (recording.frames[0].graph.meta["canvas"] as? [[Any]]) ?? []
        let pictures = rows.filter { ($0.first as? String) == "m" }
        #expect(pictures.map(\.count) == [5, 10, 5], "\(pictures)")
        #expect((pictures[1].last as? Int) == 1)
    }

    @Test func anEditedPictureIsASecondAssetAndEqualPixelsAreOne() throws {
        let recording = try OllinApp.recordWebFrames(of: Repainted(), frames: 5, fps: 30)
        // Two images with the same pixels are one asset; the edit on the third
        // frame makes a second, and the graph changes with it.
        #expect(recording.pictures.count == 2)
        func sources(_ k: Int) -> [WebImageSource] {
            recording.frames[k].graph.canvas.compactMap { if case let .image(s, _, _, _, _, _) = $0 { return s } else { return nil } }
        }
        #expect(sources(0) == [.picture(0), .picture(0)])
        #expect(sources(1) == [.picture(0), .picture(0)])
        #expect(sources(2) == [.picture(1), .picture(0)])
        #expect(sources(4) == [.picture(1), .picture(0)])
        #expect(recording.frames[0].graph != recording.frames[2].graph)
        #expect(!WebTrack(recording).stable)
    }

    @Test func aLoadedFileTravelsAsItsOwnBytes() throws {
        let painted = Self.paint()
        for (type, mime) in [("public.png", "image/png"), ("public.jpeg", "image/jpeg")] {
            let url = try Self.write(painted, as: type, name: mime.replacingOccurrences(of: "/", with: "."))
            defer { try? FileManager.default.removeItem(at: url) }
            Loaded.url = url
            let recording = try OllinApp.recordWebFrames(of: Loaded(), frames: 2, fps: 30)
            let picture = try #require(recording.pictures.first)
            #expect(picture.mime == mime)
            #expect(picture.data == (try Data(contentsOf: url)))
            #expect(picture.width == 96 && picture.height == 64)
        }
        // A file in a format a browser does not open crosses as a PNG of its pixels.
        let tiff = try Self.write(painted, as: "public.tiff", name: "tiff")
        defer { try? FileManager.default.removeItem(at: tiff) }
        Loaded.url = tiff
        let recording = try OllinApp.recordWebFrames(of: Loaded(), frames: 1, fps: 30)
        #expect(recording.pictures.first?.mime == "image/png")
        #expect(WebAssetEncoder.browserFormat(of: try Data(contentsOf: tiff)) == nil)
    }

    /// A photograph that says it is to be turned, or whose colors are not
    /// sRGB's, is read one way by the Mac and another by each browser, so it
    /// does not cross as its file: a JPEG crosses as a JPEG of its upright sRGB
    /// pixels and a PNG as a PNG of them.
    @Test func aFileABrowserReadsOtherwiseCrossesAsThePixelsTheMacDraws() throws {
        for (file, mime) in [(try Self.photograph(turned: true, in: CGColorSpace.sRGB, as: "public.jpeg"), "image/jpeg"),
                             (try Self.photograph(turned: false, in: CGColorSpace.displayP3, as: "public.jpeg"), "image/jpeg"),
                             (try Self.photograph(turned: true, in: CGColorSpace.displayP3, as: "public.png"), "image/png")] {
            defer { try? FileManager.default.removeItem(at: file) }
            Loaded.url = file
            let recording = try OllinApp.recordWebFrames(of: Loaded(), frames: 1, fps: 30)
            let picture = try #require(recording.pictures.first)
            #expect(picture.mime == mime && picture.width == 96 && picture.height == 64)
            #expect(picture.data != (try Data(contentsOf: file)))
            // Read with no regard for a tag or a profile, as the page does, it
            // is the picture the Mac draws.
            let source = try #require(CGImageSourceCreateWithData(picture.data as CFData, nil))
            let crossed = Image(cgImage: try #require(CGImageSourceCreateImageAtIndex(source, 0, nil)?
                .copy(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)))
            let drawn = try Image(contentsOf: file)
            #expect(crossed.width == 96 && crossed.height == 64)
            for (x, y) in [(12, 16), (36, 16), (60, 16), (84, 16), (12, 48), (36, 48), (60, 48), (84, 48)] {
                let a = crossed[x, y], b = drawn[x, y]
                #expect(abs(a.red - b.red) < 0.02 && abs(a.green - b.green) < 0.02 && abs(a.blue - b.blue) < 0.02, "\(mime) at \(x), \(y)")
            }
        }
    }

    /// A picture of eight flat blocks seen 96 by 64, stored on its side with the
    /// tag that says so when `turned`, in `space`.
    static func photograph(turned: Bool, in space: CFString, as type: String) throws -> URL {
        let w = turned ? 64 : 96, h = turned ? 96 : 64
        let bytes: [UInt8] = PictureFile.pixels(w * h) { i in
            let column = i % w, row = i / w
            // Orientation 6: the first stored row is seen on the right, the
            // first stored column at the top.
            let x = turned ? 95 - row : column, y = turned ? column : row
            let block = x / 24 + 4 * (y / 32)
            return [UInt8(40 + block * 25), UInt8(220 - block * 20), UInt8(block % 2 == 0 ? 60 : 180), 255]
        }
        let image = try PictureFile.image(bytes, width: w, height: h, layout: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                                          space: try #require(CGColorSpace(name: space)))
        let url = ollinTempURL("photograph-\(UUID().uuidString)-\(type)")
        try PictureFile.data(image, as: type, orientation: turned ? 6 : 1).write(to: url)
        return url
    }

    @Test func atlasTextCrossesAsGlyphQuadsOverThePage() throws {
        let sketch = AtlasText()
        let recording = try OllinApp.recordWebFrames(of: sketch, frames: 3, fps: 30)
        // One atlas, a gray PNG of the rows the glyphs were packed into, at the
        // top of a page-sized texture.
        #expect(recording.atlases.count == 1)
        let atlas = try #require(recording.atlases.first)
        #expect(atlas.size == GlyphAtlas.webPageSize)
        #expect(atlas.rows > 0 && atlas.rows <= atlas.size)
        #expect(WebAssetEncoder.browserFormat(of: atlas.png) == "image/png")
        let source = try #require(CGImageSourceCreateWithData(atlas.png as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(decoded.width == atlas.size && decoded.height == atlas.rows)
        #expect(decoded.bitsPerPixel == 8)
        // Four drawText calls with one atlas and nothing drawn between them cross
        // as one run of glyph quads, sampling atlas 0, one quad per character that
        // is not a space; the quads together are the drawer's glyph vertices.
        let g = recording.frames[2].graph
        var counts: [Int] = []
        for item in g.canvas {
            guard case let .glyphs(atlasIndex, _, count, blend) = item else { Issue.record("\(item)"); continue }
            #expect(atlasIndex == 0 && blend == 0)
            counts.append(count)
        }
        #expect(counts.count == 1)
        #expect(counts.reduce(0, +) == sketch.drawer.glyphVertices.count / WebQuad.vertices)
        let characters = 5 + 17 + 8 + 6   // "Atlas", "body text on the page", "gradient", "turned"
        #expect(counts.first == characters)
        #expect(g.quadCount == counts.reduce(0, +))
        // Every glyph's uv lies inside the rows the page carries.
        let uvMaxV = stride(from: g.quadOffset, to: g.vertexOffset, by: 8).map { recording.frames[2].vector[$0 + 3] }.max() ?? 0
        #expect(uvMaxV <= Float(atlas.rows) / Float(atlas.size) + 1e-6, "\(uvMaxV) against \(atlas.rows) rows")
        // The moving line moves the frames; the cast is stable.
        #expect(recording.frames[0].vector != recording.frames[2].vector)
        #expect(WebTrack(recording).stable)
    }

    /// A font that fills its atlas page during the recording crosses as more
    /// than one page, each its own asset, and every glyph run names a page the
    /// recording carries. A full page is never cleared, so the runs recorded
    /// before it filled still address the glyphs they were drawn with.
    @Test func aFontThatFillsItsPageCrossesAsSeveralPages() throws {
        let recording = try OllinApp.recordWebFrames(of: FillingPage(), frames: 2, fps: 30)
        #expect(recording.atlases.count >= 2)
        let named = Set(recording.frames.flatMap { frame in
            frame.graph.canvas.compactMap { item -> Int? in
                if case let .glyphs(atlas, _, _, _) = item { return atlas }
                return nil
            }
        })
        #expect(named == Set(0 ..< recording.atlases.count))
        #expect(recording.atlases.allSatisfy { $0.rows > 0 && $0.size == GlyphAtlas.webPageSize })
    }

    /// More ideographs than one atlas page holds, in a font of its own.
    final class FillingPage: Sketch {
        let font = OutlineFont(name: "Helvetica Neue")!
        override var canvasSize: CanvasSize { .square(120) }
        override func draw() {
            background(.white)
            fill(.black)
            textFont(font)
            textMode(.atlas)
            textSize(10)
            drawText(String(String.UnicodeScalarView((0 ..< 700).compactMap { UnicodeScalar(0x4E00 + $0) })), 4, 20)
        }
    }

    @Test func aGradientOnAShapeCrossesWithItsRow() throws {
        let recording = try OllinApp.recordWebFrames(of: Graded(), frames: 3, fps: 30)
        // Five ramps, each baked once into the recording's strip.
        #expect(recording.gradientRows.count == 5)
        #expect(recording.gradientRows.allSatisfy { $0.count == BakedGradient.width * 4 })
        let frame = recording.frames[0]
        #expect(frame.graph.instanceCount == 5)
        let n = WebInstance.floats
        func instance(_ i: Int) -> [Float] { Array(frame.vector[i * n ..< (i + 1) * n]) }
        // The rect's fill is linear (kind 1) on row 0; the circle's radial
        // (kind 2) on row 1; the ring's stroke along the path (kind 3) on row
        // 2; the second rect's stroke linear on row 3; the moving disc on row 4.
        func fillKind(_ i: Int) -> Int { (Int(instance(i)[WebInstance.shapeColumn]) >> 10) & 7 }
        func strokeKind(_ i: Int) -> Int { (Int(instance(i)[WebInstance.shapeColumn]) >> 13) & 7 }
        #expect(fillKind(0) == 1 && instance(0)[28] == 0)
        #expect(fillKind(1) == 2 && instance(1)[28] == 1)
        #expect(strokeKind(2) == 3 && instance(2)[29] == 2)
        #expect(strokeKind(3) == 1 && instance(3)[29] == 3)
        #expect(fillKind(4) == 1 && instance(4)[28] == 4)
        // A row a frame did not bake reads 0 on the wire.
        #expect(instance(0)[29] == 0 && instance(2)[28] == 0)
        // The rows are the same table on every frame, whatever order the frame
        // baked them in.
        for f in recording.frames { #expect(Array(f.vector[28 ..< 30]) == [0, 0]) }
        #expect(WebTrack(recording).stable)
    }

    @Test func aConicAndARadiusPerCornerCrossOnTheWire() throws {
        let recording = try OllinApp.recordWebFrames(of: Swept(), frames: 2, fps: 30)
        let frame = recording.frames[0]
        // The disk, the ring, the tab, and the card; the square is triangles
        // and the merged field a group.
        #expect(frame.graph.instanceCount == 4)
        let n = WebInstance.floats
        func instance(_ i: Int) -> [Float] { Array(frame.vector[i * n ..< (i + 1) * n]) }
        func fillKind(_ i: Int) -> Int { (Int(instance(i)[WebInstance.shapeColumn]) >> 10) & 7 }
        func strokeKind(_ i: Int) -> Int { (Int(instance(i)[WebInstance.shapeColumn]) >> 13) & 7 }
        // The disk's fill and the ring's stroke are conic (kind 4) on the
        // wheel's one row; the stroke's slot carries its start at twelve.
        #expect(fillKind(0) == 4 && instance(0)[28] == 0)
        #expect(strokeKind(1) == 4 && instance(1)[29] == 0)
        #expect(abs(instance(1)[16] - Float(-Double.pi / 2)) < 1e-6)
        // The tab and the card carry their radii in the two parameter pairs
        // (top-left, top-right, bottom-right, bottom-left) and nothing in extra.
        #expect(Array(instance(2)[18 ..< 22]) == [18, 18, 0, 0] && instance(2)[25] == 0)
        #expect(Array(instance(3)[18 ..< 22]) == [4, 12, 24, 36] && instance(3)[25] == 0)
        #expect(WebTrack(recording).stable)
    }

    @Test func aRecordingOfTextAndAPictureReplaysUnderItsTransform() throws {
        let sketch = Batched()
        let recording = try OllinApp.recordWebFrames(of: sketch, frames: 2, fps: 30)
        let batch = try #require(sketch.batch)
        let frame = recording.frames[1]
        let g = frame.graph
        // The runs in the recording's order: the glyphs, the picture, the circle.
        var order: [String] = []
        for item in g.canvas {
            switch item {
            case .glyphs: order.append("glyphs")
            case .image(.picture(0), _, 1, _, _, _): order.append("picture")
            case .shapes: order.append("shape")
            default: order.append("?")
            }
        }
        #expect(order == ["glyphs", "picture", "shape"])
        #expect(g.quadCount == batch.glyphVertices.count / 6 + 1)
        #expect(recording.pictures.count == 1 && recording.atlases.count == 1)
        // A recorded glyph vertex lands where the draw-time transform puts it.
        let angle = Float(2 * 0.15)
        let v = batch.glyphVertices[0].position
        let expected = SIMD2<Float>(100 + v.x * cos(angle) - v.y * sin(angle), 100 + v.x * sin(angle) + v.y * cos(angle))
        let qo = g.quadOffset
        #expect(abs(frame.vector[qo] - expected.x) < 1e-3 && abs(frame.vector[qo + 1] - expected.y) < 1e-3,
                "\(frame.vector[qo]), \(frame.vector[qo + 1]) against \(expected)")
    }

    @Test func thePageCarriesTheAssetsAndTheStrip() throws {
        let recording = try OllinApp.recordWebFrames(of: Graded(), frames: 2, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        #expect(page.contains("var STRIP = [5, \(BakedGradient.width), \""))
        #expect(page.contains("var PICTURES = []"))
        #expect(page.contains("var ATLASES = []"))
        #expect(page.contains("uniform sampler2D gradients;"))
        #expect(page.contains("layout(location = 9) in vec2 aRows;"))
        let pictured = try OllinApp.recordWebFrames(of: Pictured(), frames: 1, fps: 30)
        let picturePage = try OllinApp.webPage(of: pictured, form: .inline)
        #expect(picturePage.contains("var PICTURES = [[\"image/png\", \""))
        #expect(picturePage.contains("img.src = 'data:' + mime"))
        let written = try OllinApp.recordWebFrames(of: AtlasText(), frames: 1, fps: 30)
        let textPage = try OllinApp.webPage(of: written, form: .inline)
        #expect(textPage.contains("var ATLASES = [[\""))
        #expect(textPage.contains(", \(GlyphAtlas.webPageSize), \(written.atlases[0].rows)]]"))
        let shaders = try WebShaders.make()
        #expect(shaders.glyphFragment.contains("float perceptualCoverage(float c)"))
        #expect(shaders.glyphFragment.contains("float aa = fwidth(d);"))
        #expect(shaders.sdfFragment.contains("vec4 resolvePaint(vec4 slot, uint kind, float row, vec2 p, float pathT)"))
    }

    // MARK: The browser

    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func thePageDrawsThePicturesTextAndGradientsTheMacDrew() async throws {
        let png = try Self.write(Self.paint(), as: "public.png", name: "png")
        let jpeg = try Self.write(Self.paint(), as: "public.jpeg", name: "jpeg")
        let turned = try Self.photograph(turned: true, in: CGColorSpace.sRGB, as: "public.jpeg")
        let wide = try Self.photograph(turned: true, in: CGColorSpace.displayP3, as: "public.png")
        defer { for file in [png, jpeg, turned, wide] { try? FileManager.default.removeItem(at: file) } }
        let cases: [(name: String, make: () -> Sketch, frames: Int, probe: Int)] = [
            ("Pictured (a painted picture whole, small, tinted, multiplied, covering, turning)", { Pictured() }, 6, 0),
            ("Pictured, turning", { Pictured() }, 6, 4),
            ("Repainted (an edited picture, two assets)", { Repainted() }, 5, 3),
            ("Loaded (a PNG file as its own bytes)", { Loaded.url = png; return Loaded() }, 1, 0),
            ("Loaded (a JPEG file as its own bytes)", { Loaded.url = jpeg; return Loaded() }, 1, 0),
            ("Loaded (a JPEG photograph stored on its side)", { Loaded.url = turned; return Loaded() }, 1, 0),
            ("Loaded (a Display P3 file stored on its side)", { Loaded.url = wide; return Loaded() }, 1, 0),
            ("AtlasText (three sizes, a gradient fill, a turned line)", { AtlasText() }, 6, 0),
            ("AtlasText, moving", { AtlasText() }, 6, 4),
            ("Graded (linear, radial, along the path, a gradient stroke, a moving ramp)", { Graded() }, 6, 3),
            ("Swept (a conic disk and ring, a conic on a split fan, a tab, four radii, a per-corner leaf)", { Swept() }, 1, 0),
            ("Batched (text and a picture in a recording, turning)", { Batched() }, 4, 2),
            ("Sprites (cells of a sheet four times their size, one turning)", { Sprites() }, 4, 2),
        ]
        let pages = try cases.map { c in
            let recording = try OllinApp.recordWebFrames(of: c.make(), frames: c.frames, fps: 30)
            return WebExportTests.PageProbe(page: try OllinApp.webPage(of: recording, form: .inline), frame: c.probe)
        }
        let playedPages = try await WebExportTests.pagePixels(pages)
        for (k, c) in cases.enumerated() {
            let played = playedPages[k]
            let reference = try OllinApp.image(of: c.make(), frame: c.probe, fps: 30)
            if let dump = ProcessInfo.processInfo.environment["OLLIN_WEB_DUMP"] {
                // The two pictures on disk, for a look at a difference.
                Self.dump(played, to: "\(dump)/case\(k)-page.png")
                Self.dump(reference, to: "\(dump)/case\(k)-mac.png")
                try pages[k].page.write(toFile: "\(dump)/case\(k).html", atomically: true, encoding: .utf8)
            }
            let difference = try WebExportTests.meanDifference(played, reference)
            let far = WebTriangleTests.farFraction(played, reference)
            print("web page against the Mac: \(c.name) frame \(c.probe), mean difference \(String(format: "%.3f", difference)), \(String(format: "%.3f", far * 100))% of the pixels past 32 levels")
            #expect(difference < Snapshot.tolerance, "\(c.name) frame \(c.probe): mean difference \(difference)")
            // A JPEG is decoded by the browser, and two decoders disagree by a
            // few levels along a sharp chroma edge (the checker's cells), which
            // the far count reads and the mean does not; the file crosses as it
            // is, since a photo re-encoded as PNG would weigh several times more.
            if !c.name.contains("JPEG") {
                #expect(far < WebTriangleTests.farTolerance, "\(c.name) frame \(c.probe): \(far * 100)% of the pixels past 32 levels")
            }
        }
    }

    /// A one-pixel checker of an odd size, three ways (bytes a sketch owns, the
    /// same at half coverage, and a file), each drawn at about a quarter: the
    /// draw reads the picture's second and third levels, which come from sides
    /// of 255, 127, and 63, odd every time.
    final class Shrunk: Sketch {
        static var url: URL?
        static let side = 255
        let painted = WebAssetTests.checker(alpha: 255)
        let veiled = WebAssetTests.checker(alpha: 128)
        let loaded: Image
        required init() { loaded = try! Image(contentsOf: Shrunk.url!); super.init() }
        override var canvasSize: CanvasSize { .size(240, 80) }
        override func draw() {
            background(.black)
            drawImage(painted, 8, 8, 64, 64)
            drawImage(veiled, 88, 8, 64, 64)
            drawImage(loaded, 168, 8, 64, 64)
        }
    }

    static func checkerBytes(alpha: UInt8) -> [UInt8] {
        let side = Shrunk.side
        var bytes = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0 ..< side {
            for x in 0 ..< side {
                let i = (y * side + x) * 4
                if (x + y) % 2 == 1 { bytes[i] = 0; bytes[i + 1] = 0; bytes[i + 2] = 0 }
                bytes[i + 3] = alpha
            }
        }
        return bytes
    }

    static func checker(alpha: UInt8) -> Image {
        try! Image(width: Shrunk.side, height: Shrunk.side, straightRGBA: checkerBytes(alpha: alpha))
    }

    /// The page's pass for a smaller level is the Mac's, written again: the
    /// same weights, the mean kept apart from what is stored, and the stored
    /// color held to its stored coverage. The page's own pixels cannot show
    /// the last (it is a code or two at a coverage of nothing), so it is read
    /// in the source, as the other fragments written twice are.
    @Test func thePagesLevelPassIsTheMacsWrittenAgain() throws {
        let fragment = WebShaders.levelFragment
        #expect(fragment.contains("weight = vec3(float(half_size - at), float(half_size), float(at + 1)) / float(size);"))
        #expect(fragment.contains("float coverage = floor(clamp(mean.a, 0.0, 1.0) * 255.0 + 0.5) / 255.0;"))
        #expect(fragment.contains("stored = vec4(min(mean.rgb, vec3(coverage)), coverage);"))
        #expect(fragment.contains("kept = mean;"))
        // The Mac's own fragment says the same of what it stores.
        #expect(PictureLevels.source.contains("out.stored = float4(min(mean.rgb, float3(coverage)), coverage);"))
        #expect(PictureLevels.source.contains("taps.weight = float3(float(half_size - at), float(half_size), float(at + 1)) / float(size);"))
        let recording = try OllinApp.recordWebFrames(of: Pictured(), frames: 1, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        // And the page carries that fragment, not another.
        #expect(page.contains("stored = vec4(min(mean.rgb, vec3(coverage)), coverage);"))
        // A picture's texture is made whole, so a level can be drawn into from
        // the one above, and the browser's own level maker is only what a
        // refused pass falls back on.
        #expect(page.contains("gl.texStorage2D(gl.TEXTURE_2D, levelCount(w, h), gl.SRGB8_ALPHA8, w, h);"))
        #expect(page.contains("fillLevels(whole, w, h);"))
        #expect(page.contains("if (!made) gl.generateMipmap(gl.TEXTURE_2D);"))
    }

    /// The page makes a picture's smaller levels as the Mac does, each texel
    /// the mean of the area it covers: a checker of an odd size drawn small is
    /// the flat gray a checker is, on the page itself and next to the Mac's
    /// frame. The browser's own level maker reads two texels a side at every
    /// size, and left the same patches banded.
    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func thePageMakesAPicturesSmallerLevelsAsTheMacDoes() async throws {
        let file = ollinTempURL("shrunk-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try TranslucentPictureTests.writePNG(straight: Self.checkerBytes(alpha: 255), width: Shrunk.side,
                                             height: Shrunk.side, to: file)
        Shrunk.url = file
        let recording = try OllinApp.recordWebFrames(of: Shrunk(), frames: 1, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        let played = try await WebExportTests.pagePixels(page, frame: 0)
        let reference = try OllinApp.image(of: Shrunk(), frame: 0, fps: 30)
        if let dump = ProcessInfo.processInfo.environment["OLLIN_WEB_DUMP"] {
            Self.dump(played, to: "\(dump)/shrunk-page.png")
            Self.dump(reference, to: "\(dump)/shrunk-mac.png")
        }
        let web = Pixels(played), mac = Pixels(reference)
        // Half the light of white, and half of that again at half coverage.
        let wants = [(x: 8, tone: 188.0, name: "bytes"), (x: 88, tone: 137.0, name: "bytes at half coverage"),
                     (x: 168, tone: 188.0, name: "a file")]
        for want in wants {
            for (frame, place) in [(web, "the page"), (mac, "the Mac")] {
                var low = 255, high = 0, sum = 0, count = 0
                for y in stride(from: 16, to: 64, by: 2) {
                    for x in stride(from: want.x + 8, to: want.x + 56, by: 2) {
                        let v = frame.channel(1, x, y)
                        low = min(low, v); high = max(high, v); sum += v; count += 1
                    }
                }
                let mean = Double(sum) / Double(count)
                #expect(abs(mean - want.tone) < 3, "\(place), \(want.name): \(mean) where the checker is \(want.tone)")
                #expect(high - low <= 6, "\(place), \(want.name): it runs \(low) to \(high)")
            }
        }
        #expect(try WebExportTests.meanDifference(played, reference) < Snapshot.tolerance)
    }

    /// Translucent pictures over white, black, and gray, each made a different
    /// way: filled at creation, a soft disc handed over as bytes, a
    /// straight-alpha PNG that crosses as its own file, and a map of numbers
    /// the way a tracker publishes one (one half throughout).
    final class Veiled: Sketch {
        static var url: URL?
        let half = Image(width: 40, height: 40, color: Color(red: 1, green: 1, blue: 1, alpha: 0.5))
        let soft = WebAssetTests.softDisc()
        let numbers = SegmentationImages.matteImage(fromGray: [UInt8](repeating: 128, count: 20 * 20), width: 20, height: 20)!
        let loaded: Image
        required init() { loaded = try! Image(contentsOf: Veiled.url!); super.init() }
        override var canvasSize: CanvasSize { .size(240, 180) }
        override func draw() {
            background(.white)
            noStroke()
            fill(.black)
            drawRect(0, 60, 240, 60)
            fill(Color(red: 0.5, green: 0.5, blue: 0.5))
            drawRect(0, 120, 240, 60)
            for row in 0 ..< 3 {
                let y = Double(row) * 60 + 10
                drawImage(half, 20, y)
                drawImage(numbers, 70, y + 10)
                drawImage(soft, 100, y)
                drawImage(loaded, 180, y)
            }
        }
    }

    /// A white disc of 40 pixels whose coverage falls off over its outer half.
    static func softDisc() -> Image {
        var bytes = [UInt8](repeating: 255, count: 40 * 40 * 4)
        for y in 0 ..< 40 {
            for x in 0 ..< 40 {
                let d = (pow(Double(x) - 19.5, 2) + pow(Double(y) - 19.5, 2)).squareRoot()
                bytes[(y * 40 + x) * 4 + 3] = UInt8((min(max((19 - d) / 9, 0), 1) * 255).rounded())
            }
        }
        return try! Image(width: 40, height: 40, straightRGBA: bytes)
    }

    /// The page holds a translucent picture's light as the Mac does: white at
    /// half coverage over black is the middle of the light, 188, on the page
    /// itself and not only next to the Mac's frame. Multiplied on upload, as
    /// the page once did it, the same patch read 128.
    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func thePageShowsATranslucentPictureAsTheMacDoes() async throws {
        let file = ollinTempURL("veiled-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        try TranslucentPictureTests.writePNG(red: 255, green: 128, blue: 0, alpha: 64, side: 40, to: file)
        Veiled.url = file
        let recording = try OllinApp.recordWebFrames(of: Veiled(), frames: 1, fps: 30)
        // Three pictures cross to be weighed, the file as its own bytes, and
        // the map to be multiplied on upload.
        #expect(recording.pictures.count == 4)
        #expect(recording.pictures.filter { $0.upload == .weighed }.count == 3)
        #expect(recording.pictures.filter { $0.upload == .multiplied }.count == 1)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        let played = try await WebExportTests.pagePixels(page, frame: 0)
        let reference = try OllinApp.image(of: Veiled(), frame: 0, fps: 30)
        if let dump = ProcessInfo.processInfo.environment["OLLIN_WEB_DUMP"] {
            Self.dump(played, to: "\(dump)/veiled-page.png")
            Self.dump(reference, to: "\(dump)/veiled-mac.png")
        }
        let difference = try WebExportTests.meanDifference(played, reference)
        let far = WebTriangleTests.farFraction(played, reference)
        #expect(difference < Snapshot.tolerance, "mean difference \(difference)")
        #expect(far < WebTriangleTests.farTolerance, "\(far * 100)% of the pixels past 32 levels")

        // The page's own numbers, against the equations.
        let web = Pixels(played), mac = Pixels(reference)
        func mean(_ frame: Pixels, x0: Int, y0: Int, channel: Int) -> Double {
            var sum = 0
            for y in y0 ..< y0 + 20 { for x in x0 ..< x0 + 20 { sum += frame.channel(channel, x, y) } }
            return Double(sum) / 400
        }
        let grounds = [1.0, 0.0, 0.5]
        for (row, ground) in grounds.enumerated() {
            let y = row * 60 + 20
            // White at half coverage.
            let white = TranslucentPictureTests.reference(1, coverage: 128.0 / 255, over: ground, .normal)
            #expect(abs(mean(web, x0: 30, y0: y, channel: 0) - white) <= 1.5,
                    "the page, white at half over \(ground): \(mean(web, x0: 30, y0: y, channel: 0)) against \(white)")
            #expect(abs(mean(mac, x0: 30, y0: y, channel: 0) - white) <= 1.5)
            // The file: orange at a quarter coverage, red, green, blue.
            for (channel, value) in [1.0, 128.0 / 255, 0].enumerated() {
                let want = TranslucentPictureTests.reference(value, coverage: 64.0 / 255, over: ground, .normal)
                let got = mean(web, x0: 190, y0: y, channel: channel)
                #expect(abs(got - want) <= 1.5, "the page, the file over \(ground), channel \(channel): \(got) against \(want)")
            }
        }
        // The map of numbers draws as its number over black on both: one half
        // is the middle gray, where a picture of white at half coverage is 188.
        #expect(abs(mean(web, x0: 70, y0: 80, channel: 0) - 128) <= 2,
                "the page draws one half as \(mean(web, x0: 70, y0: 80, channel: 0))")
        #expect(abs(mean(mac, x0: 70, y0: 80, channel: 0) - 128) <= 2,
                "the Mac draws one half as \(mean(mac, x0: 70, y0: 80, channel: 0))")
        // The soft disc over white leaves no ring, on the page as on the Mac,
        // in any channel; and over black it is there (white in the middle).
        var darkest = 255
        for y in 10 ..< 50 {
            for x in 100 ..< 140 {
                for c in 0 ..< 3 { darkest = min(darkest, web.channel(c, x, y)) }
            }
        }
        #expect(darkest >= 252, "the page's soft white edge over white reads down to \(darkest)")
        #expect(web.gray(120, 90) >= 252, "the page's disc over black reads \(web.gray(120, 90)) at its middle")
    }

    /// A layer's picture enlarged under `.nearest` keeps its hard pixels on the
    /// page, and the same layer drawn again under the default is smooth again:
    /// the page sets a layer's filter for the one draw and puts it back.
    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func thePageKeepsALayersHardPixelsUnderNearestSampling() async throws {
        let recording = try OllinApp.recordWebFrames(of: EnlargedLayer(), frames: 1, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        let played = try await WebExportTests.pagePixels(page, frame: 0)
        let reference = try OllinApp.image(of: EnlargedLayer(), frame: 0, fps: 30)
        if let dump = ProcessInfo.processInfo.environment["OLLIN_WEB_DUMP"] {
            Self.dump(played, to: "\(dump)/layer-nearest-page.png")
            Self.dump(reference, to: "\(dump)/layer-nearest-mac.png")
        }
        let difference = try WebExportTests.meanDifference(played, reference)
        let far = WebTriangleTests.farFraction(played, reference)
        #expect(difference < Snapshot.tolerance, "mean difference \(difference)")
        #expect(far < WebTriangleTests.farTolerance, "\(far * 100)% of the pixels past 32 levels")
        // The Mac's own picture has the two looks, or the comparison proves
        // nothing. The stripes' red is 27 and 242: a row across the hard copy
        // holds no pixel well between the two, and a row across the smooth
        // copy holds many.
        let mac = pixels(of: reference)
        func between(from x0: Int, to x1: Int) -> Int {
            (x0 ..< x1).filter { (60 ... 200).contains(mac[(60 * reference.width + $0) * 4]) }.count
        }
        #expect(between(from: 2, to: 118) == 0, "the hard copy holds \(between(from: 2, to: 118)) pixels between its two colors")
        #expect(between(from: 122, to: 238) > 20, "the smooth copy holds \(between(from: 122, to: 238)) pixels between its two colors")
    }

    /// Every square of an enlarged picture is the same square on the page: whole,
    /// as a part of a sheet, mirrored, turned an eighth, and from a layer, at
    /// sizes where a third or a half of the pixel centers lie on a line between
    /// two squares. The colors are the cube's corners, so a square read one off is
    /// plain, and the Mac's own frame is held to the arithmetic in
    /// `ImageSquaresTests`.
    final class Squares: Sketch {
        override var canvasSize: CanvasSize { .size(200, 150) }
        let sheet = try! ImageSquaresTests.sheet(40, 20, x: 10, y: 6)
        let whole = try! ImageSquaresTests.sheet(13, 9, x: 0, y: 0)
        override func draw() {
            background(.black)
            let layer = makeRenderTarget(width: 13, height: 9)
            withTarget(layer) { drawImage(whole, 0, 0) }
            let inner = makeRenderTarget(width: 60, height: 40)
            withTarget(inner) {
                background(.black)
                imageSampling(.nearest)
                drawImage(sheet, 2.5, 2.5, 39, 27, 10, 6, 13, 9)
            }
            imageSampling(.nearest)
            drawImage(whole, 2, 2, 19.5, 13.5)
            drawImage(sheet, 40, 2, 19.5, 13.5, 10, 6, 13, 9)
            drawImage(sheet, 80.5, 2.5, 32.5, 22.5, 23, 6, -13, 9)
            drawImage(sheet, 120.5, 2.5, 13, 9, 10, 15, 13, -9)
            drawImage(layer.image, 2.5, 40.5, 58.5, 40.5)
            drawImage(layer.image, 80, 40, 19.5, 13.5)
            drawImage(inner.image, 120, 40)
            withState {
                translate(60.5, 115.5); rotate(.pi / 4); scale(1.5 * 2.0.squareRoot())
                drawImage(whole, -6, -4)
            }
        }
    }

    /// A browser that cannot multisample draws straight into its own surfaces,
    /// whose rows run the other way, so the line a square owns below it is asked
    /// for both ways round.
    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() }, arguments: [true, false])
    func thePageReadsTheSameSquares(multisampled: Bool) async throws {
        let recording = try OllinApp.recordWebFrames(of: Squares(), frames: 1, fps: 30)
        var page = try OllinApp.webPage(of: recording, form: .inline)
        if !multisampled {
            try #require(page.contains("var MSAA = !!D.msaa;"))
            page = page.replacingOccurrences(of: "var MSAA = !!D.msaa;", with: "var MSAA = false;")
        }
        let played = Pixels(try await WebExportTests.pagePixels(page, frame: 0))
        let mac = Pixels(try OllinApp.image(of: Squares(), frame: 0, fps: 30))
        var wrong = 0, lit = 0, first = ""
        for y in 0 ..< mac.height {
            for x in 0 ..< mac.width {
                let want = (0 ..< 3).map { mac.channel($0, x, y) }, got = (0 ..< 3).map { played.channel($0, x, y) }
                // A pixel the picture covers in part is the edge's business, and the
                // two multisample it at places of their own.
                guard want.allSatisfy({ $0 == 0 || $0 == 255 }) else { continue }
                if want != [0, 0, 0] { lit += 1 }
                if zip(want, got).contains(where: { abs($0 - $1) > 2 }) {
                    wrong += 1
                    if first.isEmpty { first = "at \(x), \(y) the Mac shows \(want) and the page \(got)" }
                }
            }
        }
        #expect(lit > 2500)
        // Each of the two is the one it says it is: the edge of the turned picture
        // has steps between its color and the ground only where it is multisampled.
        var between = 0
        for y in 85 ..< 148 {
            for x in 30 ..< 95 where (0 ..< 3).contains(where: { (20 ... 235).contains(played.channel($0, x, y)) }) { between += 1 }
        }
        #expect(multisampled ? between > 20 : between == 0, "\(between) pixels between two colors")
        #expect(wrong == 0, "\(wrong) pixels of \(lit) show another square; \(first)")
    }

    /// A layer a darkening mode drew into while it was empty holds nothing, and
    /// takes nothing from what it is drawn over, on the page as on the Mac.
    final class TakenFromNothing: Sketch {
        override var canvasSize: CanvasSize { .size(80, 40) }
        override func draw() {
            background(Color(white: 0.4))      // neither end, where what is added or taken would be cut off
            let layer = makeRenderTarget()
            withTarget(layer) {
                blendMode(.subtract)
                noStroke(); fill(Color(displayP3: 0, green: 1, blue: 0))
                drawRect(0, 0, 40, 40)
            }
            drawImage(layer.image, 0, 0)
        }
    }

    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func aSubtractionFromNothingTakesNothingOnThePage() async throws {
        let recording = try OllinApp.recordWebFrames(of: TakenFromNothing(), frames: 1, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        let played = Pixels(try await WebExportTests.pagePixels(page, frame: 0))
        let mac = Pixels(try OllinApp.image(of: TakenFromNothing(), frame: 0))
        for shown in [played, mac] {
            for c in 0 ..< 3 { #expect(abs(shown.channel(c, 20, 20) - 102) <= 2, "channel \(c) reads \(shown.channel(c, 20, 20))") }
        }
    }

    /// A part that moves along a wide sheet from frame to frame crosses as a track,
    /// whose places are sixteen bits. The line between its two pixels stays in the
    /// middle of the box on every frame all the same.
    final class Walking: Sketch {
        override var canvasSize: CanvasSize { .size(80, 40) }
        let sheet = try! Image(width: 8192, height: 1, straightRGBA: (0 ..< 8192).flatMap { x -> [UInt8] in
            let c = ImageSamplingTests.corners[x % 2 == 0 ? 1 : 3]
            return c + [255]
        })
        override func draw() {
            background(.black)
            imageSampling(.nearest)
            drawImage(sheet, 8, 4, 64, 32, [0, 4095, 8190][min(frameCount, 3) - 1], 0, 2, 1)
            // A part thinner than the rounding of a side of this sheet, in its first pixel.
            drawImage(sheet, 8, 36, 64, 4, 0.9995, 0, 0.0003, 1)
        }
    }

    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func aMovingPartKeepsItsSquaresOnThePage() async throws {
        let recording = try OllinApp.recordWebFrames(of: Walking(), frames: 3, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        // And a sprite that moves across a wide canvas, whose places are sixteen
        // bits too: 64ths of a pixel, which the ties it is full of have to outlast.
        final class Crossing: Sketch {
            override var canvasSize: CanvasSize { .size(2080, 16) }
            let sheet = try! Image(width: 6, height: 1, straightRGBA: (0 ..< 6).flatMap { ImageSamplingTests.corners[$0 % 2 == 0 ? 1 : 3] + [255] })
            override func draw() {
                background(.black)
                imageSampling(.nearest)
                let i = Double(min(frameCount, 3) - 1)
                drawImage(sheet, 1024 * i, 0, 15, 8, 2 * i, 0, 2, 1)
            }
        }
        let crossing = try OllinApp.webPage(of: try OllinApp.recordWebFrames(of: Crossing(), frames: 3, fps: 30), form: .inline)
        for frame in 0 ..< 3 {
            let played = Pixels(try await WebExportTests.pagePixels(crossing, frame: frame))
            for x in 1 ..< 14 {
                let got = (0 ..< 3).map { played.channel($0, 1024 * frame + x, 4) }
                #expect(zip(x < 7 ? [255, 0, 0] : [0, 0, 255], got).allSatisfy { abs($0 - $1) <= 2 }, "frame \(frame), pixel \(x): \(got)")
            }
        }
        for frame in 0 ..< 3 {
            let played = Pixels(try await WebExportTests.pagePixels(page, frame: frame))
            let odd = frame == 1
            for x in 8 ..< 72 {
                let want = (x < 40) != odd ? [255, 0, 0] : [0, 0, 255]
                let got = (0 ..< 3).map { played.channel($0, x, 20) }
                #expect(zip(want, got).allSatisfy { abs($0 - $1) <= 2 }, "frame \(frame), pixel \(x): \(got), wanted \(want)")
                #expect(played.channel(0, x, 38) >= 253 && played.channel(2, x, 38) <= 2, "frame \(frame), pixel \(x) of the sliver")
            }
        }
    }

    @Test(.enabled("a browser with WebGL2 is needed") { await HeadlessBrowser.hasWebGL2() })
    func theGateSeesAMissingPicture() async throws {
        // The page with the pictures against the Mac's paper alone must read as
        // different, or the parity above proves nothing.
        let recording = try OllinApp.recordWebFrames(of: Pictured(), frames: 1, fps: 30)
        let page = try OllinApp.webPage(of: recording, form: .inline)
        let played = try await WebExportTests.pagePixels(page, frame: 0)
        let paper = try OllinApp.image(of: Paper(), frame: 0, fps: 30)
        let difference = try WebExportTests.meanDifference(played, paper)
        #expect(difference > Snapshot.tolerance, "mean difference \(difference)")
        #expect(WebTriangleTests.farFraction(played, paper) > WebTriangleTests.farTolerance)
    }
}
