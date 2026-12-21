import CoreGraphics
import Foundation
import ImageIO
import Metal
@testable import Ollin
import Testing

/// What a draw of a picture is given and how it reads it, beyond the plain quad:
/// the pixels the picture has when the draw is made, a part read backward, light
/// with no coverage, and a picture laid on points of space.
@Suite(.serialized)
@MainActor
struct ImageDrawTests {

    /// A sketch whose `draw()` is the closure, on a small canvas.
    final class Scene: Sketch {
        var size = CanvasSize.size(96, 48)
        var body: (Scene) -> Void = { _ in }
        override var canvasSize: CanvasSize { size }
        override func draw() { body(self) }
    }

    private func render(_ size: CanvasSize = .size(96, 48), _ body: @escaping (Scene) -> Void) throws -> Pixels {
        let scene = Scene()
        scene.size = size
        scene.body = body
        return Pixels(try OllinApp.image(of: scene, frame: 0))
    }

    private static func rgb(_ p: Pixels, _ x: Int, _ y: Int) -> [Int] { (0 ..< 3).map { p.channel($0, x, y) } }

    private static func paint(_ image: Image, _ color: Color) {
        for y in 0 ..< image.height { for x in 0 ..< image.width { image[x, y] = color } }
    }

    // MARK: A draw keeps the pixels it was given

    /// Draw, write, draw: two pictures, the first as it was and the second as it
    /// is, however the picture holds its pixels, and the one after a third write
    /// is a third.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDrawKeepsThePixelsItWasGiven() throws {
        let bytes = [UInt8](repeating: 255, count: 64)
        let decoded = try #require(Image(width: 4, height: 4, color: .red).currentCGImage().copy())
        let makers: [(String, () throws -> Image)] = [
            ("filled", { Image(width: 4, height: 4, color: .red) }),
            ("decoded", { Image(cgImage: decoded) }),
            ("bytes", { let i = try Image(width: 4, height: 4, straightRGBA: bytes); Self.paint(i, .red); return i }),
            ("wide", { Image(width: 4, height: 4, color: .red, for: .extended) }),
        ]
        for (name, make) in makers {
            let picture = try make()
            let shown = try render { s in
                s.background(.black)
                s.drawImage(picture, 0, 0, 16, 16)
                s.drawImage(picture, 16, 0, 16, 16)
                Self.paint(picture, .blue)
                s.drawImage(picture, 32, 0, 16, 16)
                Self.paint(picture, .green)
                s.drawImage(picture, 48, 0, 16, 16)
                #expect(s.drawer.batches.count == 3, "\(name): \(s.drawer.batches.count) runs")
            }
            #expect(Self.rgb(shown, 8, 8) == [255, 0, 0], "\(name): the first draw shows \(Self.rgb(shown, 8, 8))")
            #expect(Self.rgb(shown, 24, 8) == [255, 0, 0], "\(name): the second draw shows \(Self.rgb(shown, 24, 8))")
            #expect(Self.rgb(shown, 40, 8) == [0, 0, 255], "\(name): the draw after a write shows \(Self.rgb(shown, 40, 8))")
            #expect(Self.rgb(shown, 56, 8) == [0, 255, 0], "\(name): the last draw shows \(Self.rgb(shown, 56, 8))")
            // The sketch's own picture is the last one written.
            #expect(picture[0, 0].green > 0.99 && picture[0, 0].red < 0.01)
        }
    }

    /// The same where the draw is not a plain quad: in a layer, on points of
    /// space, painted on a mesh, as a mesh's own texture, as a matcap, and as the
    /// map a depth scene is hidden by.
    @Test(.enabled(if: Snapshot.hasMetal))
    func everyKindOfDrawKeepsItsPixels() throws {
        let picture = Image(width: 4, height: 4, color: .red)
        func corners(_ s: Scene, _ x: Double) {
            s.drawImage(picture, topLeft: Vector3(x, 10, 0), topRight: Vector3(x + 20, 10, 0),
                        bottomRight: Vector3(x + 20, -10, 0), bottomLeft: Vector3(x, -10, 0))
        }
        func view(_ s: Scene) {
            s.background(.black)
            s.camera(.orthographic(eye: Vector3(0, 0, 100), height: 48))
        }
        let card = Mesh(positions: [Vector3(-10, 10, 0), Vector3(10, 10, 0), Vector3(10, -10, 0), Vector3(-10, -10, 0)],
                        normals: [Vector3](repeating: .unitZ, count: 4),
                        indices: [0, 1, 2, 0, 2, 3], uvs: [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)])
        func twice(_ s: Scene, _ draw: () -> Void) {
            s.withState { s.translate(-24, 0, 0); draw() }
            Self.paint(picture, .blue)
            s.withState { s.translate(24, 0, 0); draw() }
        }
        var layer: RenderTarget?
        let cases: [(String, (Scene) -> Void)] = [
            ("a layer", { s in
                s.background(.black)
                let target = s.makeRenderTarget(width: 96, height: 48)
                layer = target
                s.withTarget(target) { s.drawImage(picture, 0, 0, 48, 48) }
                Self.paint(picture, .blue)
                s.withTarget(target) { s.drawImage(picture, 48, 0, 48, 48) }
                s.drawImage(target.image, 0, 0)
            }),
            ("points of space", { s in
                view(s)
                corners(s, -34)
                Self.paint(picture, .blue)
                corners(s, 14)
            }),
            ("a painted mesh", { s in view(s); twice(s) { s.painted(with: picture) { s.drawMesh(card) } } }),
            ("a mesh's texture", { s in
                view(s)
                s.ambientLight(Color.white)
                s.fill(.white)
                twice(s) { s.drawMesh(card.textured(picture)) }
            }),
            ("a matcap", { s in view(s); twice(s) { s.matcap(Matcap(picture)); s.drawMesh(card) } }),
        ]
        for (name, body) in cases {
            Self.paint(picture, .red)
            let shown = try render(.size(96, 48), body)
            let left = Self.rgb(shown, 24, 24), right = Self.rgb(shown, 72, 24)
            #expect(left[0] > 100 && left[2] < 60, "\(name): the draw before the write shows \(left)")
            #expect(right[2] > 100 && right[0] < 60, "\(name): the draw after the write shows \(right)")
        }
        _ = layer

        // A depth scene's map: near on the left half when the scene is drawn, all
        // far after. The square drawn behind it is hidden only where it was near.
        let backdrop = Image(width: 4, height: 4, color: .red)
        let map = Image(width: 4, height: 4, color: .white)
        let shown = try render { s in
            s.background(.black)
            s.drawDepthScene(color: backdrop, depth: map, in: s.bounds)
            Self.paint(map, .black)
            Self.paint(backdrop, .green)
            s.depth(0.5)
            s.fill(.blue); s.noStroke()
            s.drawRect(0, 0, 96, 48)
        }
        #expect(Self.rgb(shown, 48, 24) == [255, 0, 0], "the scene shows \(Self.rgb(shown, 48, 24))")
    }

    /// A `Batch` is drawn on frames to come, and shows its picture as it is each
    /// time; so does a layer's picture, which is the layer.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aKeptBatchShowsThePictureAsItIs() throws {
        let picture = Image(width: 4, height: 4, color: .red)
        let shown = try render { s in
            s.background(.black)
            s.drawImage(picture, 48, 0, 16, 16)
            let batch = s.makeBatch {
                s.drawImage(picture, 0, 0, 16, 16)
                // A write inside the block reaches the draw made outside it no
                // more than one after it does.
                Self.paint(picture, .blue)
            }
            s.drawBatch(batch)
            Self.paint(picture, .green)
        }
        #expect(Self.rgb(shown, 8, 8) == [0, 255, 0], "the batch shows \(Self.rgb(shown, 8, 8))")
        #expect(Self.rgb(shown, 56, 8) == [255, 0, 0], "the draw shows \(Self.rgb(shown, 56, 8))")

        // Drawn inside a recording first, far down its runs, and then on the
        // canvas: the recording's runs are not the frame's, and the draw on the
        // canvas is still found.
        let other = Image(width: 4, height: 4, color: .red)
        let later = try render { s in
            s.background(.black)
            let batch = s.makeBatch {
                for i in 0 ..< 8 {
                    s.drawCircle(80, Double(i) * 2, 1)
                    s.drawLine(80, 0, 81, Double(i))
                }
                s.drawImage(other, 0, 0, 16, 16)
            }
            s.drawImage(other, 48, 0, 16, 16)
            Self.paint(other, .blue)
            s.drawBatch(batch)
        }
        #expect(Self.rgb(later, 8, 8) == [0, 0, 255], "the batch shows \(Self.rgb(later, 8, 8))")
        #expect(Self.rgb(later, 56, 8) == [255, 0, 0], "the draw shows \(Self.rgb(later, 56, 8))")
    }

    /// The draws a `background(_:)` cleared keep nothing, and the ones it left (a
    /// layer's) still do, though their places in the frame's runs have moved.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aClearedDrawKeepsNothingAndAMovedOneStillDoes() throws {
        let picture = Image(width: 4, height: 4, color: .red)
        let shown = try render { s in
            let target = s.makeRenderTarget(width: 16, height: 16)
            for i in 0 ..< 6 { s.fill(.white); s.drawCircle(Double(i) * 4, 4, 2); s.drawLine(0, 0, Double(i), 9) }
            s.withTarget(target) { s.drawImage(picture, 0, 0, 16, 16) }
            s.background(.black)
            Self.paint(picture, .blue)
            s.drawImage(target.image, 0, 0)
            s.drawImage(picture, 16, 0, 16, 16)
        }
        #expect(Self.rgb(shown, 8, 8) == [255, 0, 0])
        #expect(Self.rgb(shown, 24, 8) == [0, 0, 255])
    }

    /// A sketch that renders another inside its own `draw()` and gives both one
    /// picture: each keeps what it was given, whichever writes.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aFrameDrawnInsideAnotherKeepsItsOwn() throws {
        let picture = Image(width: 4, height: 4, color: .red)
        var inner: Pixels?
        let outer = try render { s in
            s.background(.black)
            s.drawImage(picture, 0, 0, 16, 16)
            inner = try? self.render { t in
                t.background(.black)
                t.drawImage(picture, 0, 0, 16, 16)
                Self.paint(picture, .green)
                t.drawImage(picture, 16, 0, 16, 16)
            }
            s.drawImage(picture, 16, 0, 16, 16)
            Self.paint(picture, .blue)
            s.drawImage(picture, 32, 0, 16, 16)
        }
        // What the inner sketch draws in its `setup()` is in no frame, and takes
        // nothing from the outer frame's draws.
        final class Early: Sketch {
            var picture: Image!
            override var canvasSize: CanvasSize { .size(16, 16) }
            override func setup() { drawImage(picture, 0, 0) }
            override func draw() { ImageDrawTests.paint(picture, .green) }
        }
        let early = Early()
        early.picture = Image(width: 4, height: 4, color: .red)
        let around = try render { s in
            s.background(.black)
            s.drawImage(early.picture, 0, 0, 16, 16)
            _ = try? OllinApp.image(of: early, frame: 0)
            s.drawImage(early.picture, 16, 0, 16, 16)
        }
        #expect(Self.rgb(around, 8, 8) == [255, 0, 0] && Self.rgb(around, 24, 8) == [0, 255, 0],
                "around a setup that draws: \([8, 24].map { Self.rgb(around, $0, 8) })")

        let within = try #require(inner)
        #expect(Self.rgb(within, 8, 8) == [255, 0, 0] && Self.rgb(within, 24, 8) == [0, 255, 0])
        #expect(Self.rgb(outer, 8, 8) == [255, 0, 0] && Self.rgb(outer, 24, 8) == [0, 255, 0] && Self.rgb(outer, 40, 8) == [0, 0, 255],
                "the outer frame shows \([8, 24, 40].map { Self.rgb(outer, $0, 8) })")
    }

    /// A spatial file holds each mesh with the texture it was drawn with.
    @Test func aSpatialSceneKeepsEachMeshesTexture() throws {
        let picture = Image(width: 4, height: 4, color: .red)
        let card = Mesh(positions: [Vector3(-1, 1, 0), Vector3(1, 1, 0), Vector3(1, -1, 0), Vector3(-1, -1, 0)],
                        normals: [Vector3](repeating: .unitZ, count: 4), indices: [0, 1, 2, 0, 2, 3],
                        uvs: [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)])
        let scene = Scene()
        scene.body = { s in
            s.camera(.perspective(eye: Vector3(0, 0, 5)))
            Self.paint(picture, .red)
            s.drawMesh(card.textured(picture))
            Self.paint(picture, .blue)
            s.drawMesh(card.textured(picture))
        }
        let textures = try OllinApp.spatialScene(of: scene).nodes.compactMap { $0.mesh?.material?.texture }
        #expect(textures.map { $0[0, 0] } == [.red, .blue])
    }

    /// Nothing is copied where no draw needs it: a picture written and then drawn
    /// every frame, one whose draw was cleared before the write, and one written
    /// between frames all stay the picture they are.
    @Test func aPictureNoDrawIsWaitingOnIsNotCopied() {
        let picture = Image(width: 4, height: 4, color: .red)
        let scene = Scene()
        scene.setCanvasSize(width: 96, height: 48)
        func frame(_ body: @escaping (Scene) -> Void) -> [Image?] {
            scene.body = body
            scene.advance(time: 0, deltaTime: 1.0 / 60, frameRate: 60)
            scene.performDraw()
            return scene.drawer.batches.map(\.image)
        }
        for _ in 0 ..< 3 {
            let drawn = frame { s in
                picture[0, 0] = .blue
                picture[1, 0] = .green
                s.drawImage(picture, 0, 0)
                s.drawImage(picture, 8, 0)
            }
            #expect(drawn.count == 1 && drawn[0] === picture)
        }
        picture[2, 0] = .white           // a key, a click: the frame is over
        #expect(scene.drawer.batches[0].image === picture)
        // A layer's run that the layer's own second block cleared is drawn by nothing.
        _ = frame { s in
            let target = s.makeRenderTarget(width: 16, height: 16)
            s.withTarget(target) { s.drawImage(picture, 0, 0) }
            s.withTarget(target) { s.background(.black) }
            picture[0, 0] = .green
            #expect(s.drawer.batches.compactMap(\.image).allSatisfy { $0 === picture })
        }
        let cleared = frame { s in
            s.drawImage(picture, 0, 0)
            s.background(.black)
            picture[0, 0] = .yellow
            s.drawImage(picture, 0, 0)
        }
        #expect(cleared.count == 1 && cleared[0] === picture)
        // And where one is waiting, the draws before the write share one copy,
        // with the texture already made of those pixels.
        let device = MTLCreateSystemDefaultDevice()
        let texture = device.flatMap { picture.texture(for: $0) }
        let kept = frame { s in
            s.drawImage(picture, 0, 0)
            s.drawCircle(4, 4, 2)
            s.drawImage(picture, 8, 0)
            picture[0, 0] = .white
            picture[1, 0] = .white
            s.drawImage(picture, 16, 0)
        }.compactMap(\.self)
        #expect(kept.count == 3 && kept[0] === kept[1] && kept[0] !== picture && kept[2] === picture)
        if let device, let texture { #expect(kept[0].texture(for: device) === texture) }
        #expect(kept[0][0, 0] == .yellow && picture[0, 0] == .white)
    }

    /// The copy a draw keeps holds everything the picture holds: every stored
    /// property but the ones that say which frame drew it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theCopyADrawKeepsIsThePictureWhole() throws {
        func state(_ image: Image) -> [String: String] {
            var found: [String: String] = [:]
            for child in Mirror(reflecting: image).children {
                guard let label = child.label, !label.hasPrefix("drawn") else { continue }
                // A lazy value is worked out again by whoever asks for it.
                if label.hasPrefix("$__lazy_storage") { continue }
                found[label] = "\(child.value)"
            }
            return found
        }
        let file = ollinTempURL("kept-\(UUID().uuidString).png"), photo = ollinTempURL("kept-\(UUID().uuidString).jpg")
        defer { for url in [file, photo] { try? FileManager.default.removeItem(at: url) } }
        try TranslucentPictureTests.writePNG(red: 200, green: 90, blue: 30, alpha: 128, side: 6, to: file)
        var pictures = [try Image(contentsOf: file), Image(width: 3, height: 3, color: .red, for: .wide),
                        try Image(width: 1, height: 1, premultipliedRGBA: [9, 9, 9, 20]),
                        try Image(width: 1, height: 1, numbersRGBA: [9, 9, 9, 9])]
        let written = try Image(contentsOf: file)
        written[1, 1] = .blue
        pictures.append(written)
        // A photograph out of a lossy file.
        let destination = try #require(CGImageDestinationCreateWithURL(photo as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, Image(width: 8, height: 8, color: .red).cgImage, nil)
        try #require(CGImageDestinationFinalize(destination))
        pictures.append(try Image(contentsOf: photo))

        // The queue held, so a build of smaller levels put on it is still to come,
        // and is carried over as one.
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue()), gate = try #require(device.makeSharedEvent())
        let holding = try #require(queue.makeCommandBuffer())
        holding.encodeWaitForEvent(gate, value: 1)
        holding.commit()
        defer { gate.signaledValue = 1 }
        for picture in pictures {
            _ = picture.texture(for: device, minified: true, ordering: queue)
            _ = picture.linearTexture(for: device, minified: true, ordering: queue)
            _ = picture.mapNumbers()
        }
        // One read for its brightness, where its coverage is in the numbers.
        _ = pictures[2].linearTexture(for: device, minified: true, asLevel: true, ordering: queue)
        // Read small, then written: what is remembered is that it was asked for.
        pictures[0][0, 0] = .red

        let blank = state(Image(width: 2, height: 2))
        var told: Set<String> = []
        for picture in pictures {
            let was = state(picture), now = state(picture.keptAsDrawn())
            #expect(was.count > 20 && was.keys == now.keys)
            for (label, value) in was {
                #expect(now[label] == value, "\(label) was not carried over")
                if blank[label] != value { told.insert(label) }
            }
        }
        // A property no picture here sets apart from a blank one's is one the
        // comparison cannot see. These are a GPU-held picture's, which is never
        // copied, and its flip.
        let unseen = Set(blank.keys).subtracting(told)
        #expect(unseen.subtracting(["externalTexture", "computeTextureSource", "renderTargetSource", "flipsVertically"]).isEmpty,
                "no picture here tells \(unseen) apart")
    }

    // MARK: A part read backward

    /// A negative source width reads the same part from its other side, and a
    /// negative height from its foot, so it comes out as the part cropped and
    /// mirrored by the canvas does, cut included where it runs off the picture.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aNegativeSourceSizeMirrors() throws {
        let picture = try ImageSquaresTests.sheet(40, 20, x: 10, y: 6)
        // x, y, width, height of the part as an ordinary rectangle; the last two run off the sheet.
        for part in [(10.0, 6.0, 13.0, 9.0), (30, 4, 16, 8), (-6, -3, 20, 12)] {
            for (across, down) in [(true, false), (false, true), (true, true)] {
                let (x, y, w, h) = part
                let mirrored = try render { s in
                    s.background(.black)
                    s.drawImage(picture, 4, 4, w * 2, h * 2, across ? x + w : x, down ? y + h : y,
                                across ? -w : w, down ? -h : h)
                }
                let turned = try render { s in
                    s.background(.black)
                    s.translate(across ? 4 + w * 2 : 4, down ? 4 + h * 2 : 4)
                    s.scale(across ? -1 : 1, down ? -1 : 1)
                    s.drawImage(picture, 0, 0, w * 2, h * 2, x, y, w, h)
                }
                let plain = try render { s in
                    s.background(.black)
                    s.drawImage(picture, 4, 4, w * 2, h * 2, x, y, w, h)
                }
                var worst = 0, moved = 0
                for i in 0 ..< mirrored.bytes.count {
                    worst = max(worst, abs(Int(mirrored.bytes[i]) - Int(turned.bytes[i])))
                    moved = max(moved, abs(Int(mirrored.bytes[i]) - Int(plain.bytes[i])))
                }
                #expect(worst <= 1, "part \(part), across \(across), down \(down): off by \(worst)")
                // The part off the right edge is all gray but for its cut, which a
                // flip across moves and a flip down leaves.
                #expect(moved > 80 || (part.0 == 30 && !across), "part \(part), across \(across), came out unmirrored")
            }
        }
        // Nothing is drawn of a part with no width, or one that is no number.
        let drawer = Drawer()
        for width in [0, Double.nan] {
            drawer.drawImage(picture, in: Rectangle(x: 0, y: 0, width: 9, height: 9),
                             sourcePixels: Rectangle(x: 4, y: 4, width: width, height: 5))
        }
        #expect(drawer.batches.isEmpty)
    }

    // MARK: Light with no coverage

    /// A texture that holds light where it holds no coverage, as a kernel or a
    /// layer can leave one: the light adds, takes away, and compares under every
    /// blend mode as any light does, and a texel with neither changes nothing.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: BlendMode.allCases)
    func lightWithNoCoverageIsLight(_ mode: BlendMode) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let picture = Image(texture: try Self.lightTexture(on: device))
        // A ground darker than the light and one lighter, so that each mode that
        // compares the two, or stops at black, is seen on both sides.
        for ground in [60.0, 200.0] {
            let shown = try render { s in
                s.background(Color(white: ground / 255))
                s.blendMode(mode)
                s.drawImage(picture, 0, 0, 96, 48)
            }
            let d = linear(UInt8(ground)), light = 0.2
            let want: Double = switch mode {
            case .normal, .add: d + light
            case .subtract: max(0, d - light)
            case .multiply: d * light + d
            case .screen: d + light - d * light
            case .lightest: max(d, light)
            case .darkest: min(d, light + 1)
            }
            let got = linear(UInt8(shown.channel(0, 24, 24)))
            #expect(abs(got - want) < 0.012, "\(mode): the light comes out \(got), the blend says \(want)")
            #expect(abs(shown.channel(1, 24, 24) - Int(ground)) <= 1 || mode == .multiply)
            for c in 0 ..< 3 {
                #expect(abs(shown.channel(c, 60, 24) - Int(ground)) <= 1, "\(mode): a clear texel moved the ground to \(Self.rgb(shown, 60, 24))")
                // What a mode that darkens leaves under zero in a layer it covered
                // nothing of is nothing, whichever mode draws the layer.
                #expect(abs(shown.channel(c, 84, 24) - Int(ground)) <= 1, "\(mode): a texel below zero moved the ground to \(Self.rgb(shown, 84, 24))")
            }
        }
    }

    /// The same light out of a canvas left clear, whose coverage is raised to
    /// hold it, as it is for light past its coverage.
    @Test(.enabled(if: Snapshot.hasMetal))
    func lightWithNoCoverageSurvivesOnACanvasLeftClear() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let picture = Image(texture: try Self.lightTexture(on: device))
        let clear = try render { s in
            s.background(.clear)
            s.drawImage(picture, 0, 0, 96, 48)
        }
        let got = (0 ..< 4).map { clear.channel($0, 24, 24) }
        #expect(got[3] >= 50 && got[3] <= 53 && got[0] >= got[3] - 2, "a clear canvas holds \(got)")
        #expect((0 ..< 4).allSatisfy { clear.channel($0, 60, 24) == 0 && clear.channel($0, 84, 24) == 0 })
    }

    /// An HDR video has no alpha to say how much of a pixel is covered, so what a
    /// clear canvas holds goes into the file laid over black: light with no coverage
    /// at the brightness it is, and a half-clear white at half of white.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anHDRVideoOfAClearCanvasIsLaidOverBlack() throws {
        final class Faint: Sketch {
            var glow: Image!
            override var canvasSize: CanvasSize { .size(96, 48) }
            override var colorOutput: ColorOutput { .extended }
            override func draw() {
                background(.clear)
                drawImage(glow, 0, 0, 48, 48)
                noStroke(); fill(Color(white: 1, alpha: 0.5))
                drawRect(48, 0, 48, 48)
            }
        }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 2, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        texture.replace(region: MTLRegionMake2D(0, 0, 2, 1), mipmapLevel: 0,
                        withBytes: [0.125, 0.125, 0.125, 0, 0.5, 0.5, 0.5, 0] as [Float16], bytesPerRow: 16)
        let faint = Faint()
        faint.glow = Image(texture: texture)
        var nits: [Double] = []
        try OllinApp.renderFrames(faint, frames: 1, fps: 30, skipSeconds: 0, encoding: .pqRec2020) { frame, _ in
            for x in [6, 42, 72] {
                let pixel = frame.pixels.advanced(by: 24 * frame.bytesPerRow + x * 8).assumingMemoryBound(to: Float16.self)
                nits.append(Self.nits(Double(pixel[1])))
            }
        }
        for (got, want) in zip(nits, [0.125, 0.5, 0.5].map { $0 * 203 }) {
            #expect(abs(got - want) < want * 0.03, "the file holds \(nits) nits")
        }
    }

    /// The light of a PQ code value, in nits: the standard's own curve (SMPTE ST
    /// 2084), written out from its constants.
    private static func nits(_ code: Double) -> Double {
        let p = pow(code, 1 / 78.84375)
        return 10_000 * pow(max(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 1 / 0.1593017578125)
    }

    /// A color outside sRGB taken away from an empty layer leaves nothing, though it
    /// has channels of its own below zero, which taken away are above it.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [(0.0, 1.0, 0.0), (1, 0, 0), (0, 0, 1), (1, 1, 1)])
    func aWideColorTakenFromNothingLeavesNothing(red: Double, green: Double, blue: Double) throws {
        for ground in [Color.black, .white] {
            let shown = try render { s in
                s.background(ground)
                let layer = s.makeRenderTarget(width: 96, height: 48)
                s.withTarget(layer) {
                    s.blendMode(.subtract)
                    s.noStroke(); s.fill(Color(displayP3: red, green: green, blue: blue))
                    s.drawRect(0, 0, 48, 48)
                }
                s.drawImage(layer.image, 0, 0)
            }
            #expect(Self.rgb(shown, 24, 24) == Self.rgb(shown, 72, 24), "over \(ground.red) it leaves \(Self.rgb(shown, 24, 24))")
        }
        let clear = try render { s in
            s.background(.clear)
            s.blendMode(.subtract)
            s.noStroke(); s.fill(Color(displayP3: red, green: green, blue: blue))
            s.drawRect(0, 0, 48, 48)
        }
        #expect((0 ..< 4).allSatisfy { clear.channel($0, 24, 24) == 0 })
    }

    /// A scene drawn into a layer, and the layer onto the canvas.
    final class Layered: Sketch {
        var scene: (Sketch) -> Void = { _ in }
        var keepsItsPicture = false
        var trail: Feedback!
        override var canvasSize: CanvasSize { .size(96, 48) }
        override func setup() { trail = makeFeedback() }
        override func draw() {
            background(.black)
            if keepsItsPicture {
                withFeedback(trail) { _ in scene(self) }
                drawImage(trail.image, 0, 0)
            } else {
                let layer = makeRenderTarget()
                withTarget(layer) { scene(self) }
                drawImage(layer.image, 0, 0)
            }
        }
    }

    enum Surface: String, CaseIterable, CustomTestStringConvertible {
        case canvas, layer, feedbackLayer
        var testDescription: String { rawValue }
    }

    /// Under a depth of its own a texel with no coverage still hides nothing,
    /// whatever light it holds: on the canvas, and in a layer of either kind,
    /// which keeps a depth for marks placed at one as the canvas does.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: Surface.allCases)
    func aTexelWithNoCoverageHidesNothing(on surface: Surface) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let picture = Image(texture: try Self.lightTexture(on: device))
        func shown(_ scene: @escaping (Sketch) -> Void) throws -> Pixels {
            guard surface != .canvas else { return try render { scene($0) } }
            let layered = Layered()
            layered.scene = scene
            layered.keepsItsPicture = surface == .feedbackLayer
            return Pixels(try OllinApp.image(of: layered, frame: 0))
        }
        let light = try shown { s in
            s.background(.black)
            s.camera(.orthographic(eye: Vector3(0, 0, 100), height: 48))
            s.depth(0.2)
            s.drawImage(picture, 0, 0, 96, 48)
            s.depth(0.6)
            s.fill(.white); s.noStroke()
            s.drawRect(0, 0, 96, 48)
        }
        #expect(Self.rgb(light, 24, 24) == [255, 255, 255] && Self.rgb(light, 60, 24) == [255, 255, 255])
        // And one that covers hides, or the depth under test is not there.
        let solid = Image(width: 2, height: 2, color: .red)
        let hidden = try shown { s in
            s.background(.black)
            s.camera(.orthographic(eye: Vector3(0, 0, 100), height: 48))
            s.depth(0.2)
            s.drawImage(solid, 0, 0, 48, 48)
            s.depth(0.6)
            s.fill(.white); s.noStroke()
            s.drawRect(0, 0, 96, 48)
        }
        #expect(Self.rgb(hidden, 24, 24) == [255, 0, 0] && Self.rgb(hidden, 72, 24) == [255, 255, 255],
                "\(surface): a picture nearer than the white reads \(Self.rgb(hidden, 24, 24)), and the white beside it \(Self.rgb(hidden, 72, 24))")
    }

    /// Eight texels: four of red light with no coverage, two of nothing, and two
    /// below zero with no coverage.
    private static func lightTexture(on device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 8, height: 1, mipmapped: false)
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        let values: [Float16] = (0 ..< 8).flatMap { $0 < 4 ? [0.2, 0, 0, 0] : $0 < 6 ? [0, 0, 0, 0] : [-0.5, -0.5, -0.5, 0] as [Float16] }
        texture.replace(region: MTLRegionMake2D(0, 0, 8, 1), mipmapLevel: 0, withBytes: values, bytesPerRow: 64)
        return texture
    }

    // MARK: A picture on points of space

    /// A live texture stored from the bottom up stands upright wherever it is
    /// drawn: flat, on points of space, on a mesh by its own coordinates, and
    /// on one by a camera's.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aTextureStoredFromTheBottomUpStandsUprightInSpace() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm_srgb, width: 2, height: 2, mipmapped: false)
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        // Stored bottom row first: the picture is red over blue.
        texture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
                        withBytes: [0, 0, 255, 255, 0, 0, 255, 255, 255, 0, 0, 255, 255, 0, 0, 255] as [UInt8], bytesPerRow: 8)
        let feed = Image(texture: texture, flippedVertically: true)
        let camera = Camera3D.orthographic(eye: Vector3(0, 0, 100), height: 48)
        let card = Mesh(positions: [Vector3(-48, 24, 0), Vector3(48, 24, 0), Vector3(48, -24, 0), Vector3(-48, -24, 0)],
                        normals: [Vector3](repeating: .unitZ, count: 4),
                        indices: [0, 1, 2, 0, 2, 3], uvs: [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)])
        let square = Camera3D.orthographic(eye: Vector3(0, 0, 100), height: 96)
        let draws: [(String, (Scene) -> Void)] = [
            ("flat", { $0.drawImage(feed, 0, 0, 96, 48) }),
            ("points of space", { s in
                s.camera(camera)
                s.drawImage(feed, topLeft: card.positions[0], topRight: card.positions[1],
                            bottomRight: card.positions[2], bottomLeft: card.positions[3])
            }),
            ("its own coordinates", { s in s.camera(camera); s.painted(with: feed) { s.drawMesh(card) } }),
            ("a camera's", { s in s.camera(camera); s.painted(with: feed, from: square) { s.drawMesh(card) } }),
        ]
        for (name, draw) in draws {
            let shown = try render { s in s.background(.black); draw(s) }
            #expect(Self.rgb(shown, 48, 3)[0] > 200 && Self.rgb(shown, 48, 3)[2] < 100, "\(name): the top is \(Self.rgb(shown, 48, 3))")
            #expect(Self.rgb(shown, 48, 44)[2] > 200 && Self.rgb(shown, 48, 44)[0] < 100, "\(name): the foot is \(Self.rgb(shown, 48, 44))")
        }
    }

    /// A sheet that faces the camera squarely is the picture drawn flat in its
    /// place, its turned edge included: every step between the sheet and the
    /// ground that the flat one has, at the same pixels.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSheetFacingTheCameraIsThePictureDrawnFlat() throws {
        let picture = try ImageSquaresTests.sheet(40, 40, x: 10, y: 6)
        let size = CanvasSize.square(160)
        let turn = 0.31, side = 100.0
        for mode in ImageSampling.allCases {
            let flat = try render(size) { s in
                s.background(.black)
                s.imageSampling(mode)
                s.translate(80, 80); s.rotate(turn)
                s.drawImage(picture, center: .zero, width: side, height: side)
            }
            let laid = try render(size) { s in
                s.background(.black)
                s.imageSampling(mode)
                s.camera(.orthographic(eye: Vector3(0, 0, 100), height: 160))
                func corner(_ x: Double, _ y: Double) -> Vector3 {
                    Vector3(x * cos(turn) - y * sin(turn), -(x * sin(turn) + y * cos(turn)), 0) * (side / 2)
                }
                s.drawImage(picture, topLeft: corner(-1, -1), topRight: corner(1, -1),
                            bottomRight: corner(1, 1), bottomLeft: corner(-1, 1))
            }
            func soft(_ p: Pixels) -> Int {
                // Along the outside edge: darker than the gray the sheet's border is, and not black.
                (0 ..< 160 * 160).filter { let v = p.gray($0 % 160, $0 / 160); return v > 4 && v < 86 && p.channel(1, $0 % 160, $0 / 160) == v }.count
            }
            var differing = 0
            for i in 0 ..< flat.bytes.count where abs(Int(flat.bytes[i]) - Int(laid.bytes[i])) > 2 { differing += 1 }
            #expect(soft(flat) > 150 && abs(soft(flat) - soft(laid)) < 12, "\(mode): \(soft(flat)) soft pixels flat, \(soft(laid)) laid")
            #expect(differing < 160, "\(mode): \(differing) of \(flat.bytes.count) bytes differ")
        }
    }

    /// Sheets of one picture in a row are one run, and a change of how it is read
    /// between two of them starts another.
    @Test func aChangeOfSamplingEndsARunOfSheets() {
        let picture = Image(width: 4, height: 4, color: .red)
        let scene = Scene()
        scene.setCanvasSize(width: 96, height: 48)
        scene.body = { s in
            s.camera(.orthographic(eye: Vector3(0, 0, 100), height: 48))
            @MainActor func sheet(_ x: Double) {
                s.drawImage(picture, topLeft: Vector3(x, 5, 0), topRight: Vector3(x + 9, 5, 0),
                            bottomRight: Vector3(x + 9, -5, 0), bottomLeft: Vector3(x, -5, 0))
            }
            sheet(-40); sheet(-30)
            s.imageSampling(.nearest)
            sheet(-20); sheet(-10)
            s.imageSampling(.linear)
            sheet(0)
        }
        scene.advance(time: 0, deltaTime: 1.0 / 60, frameRate: 60)
        scene.performDraw()
        #expect(scene.drawer.batches.map(\.imageSamplesNearest) == [false, true, false])
    }

    /// Two pictures that share an edge, turned as one, cover every pixel of it
    /// between them: white beside white over black has no dark line. A coverage
    /// worked out for each picture apart leaves a quarter of the ground there.
    @Test(.enabled(if: Snapshot.hasMetal), arguments: [0.02, 0.31, 0.785])
    func twoTurnedPicturesMeetWithNoLine(turn: Double) throws {
        // Two pictures and not one drawn twice, so that each is a draw of its own.
        let white = Image(width: 20, height: 20, color: .white), other = Image(width: 20, height: 20, color: .white)
        let shown = try render(.square(160)) { s in
            s.background(.black)
            s.translate(80, 80); s.rotate(turn)
            s.drawImage(white, -60, -40, 60, 80)
            s.drawImage(other, 0, -40, 60, 80)
            #expect(s.drawer.batches.count == 2)
        }
        var darkest = 255
        for y in 0 ..< 160 {
            for x in 0 ..< 160 {
                // Well inside the two together, the shared edge among it.
                let dx = Double(x) + 0.5 - 80, dy = Double(y) + 0.5 - 80
                let across = dx * cos(turn) + dy * sin(turn), down = dy * cos(turn) - dx * sin(turn)
                if abs(across) < 56, abs(down) < 36 { darkest = min(darkest, shown.gray(x, y)) }
            }
        }
        #expect(darkest == 255, "the shared edge reads down to \(darkest)")
    }

    /// Stripes that run away from the camera stay stripes far down the sheet,
    /// held against the same view drawn eight times as large and averaged in
    /// light: a pixel there covers a long thin strip of the picture, and a read
    /// that took the strip's length for its width as well would blur the stripes
    /// into one gray.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSheetRunningAwayKeepsItsDetail() throws {
        let stripes = try Image(width: 512, height: 512, straightRGBA: (0 ..< 512 * 512).flatMap { i -> [UInt8] in
            let v: UInt8 = i % 512 / 16 % 2 == 0 ? 255 : 0
            return [v, v, v, 255]
        })
        func view(_ scale: Int) throws -> Pixels {
            try render(.size(96 * scale, 64 * scale)) { s in
                s.background(.black)
                s.camera(.perspective(eye: Vector3(0, 0.35, 0), target: Vector3(0, 0, -4), fieldOfView: 0.9, far: 200))
                s.drawImage(stripes, topLeft: Vector3(-3, 0, -14), topRight: Vector3(3, 0, -14),
                            bottomRight: Vector3(3, 0, -0.4), bottomLeft: Vector3(-3, 0, -0.4))
            }
        }
        let small = try view(1), large = try view(8)
        func contrast(_ value: (Int) -> Double) -> Double {
            let row = (36 ..< 60).map(value)
            let mean = row.reduce(0, +) / Double(row.count)
            return (row.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(row.count)).squareRoot()
        }
        var told = 0
        for y in 0 ..< 64 {
            let truth = contrast { x in
                var sum = 0.0
                for j in 0 ..< 8 { for i in 0 ..< 8 { sum += linear(UInt8(large.gray(x * 8 + i, y * 8 + j))) } }
                return sum / 64
            }
            guard truth > 0.25 else { continue }
            told += 1
            let got = contrast { linear(UInt8(small.gray($0, y))) }
            #expect(got > 0.7 * truth, "row \(y): the stripes' contrast is \(got), and \(truth) in the view itself")
        }
        #expect(told > 10, "only \(told) rows hold stripes to judge")
    }
}
