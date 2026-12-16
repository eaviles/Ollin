@testable import Ollin
import Testing
import CoreGraphics
import Foundation
import Metal
import simd

/// Draws of one picture in a row are one run: one batch in the drawer and one
/// draw call on the GPU, whichever part of the picture each reads.
///
/// The promise has two halves. The count: a field of sprites cut from one
/// sheet costs one draw call, and the run ends wherever something the GPU
/// binds once per call changes. The picture: a run puts every pixel where the
/// same draws made one call each put it, which is checked against a frame
/// whose every draw is forced into a batch of its own.
@Suite
@MainActor
struct ImageRunTests {

    private func imageRuns(_ drawer: Drawer) -> [GeometryBatch] {
        drawer.batches.filter { $0.kind == .image }
    }

    private static func cell(_ i: Int) -> Rectangle {
        Rectangle(x: Double(i % 4) * 16, y: Double(i / 4 % 4) * 16, width: 16, height: 16)
    }

    // MARK: The count (no device)

    @Test func drawsOfOnePictureInARowAreOneRun() {
        let drawer = Drawer()
        drawer.beginFrame()
        let picture = Image(width: 64, height: 64)
        for i in 0 ..< 50 {
            drawer.drawImage(picture, in: Rectangle(x: Double(i) * 4, y: 0, width: 20, height: 20))
        }
        #expect(imageRuns(drawer).count == 1)
        #expect(drawer.imageVertices.count == 50 * 6)
    }

    @Test func cellsOfOneSheetAreOneRun() {
        let drawer = Drawer()
        drawer.beginFrame()
        let sheet = Image(width: 64, height: 64)
        for i in 0 ..< 50 {
            drawer.drawImage(sheet, in: Rectangle(x: Double(i) * 4, y: 0, width: 20, height: 20),
                             sourcePixels: Self.cell(i))
        }
        #expect(imageRuns(drawer).count == 1)
        #expect(imageRuns(drawer).first?.imageHold == .each)
        #expect(drawer.imageVertices.count == 50 * 6)
    }

    @Test func aRunOfOnePartKeepsThePartForTheWholeCall() {
        // One cell drawn again and again, and the mirror copies of a draw, all
        // read the same part: it reaches the fragment once for the call, which
        // is cheaper than a part a quad. A second part changes the run, and the
        // quads before it lose nothing, since each still carries its own.
        let drawer = Drawer()
        drawer.beginFrame()
        let sheet = Image(width: 64, height: 64)
        drawer.symmetry(4, mirrored: true)
        for i in 0 ..< 10 {
            drawer.drawImage(sheet, in: Rectangle(x: Double(i) * 4, y: 0, width: 20, height: 20),
                             sourcePixels: Self.cell(5))
        }
        #expect(imageRuns(drawer).count == 1)
        #expect(imageRuns(drawer).first?.imageHold == .one(SIMD4(0.25, 0.25, 0.5, 0.5)))
        drawer.drawImage(sheet, in: Rectangle(x: 0, y: 0, width: 20, height: 20), sourcePixels: Self.cell(6))
        #expect(imageRuns(drawer).count == 1)
        #expect(imageRuns(drawer).first?.imageHold == .each)
        #expect(drawer.imageVertices.count == 11 * 8 * 6)
    }

    @Test func aRunEndsWhereWhatTheCallBindsChanges() {
        let box = Rectangle(x: 0, y: 0, width: 20, height: 20)
        let sheet = Image(width: 64, height: 64), other = Image(width: 64, height: 64)
        /// How many runs two draws of `sheet` make with `between` run between them.
        func runs(_ between: (Drawer) -> Void, second: Image? = nil) -> Int {
            let drawer = Drawer()
            drawer.beginFrame()
            drawer.drawImage(sheet, in: box)
            between(drawer)
            drawer.drawImage(second ?? sheet, in: box)
            return imageRuns(drawer).count
        }
        #expect(runs({ _ in }) == 1)
        // Another picture is another texture.
        #expect(runs({ _ in }, second: other) == 2)
        // The blend mode and the depth pick the pipeline; the sampling picks the sampler.
        #expect(runs { $0.blendMode(.add) } == 2)
        #expect(runs { $0.currentDepth = 0.5 } == 2)
        #expect(runs { $0.imageSampling(.nearest) } == 2)
        // Anything drawn between keeps its place in the order.
        #expect(runs { $0.drawCircle(10, 10, 4) } == 2)
        // A change that is carried by the vertices splits nothing.
        #expect(runs { $0.tint(Color(red: 1, green: 0, blue: 0, alpha: 0.5)) } == 1)
        #expect(runs { $0.translate(Vector2(30, 10)); $0.rotate(0.4) } == 1)
        #expect(runs { $0.pushState(); $0.popState() } == 1)
    }

    @Test func aPartHeldToItsSourceAndAWholePictureAreTwoRuns() {
        // Holding a read inside its part is the run's, so a whole picture drawn
        // between two cells of the same sheet ends the run and starts another.
        let drawer = Drawer()
        drawer.beginFrame()
        let sheet = Image(width: 64, height: 64)
        let box = Rectangle(x: 0, y: 0, width: 20, height: 20)
        drawer.drawImage(sheet, in: box, sourcePixels: Self.cell(1))
        drawer.drawImage(sheet, in: box, sourcePixels: Self.cell(2))
        drawer.drawImage(sheet, in: box)
        // A covering crop reads on past its edge, as a photograph should, so it
        // is a whole-picture read and joins the draw before it.
        drawer.drawImage(sheet, in: Rectangle(x: 0, y: 0, width: 20, height: 10), fit: .cover)
        drawer.drawImage(sheet, in: box, sourcePixels: Self.cell(3))
        #expect(imageRuns(drawer).map(\.imageHold) == [.each, .none, .one(SIMD4(0.75, 0, 1, 0.25))])
        let covered = drawer.imageVertices[18 ..< 24].map(\.uv.y)
        #expect(covered.min() == 0.25 && covered.max() == 0.75)
    }

    @Test func aLayersImageReadAgainIsTheSamePicture() {
        // `layer.image` hands back a new wrapper each time it is read, and a
        // wrapped texture can be wrapped twice: what a run shares is the texture
        // its draws read, so both join. Two layers, or two textures, do not.
        let sketch = Sketch()
        sketch.drawer.beginFrame()
        let layer = sketch.makeRenderTarget(width: 64, height: 64)
        let other = sketch.makeRenderTarget(width: 64, height: 64)
        for i in 0 ..< 10 { sketch.drawImage(layer.image, Double(i) * 8, 0, 16, 16, 0, 0, 16, 16) }
        for i in 0 ..< 10 { sketch.drawImage(layer.image, Double(i) * 8, 20) }
        #expect(imageRuns(sketch.drawer).count == 2)
        sketch.drawImage(other.image, 0, 0)
        sketch.drawImage(layer.image, 0, 0)
        #expect(imageRuns(sketch.drawer).count == 4)
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aTextureWrappedTwiceIsTheSamePicture() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: 8, height: 8,
                                                                  mipmapped: false)
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let second = try #require(device.makeTexture(descriptor: descriptor))
        let drawer = Drawer()
        drawer.beginFrame()
        let box = Rectangle(x: 0, y: 0, width: 20, height: 20)
        drawer.drawImage(Image(texture: texture), in: box)
        drawer.drawImage(Image(texture: texture), in: box)
        #expect(imageRuns(drawer).count == 1)
        drawer.drawImage(Image(texture: second), in: box)
        // The same texture read upside down is the same texture: the flip is in
        // the quad's own coordinates.
        drawer.drawImage(Image(texture: second, flippedVertically: true), in: box)
        #expect(imageRuns(drawer).count == 2)
    }

    @Test func aLayerAndAClipEndARun() {
        let sketch = Sketch()
        sketch.drawer.beginFrame()
        let sheet = Image(width: 64, height: 64)
        let layer = sketch.makeRenderTarget(width: 64, height: 64)
        sketch.drawImage(sheet, 0, 0)
        sketch.withTarget(layer) { sketch.drawImage(sheet, 0, 0) }
        sketch.drawImage(sheet, 0, 0)
        sketch.withClip(Rectangle(x: 0, y: 0, width: 30, height: 30)) { sketch.drawImage(sheet, 0, 0) }
        sketch.drawImage(sheet, 0, 0)
        #expect(imageRuns(sketch.drawer).count == 5)
    }

    @Test func everyQuadOfARunIsSixVerticesWithOppositeCornersFirstAndThird() throws {
        // The vertex stage finds a quad's part of the texture from its first and
        // third vertices, so the run is whole quads in that order, mirror copies
        // included.
        let drawer = Drawer()
        drawer.beginFrame()
        let sheet = Image(width: 64, height: 64)
        drawer.symmetry(5, mirrored: true)
        for i in 0 ..< 7 {
            drawer.drawImage(sheet, in: Rectangle(x: Double(i) * 9, y: 3, width: 20, height: 12),
                             sourcePixels: Self.cell(i))
        }
        let run = imageRuns(drawer)
        #expect(run.count == 1)
        let v = drawer.imageVertices
        try #require(v.count == 7 * 10 * 6)
        for quad in stride(from: 0, to: v.count, by: 6) {
            let uvs = (0 ..< 6).map { v[quad + $0].uv }
            let low = SIMD2(uvs.map(\.x).min()!, uvs.map(\.y).min()!)
            let high = SIMD2(uvs.map(\.x).max()!, uvs.map(\.y).max()!)
            #expect(simd_min(uvs[0], uvs[2]) == low && simd_max(uvs[0], uvs[2]) == high)
            #expect(Drawer.heldPart(of: v[quad ..< quad + 6]) == SIMD4(low.x, low.y, high.x, high.y))
        }
    }

    @Test func aKeptBatchHoldsItsRuns() {
        let sketch = Sketch()
        sketch.drawer.beginFrame()
        let sheet = Image(width: 64, height: 64)
        let kept = sketch.makeBatch {
            for i in 0 ..< 20 { sketch.drawImage(sheet, Double(i) * 5, 0, 20, 20, 16, 16, 16, 16) }
            for i in 0 ..< 20 { sketch.drawImage(sheet, Double(i) * 5, 30) }
        }
        #expect(kept.innerBatches.filter { $0.kind == .image }.count == 2)
        // A draw after the recording does not reach back into it, nor into the
        // run that was open when the recording began.
        sketch.drawImage(sheet, 0, 0)
        _ = sketch.makeBatch { sketch.drawImage(sheet, 0, 0) }
        sketch.drawImage(sheet, 0, 0)
        #expect(imageRuns(sketch.drawer).count == 1)
        #expect(sketch.drawer.imageVertices.count == 12)
        // A kept batch drawn between two pictures keeps its place: the picture
        // after it starts a run of its own.
        sketch.drawBatch(kept)
        sketch.drawImage(sheet, 0, 0)
        sketch.drawImage(sheet, 0, 0)
        #expect(sketch.drawer.batches.map(\.kind) == [.image, .retained, .image])
        #expect(sketch.drawer.imageVertices.count == 24)
    }

    // MARK: The count on the GPU

    @Test(.enabled(if: Snapshot.hasMetal))
    func aRunIsOneDrawCall() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        let sheet = RunProbe.makeSheet()
        func calls(_ body: (Drawer) -> Void) -> Int {
            let drawer = Drawer()
            drawer.beginFrame()
            body(drawer)
            _ = renderer.image(of: drawer, viewport: SIMD2<Float>(120, 120), width: 120, height: 120)
            return renderer.profile.drawCalls
        }
        let cells = calls { drawer in
            for i in 0 ..< 200 {
                drawer.drawImage(sheet, in: Rectangle(x: Double(i % 20) * 6, y: Double(i / 20) * 6, width: 5, height: 5),
                                 sourcePixels: Self.cell(i))
            }
        }
        #expect(cells == 1)
        let oneCell = calls { drawer in
            for i in 0 ..< 200 {
                drawer.drawImage(sheet, in: Rectangle(x: Double(i % 20) * 6, y: Double(i / 20) * 6, width: 5, height: 5),
                                 sourcePixels: Self.cell(9))
            }
        }
        #expect(oneCell == 1)
        let whole = calls { drawer in
            for i in 0 ..< 200 {
                drawer.drawImage(sheet, in: Rectangle(x: Double(i % 20) * 6, y: Double(i / 20) * 6, width: 5, height: 5))
            }
        }
        #expect(whole == 1)
    }

    // MARK: The picture

    @Test(.enabled(if: Snapshot.hasMetal))
    func aRunPutsEveryPixelWhereSeparateDrawsPutIt() throws {
        for scene in RunProbe.Scene.allCases {
            let runs = RunProbe(scene: scene, splits: false), apart = RunProbe(scene: scene, splits: true)
            let joined = try OllinApp.image(of: runs, frame: 0)
            let separate = try OllinApp.image(of: apart, frame: 0)
            // The comparison is between one call and many: fail if the two frames
            // were recorded alike.
            let few = runs.runCount, many = apart.runCount
            #expect(few < many, "\(scene): \(few) runs joined against \(many) apart")
            let a = ImageSourceTests.rgba(joined), b = ImageSourceTests.rgba(separate)
            let differing = stride(from: 0, to: a.count, by: 4).filter { a[$0 ..< $0 + 4] != b[$0 ..< $0 + 4] }.count
            #expect(differing == 0, "\(scene): \(differing) pixels differ between one call and one call a draw")
            // And the frame is not blank.
            #expect(stride(from: 0, to: a.count, by: 4).contains { a[$0] > 40 || a[$0 + 1] > 40 })
        }
    }

    @Test(.enabled(if: Snapshot.hasMetal))
    func aCellInARunReadsLikeTheSameCellCroppedFirst() throws {
        // The reference from outside the run rule: each cell cropped to a picture
        // of its own and drawn whole, which no run can join (sixteen textures).
        for scale in [1.0, 3.0, 4.5] {
            let cells = RunProbe(scene: .cells, splits: false)
            cells.magnification = scale
            let cropped = RunProbe(scene: .cells, splits: false)
            cropped.magnification = scale
            cropped.cropsFirst = true
            let (differing, worst) = ImageSourceTests.compare(try OllinApp.image(of: cells, frame: 0),
                                                              try OllinApp.image(of: cropped, frame: 0))
            #expect(cells.runCount == 1 && cropped.runCount == 16)
            #expect(differing == 0, "at \(scale)x, \(differing) pixels differ, by up to \(worst) levels")
        }
    }
}

/// Frames of many draws of one picture, recorded as runs or with every draw
/// forced into a batch of its own (what each draw was before runs existed).
private final class RunProbe: Sketch {
    enum Scene: CaseIterable {
        /// Cells of a noise sheet, magnified, at whole and fractional places.
        case cells
        /// The same under hard-pixel sampling.
        case hardCells
        /// One cell drawn at many places and sizes: a run of one part.
        case oneCell
        /// Turned and scaled cells that overlap.
        case turned
        /// Translucent, tinted draws of one soft picture, each over the last.
        case overlapping
        /// Whole pictures drawn smaller than they are.
        case small
        /// A picture that carries smaller levels (a decoded one), drawn smaller
        /// than it is, whole and in parts, at fractional places and turned: where
        /// a level chosen differently would show.
        case levels
        /// Mirror copies of cells.
        case folded
        /// A kept batch of two pictures' draws, its run of cells starting after
        /// other picture vertices, replayed between live draws of the same sheet
        /// and again under a transform.
        case kept
    }
    var scene: Scene = .cells
    var splits = false
    var magnification = 2.5
    var cropsFirst = false
    let sheet = RunProbe.makeSheet()
    var cells: [Image] = []
    var soft = Image(width: 40, height: 40)
    let photo = RunProbe.makePhoto()
    var recording: Batch?

    convenience init(scene: Scene, splits: Bool) {
        self.init()
        self.scene = scene
        self.splits = splits
    }

    /// A 4 by 4 sheet of 16-pixel cells of seeded noise: every texel differs from
    /// its neighbors, so a read one texel off, or one that filters in the next
    /// cell's border, shows at once.
    static func makeSheet() -> Image {
        let sheet = Image(width: 64, height: 64)
        var random = SplitMix64(seed: 14)
        func next() -> Double { Double.random(in: 0 ... 1, using: &random) }
        for y in 0 ..< 64 {
            for x in 0 ..< 64 { sheet[x, y] = Color(red: next(), green: next(), blue: next(), alpha: 1) }
        }
        return sheet
    }

    /// A 200 by 152 picture of seeded noise over a ramp, made from a `CGImage`,
    /// so it is uploaded with its smaller levels (a picture written through the
    /// subscript, like the sheet, has one until something reads it small).
    static func makePhoto() -> Image {
        let width = 200, height = 152
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        var random = SplitMix64(seed: 41)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            bytes[i] = UInt8.random(in: 0 ... 255, using: &random)
            bytes[i + 1] = UInt8((i / 4 % width) * 255 / width)
            bytes[i + 2] = UInt8.random(in: 0 ... 255, using: &random)
        }
        let data = CFDataCreate(nil, bytes, bytes.count)!
        return Image(cgImage: CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                      bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                      provider: CGDataProvider(data: data)!, decode: nil, shouldInterpolate: false,
                                      intent: .defaultIntent)!)
    }

    override var canvasSize: CanvasSize { .square(512) }

    override func setup() {
        cells = (0 ..< 16).map { sheet.cropped(x: ($0 % 4) * 16, y: ($0 / 4) * 16, width: 16, height: 16) }
        for y in 0 ..< 40 {
            for x in 0 ..< 40 {
                let d = hypot(Double(x) - 19.5, Double(y) - 19.5) / 20
                soft[x, y] = Color(red: 1, green: 0.6, blue: 0.2, alpha: max(0, 1 - d))
            }
        }
        if scene == .kept {
            recording = makeBatch {
                for i in 0 ..< 5 { split(); drawImage(photo, 150 + Double(i) * 12.5, 170, 40, 30) }
                drawCells(count: 16, side: 30)
            }
        }
    }

    /// How many picture batches the frame recorded, a kept batch's included.
    var runCount: Int {
        (drawer.batches + (recording?.innerBatches ?? [])).filter { $0.kind == .image }.count
    }

    /// Ends the open run, so the next draw starts a batch of its own.
    private func split() { if splits { drawer.currentKind = nil } }

    private func source(_ i: Int) -> Rectangle {
        Rectangle(x: Double(i % 4) * 16, y: Double(i / 4 % 4) * 16, width: 16, height: 16)
    }

    private func drawCells(count: Int, side: Double) {
        for i in 0 ..< count {
            split()
            // Whole places on the even rows, a quarter pixel off on the odd.
            let off = (i / 4) % 2 == 0 ? 0 : 0.25
            let x = 8 + Double(i % 4) * (side + 10) + off, y = 8 + Double(i / 4) * (side + 10) + off
            if cropsFirst {
                drawImage(cells[i % 16], x, y, side, side)
            } else {
                drawImage(sheet, in: Rectangle(x: x, y: y, width: side, height: side), source: source(i))
            }
        }
    }

    override func draw() {
        background(.black)
        switch scene {
        case .cells:
            drawCells(count: 16, side: 16 * magnification)
        case .hardCells:
            imageSampling(.nearest)
            drawCells(count: 16, side: 16 * 3.3)
        case .oneCell:
            for i in 0 ..< 40 {
                split()
                let side = 20 + Double(i % 9) * 11.3
                drawImage(sheet, in: Rectangle(x: 4 + Double(i % 8) * 60.25, y: 4 + Double(i / 8) * 96.5,
                                               width: side, height: side), source: source(6))
            }
        case .turned:
            for i in 0 ..< 30 {
                split()
                withState {
                    translate(60 + Double(i % 6) * 78, 60 + Double(i / 6) * 90)
                    rotate(Double(i) * 0.37)
                    scale(1 + Double(i % 5) * 0.4)
                    drawImage(sheet, in: Rectangle(x: -24, y: -24, width: 48, height: 48), source: source(i))
                }
            }
        case .overlapping:
            for i in 0 ..< 60 {
                split()
                tint(Color(red: 1, green: 1 - Double(i) / 90, blue: Double(i) / 60, alpha: 0.3 + Double(i % 5) * 0.12))
                drawImage(soft, 10 + Double(i % 20) * 22.3, 40 + Double(i / 20) * 130 + sin(Double(i)) * 30, 110, 110)
            }
        case .small:
            for i in 0 ..< 100 {
                split()
                let side = 6 + Double(i % 7) * 3.7
                drawImage(sheet, 6 + Double(i % 10) * 50.3, 6 + Double(i / 10) * 50.3, side, side)
            }
        case .levels:
            for i in 0 ..< 36 {
                split()
                let scale = 0.08 + Double(i % 9) * 0.07
                drawImage(photo, 4 + Double(i % 6) * 84.3, 4 + Double(i / 6) * 40.6, 200 * scale, 152 * scale)
            }
            for i in 0 ..< 24 {
                split()
                drawImage(photo, 6 + Double(i % 8) * 62.25, 250 + Double(i / 8) * 40.5, 22 + Double(i), 30,
                          Double(i % 4) * 50, Double(i % 3) * 50, 50, 50)
            }
            for i in 0 ..< 8 {
                split()
                withState {
                    translate(40 + Double(i) * 60, 440)
                    rotate(0.2 + Double(i) * 0.41)
                    scale(0.15 + Double(i) * 0.03)
                    drawImage(photo, -100, -76)
                }
            }
        case .folded:
            translate(256, 256)
            symmetry(7, mirrored: true)
            for i in 0 ..< 9 {
                split()
                drawImage(sheet, in: Rectangle(x: 20 + Double(i) * 22, y: 6 + Double(i) * 3, width: 36, height: 36),
                          source: source(i))
            }
        case .kept:
            guard let recording else { return }
            split()
            drawImage(sheet, 300, 20, 60, 60)
            drawBatch(recording)
            for i in 0 ..< 3 {
                split()
                drawImage(sheet, in: Rectangle(x: 380 + Double(i) * 40, y: 30 + Double(i) * 9, width: 36, height: 36),
                          source: source(i + 9))
            }
            translate(300, 260)
            rotate(0.3)
            scale(1.3)
            drawBatch(recording)
        }
    }
}
