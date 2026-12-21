@testable import Ollin
import CoreGraphics
import Foundation
import Metal
import MetalKit
import QuartzCore
import Testing

/// A canvas that is kept between frames (`noClear()`) is the frame any other
/// canvas draws, with one difference: its canvas pass starts from what the
/// frames before left. So a kept canvas that paints its background every frame
/// shows the picture an ordinary canvas shows, whatever the frame holds: a
/// layer of any kind, a solid behind another, a shadow, more lights than a
/// fragment carries. And what a frame lays through a layer joins the pile as
/// what it lays directly does.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct KeptCanvasFrameTests {
    typealias Probe = EffectInvariantTests.Probe
    typealias Frame = EffectInvariantTests.Frame

    /// What a frame can hold. Each is drawn by `draw` on a 96-pixel canvas.
    enum Scene: String, CaseIterable, CustomTestStringConvertible {
        case marks, layer, filteredLayer, combinedLayers, pattern
        case feedbackLayer, accumulator, field
        case solids, shadow, manyLights, haze, lens, motionBlur, sky, fog, field3D
        var testDescription: String { rawValue }

        /// The scenes built around one step of the frame, which `draw` leaves
        /// out when asked for the scene plain.
        static let withAStep: [Scene] = [.shadow, .manyLights, .haze, .lens, .motionBlur, .sky, .fog]
    }

    static func mark(_ s: Sketch) {
        s.noStroke()
        s.fill(Color(red: 1, green: 0.5, blue: 0.2))
        s.drawCircle(48, 48, 22)
        s.fill(.white)
        s.drawRect(8, 8, 20, 12)
    }

    static func prepare(_ scene: Scene, _ s: Probe) {
        switch scene {
        case .feedbackLayer: s.feedback = s.makeFeedback()
        case .accumulator: s.accumulator = s.makeAccumulator()
        case .field: s.field = s.makeSimField(LayerDepthTests.showsItsMarks)
        default: break
        }
    }

    /// `plain` leaves out the step a scene is built around (its shadow, its
    /// lights past the eighth, its haze, its lens, its blur, its sky, its fog)
    /// and draws the rest.
    static func draw(_ scene: Scene, _ s: Probe, plain: Bool = false) {
        s.background(.black)
        switch scene {
        case .marks:
            mark(s)
        case .layer:
            let layer = s.makeRenderTarget()
            s.withTarget(layer) { mark(s) }
            s.drawImage(layer.image, 0, 0)
        case .filteredLayer:
            let layer = s.makeRenderTarget()
            s.withTarget(layer) { mark(s) }
            s.drawImage(layer.filtered(.gaussianBlur(radius: 2)).image, 0, 0)
        case .combinedLayers:
            let base = s.makeRenderTarget(), other = s.makeRenderTarget()
            s.withTarget(base) { mark(s) }
            s.withTarget(other) { s.noStroke(); s.fill(.white); s.drawRect(40, 0, 56, 96) }
            s.drawImage(base.combined(with: other, .mix(amount: 0.5)).image, 0, 0)
        case .pattern:
            s.drawImage(s.generate(.noise(scale: 3)).image, 0, 0)
        case .feedbackLayer:
            s.withFeedback(s.feedback!) { previous in
                s.tint(Color(white: 1, alpha: 0.5))
                s.drawImage(previous, 2, 0)
                s.noTint()
                mark(s)
            }
            s.drawImage(s.feedback!.image, 0, 0)
        case .accumulator:
            s.withAccumulator(s.accumulator!) { mark(s) }
            s.drawImage(s.accumulator!.image, 0, 0)
        case .field:
            s.withField(s.field!) { mark(s) }
            s.drawImage(s.field!.image, 0, 0)
        case .solids:
            LayerDepthTests.twoBoxes(s)
        case .shadow:
            s.perspective(eye: Vector3(3, 4, 5), target: .zero)
            s.directionalLight(.white, direction: Vector3(0.4, -1, -0.3), intensity: 1.5, castsShadow: true)
            if !plain { s.castShadows() }
            s.noStroke()
            s.fill(Color(white: 0.8))
            s.withState { s.translate(0, -0.6, 0); s.drawBox(width: 6, height: 0.2, depth: 6) }
            s.fill(Color(red: 0.9, green: 0.3, blue: 0.2))
            s.withState { s.translate(0, 0.4, 0); s.drawBox(size: 1) }
        case .manyLights:
            s.perspective(eye: Vector3(0, 2, 5), target: .zero)
            s.noStroke()
            for i in 0 ..< (plain ? 8 : 14) {
                let a = Double(i) / 14 * .tau
                s.pointLight(Color(hue: Double(i) / 14, saturation: 0.8, brightness: 1),
                             at: Vector3(cos(a) * 2.5, 1.2, sin(a) * 2.5), intensity: 1, reach: 4)
            }
            s.fill(Color(white: 0.8))
            s.withState { s.translate(0, -0.6, 0); s.drawBox(width: 7, height: 0.2, depth: 7) }
            s.drawSphere(radius: 0.8)
        case .haze:
            s.fill(Color(white: 0.3))
            s.noStroke()
            s.drawRect(0, 60, 96, 36)
            if !plain { LayerDepthTests.haze(s) }
        case .lens:
            var camera = Camera3D.perspective(eye: Vector3(0, 0, 6), target: .zero)
            camera.aperture = 0.4
            camera.focusDistance = 5
            s.camera(camera)
            if !plain { s.depthOfField() }
            s.noLights()
            s.noStroke()
            s.fill(Color(red: 1, green: 0.2, blue: 0.1))
            s.withState { s.translate(-0.8, 0, 1); s.drawBox(size: 1) }
            s.fill(Color(red: 0.1, green: 0.3, blue: 1))
            s.withState { s.translate(1.2, 0, -6); s.drawBox(size: 2.5) }
        case .motionBlur:
            s.perspective(eye: Vector3(sin(Double(s.frameCount) * 0.4) * 2.5, 0, 6), target: .zero)
            if !plain { s.motionBlur(shutter: 1) }
            s.noLights()
            s.noStroke()
            s.fill(Color(red: 1, green: 0.8, blue: 0.2))
            s.drawBox(size: 1.6)
        case .sky:
            s.perspective(eye: Vector3(0, 1, 5), target: .zero)
            s.environment(plain ? Environment.sky().lightingOnly() : .sky())
            s.noStroke()
            s.fill(Color(white: 0.8))
            s.drawSphere(radius: 1)
        case .fog:
            s.perspective(eye: Vector3(0, 1, 6), target: .zero)
            if !plain { s.fog(.white, density: 0.25) }
            s.noLights()
            s.noStroke()
            s.fill(Color(red: 0.9, green: 0.2, blue: 0.1))
            s.withState { s.translate(0, 0, -4); s.drawBox(size: 3) }
        case .field3D:
            // At this tier the field is marched in a pass of its own at half
            // size and laid onto the canvas by one more draw.
            s.perspective(eye: Vector3(0, 0, 5), target: .zero)
            s.raymarchQuality(.performance)
            s.drawSDF3D(SDF3D.sphere(radius: 1.2).colored(Color(red: 0.2, green: 0.8, blue: 0.9)))
        }
    }

    private func frame(_ scene: Scene, kept: Bool, at index: Int, plain: Bool = false,
                       halfFloat: Bool = false) throws -> Frame {
        let probe = Probe()
        probe.holds = false
        probe.prepare = { s in
            if kept { halfFloat ? s.noClear(precision: .float16) : s.noClear() }
            Self.prepare(scene, s)
        }
        probe.body = { s in Self.draw(scene, s, plain: plain) }
        return try EffectInvariantTests.render(probe, frame: index)
    }

    /// A kept canvas that paints its background every frame is an ordinary
    /// canvas, on the first frame and on a later one.
    @Test(arguments: Scene.allCases)
    func aKeptCanvasThatPaintsItsBackgroundIsAnOrdinaryOne(_ scene: Scene) throws {
        for index in [0, 2] {
            let ordinary = try frame(scene, kept: false, at: index)
            let kept = try frame(scene, kept: true, at: index)
            // The scene draws something, or the two would agree on nothing.
            var lit = 0
            for y in 0 ..< ordinary.height {
                for x in 0 ..< ordinary.width where ordinary.value(x, y, 0) + ordinary.value(x, y, 1) > 0.05 { lit += 1 }
            }
            #expect(lit > 200, "\(scene), frame \(index): the ordinary canvas drew \(lit) lit pixels")
            let worst = kept.worst(against: ordinary)
            #expect(worst.by < 0.004,
                    "\(scene), frame \(index): the kept canvas is \(worst.by) off at (\(worst.x), \(worst.y)), channel \(worst.channel)")
        }
        // And kept in half float, where every pipeline is the canvas's own.
        let ordinary = try frame(scene, kept: false, at: 0)
        let half = try frame(scene, kept: true, at: 0, halfFloat: true)
        let worst = half.worst(against: ordinary)
        #expect(worst.by < 0.004, "\(scene), kept in half float: \(worst.by) off at (\(worst.x), \(worst.y))")
    }

    /// The step a scene is built around shows on a kept canvas: with it, the
    /// picture is not the picture without it. Beside the test above, which
    /// two frames that both lacked the step would pass.
    @Test(arguments: Scene.withAStep)
    func theStepASceneIsBuiltAroundShowsOnAKeptCanvas(_ scene: Scene) throws {
        let with = try frame(scene, kept: true, at: 2)
        let without = try frame(scene, kept: true, at: 2, plain: true)
        let moved = with.worst(against: without)
        #expect(moved.by > 0.05, "\(scene): its step moves the kept canvas by \(moved.by) at most")
    }

    private func square(_ s: Sketch, _ column: Int) {
        s.noStroke(); s.fill(.white); s.drawRect(Double(column) * 8, 0, 8, 8)
    }

    private func cell(_ f: Frame, _ column: Int) -> Double { f.value(column * 8 + 4, 4, 0) }

    /// Each frame lays one square through a layer. The pile holds them all.
    @Test func whatAFrameLaysThroughALayerJoinsThePile() throws {
        for kind in 0 ..< 3 {
            let probe = Probe()
            probe.holds = false
            probe.side = 32
            var tick = 0
            probe.prepare = { s in
                s.noClear()
                s.feedback = s.makeFeedback()
            }
            probe.body = { s in
                if tick == 0 { s.background(.black) }
                switch kind {
                case 0:
                    let layer = s.makeRenderTarget()
                    s.withTarget(layer) { self.square(s, tick) }
                    s.drawImage(layer.image, 0, 0)
                case 1:
                    s.withFeedback(s.feedback!) { _ in self.square(s, tick) }
                    s.drawImage(s.feedback!.image, 0, 0)
                default:
                    let layer = s.makeRenderTarget()
                    s.withTarget(layer) { self.square(s, tick) }
                    // A stop down: the filter's own result, half the light.
                    s.drawImage(layer.filtered(.exposure(stops: -1)).image, 0, 0)
                }
                tick += 1
            }
            let f = try EffectInvariantTests.render(probe, frame: 2)
            let cells = (0 ..< 4).map { cell(f, $0) }
            let name = ["a layer", "a feedback layer", "a filtered layer"][kind]
            let want = kind == 2 ? 0.5 : 1.0
            for column in 0 ..< 3 {
                #expect(abs(cells[column] - want) < 0.02,
                        "\(name): the square of frame \(column) reads \(cells[column]) on the pile, wanted \(want)")
            }
            #expect(cells[3] < 0.02, "\(name): a column no frame drew reads \(cells[3])")
        }
    }

    /// A layer made before `noClear()` is called shows what this frame drew
    /// into it, as it did while the canvas was cleared.
    @Test func aLayerKeptFromBeforeShowsThisFrame() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var tick = 0
        probe.prepare = { s in
            s.layer = s.makeRenderTarget()
            s.feedback = s.makeFeedback(scale: 0.25)
        }
        probe.body = { s in
            // A feedback layer carries from frame to frame, so an export renders
            // every frame on the way and the layer does hold the frame before's
            // square when the canvas starts being kept.
            s.withFeedback(s.feedback!) { _ in }
            if tick == 2 { s.noClear() }
            s.background(.black)
            s.withTarget(s.layer!) { self.square(s, tick == 2 ? 3 : tick) }
            s.drawImage(s.layer!.image, 0, 0)
            tick += 1
        }
        let f = try EffectInvariantTests.render(probe, frame: 2)
        let cells = (0 ..< 4).map { cell(f, $0) }
        #expect(cells[3] > 0.98, "this frame's square reads \(cells[3])")
        #expect(cells[1] < 0.02, "the square of the frame before reads \(cells[1])")
    }

    /// What is laid over the finished frame is shown and never kept: a volume
    /// drawn on one frame of a kept canvas is on that frame's picture and gone
    /// from the next, where a shape drawn beside it stays.
    @Test func aVolumeOnAKeptCanvasIsShownAndNotKept() throws {
        func frame(_ index: Int) throws -> Frame {
            let probe = Probe()
            probe.holds = false
            probe.side = 32
            var tick = 0
            probe.prepare = { s in s.noClear() }
            probe.body = { s in
                if tick == 0 {
                    s.background(.black)
                    self.square(s, 0)
                    LayerDepthTests.haze(s)
                }
                tick += 1
            }
            return try EffectInvariantTests.render(probe, frame: index)
        }
        let first = try frame(0), second = try frame(1)
        #expect(first.value(16, 16, 1) > 0.2, "the haze reads \(first.value(16, 16, 1)) on the frame that drew it")
        #expect(second.value(16, 16, 1) < 0.02, "the haze reads \(second.value(16, 16, 1)) on the frame after")
        #expect(cell(first, 0) > 0.98 && cell(second, 0) > 0.98, "the square stays on the pile")
    }

    /// The steps that rebuild a frame drawn whole every time do nothing on a
    /// kept canvas, which is drawn once and added to, and each says so: a
    /// frame drawn once more under a moved sample would lay its ink again.
    @Test(arguments: ["temporalAntialiasing()", "temporalUpscaling()"])
    func aStepThatRebuildsTheFrameStandsDownOnAKeptCanvas(_ call: String) throws {
        func frame(asking: Bool) throws -> (Frame, Set<String>) {
            let probe = Probe()
            probe.holds = false
            probe.side = 32
            var tick = 0
            probe.prepare = { s in s.noClear() }
            probe.body = { s in
                if tick == 0 { s.background(.clear) }
                s.perspective(eye: Vector3(0, 0, 6), target: .zero)
                if asking {
                    if call == "temporalAntialiasing()" { s.temporalAntialiasing() } else { s.temporalUpscaling() }
                }
                s.noLights()
                s.noStroke()
                s.fill(Color(white: 1, alpha: 0.25))
                s.drawBox(size: 2)
                tick += 1
            }
            let f = try EffectInvariantTests.render(probe, frame: 1)
            return (f, probe.drawer.drawerNotes)
        }
        let (plain, _) = try frame(asking: false)
        let (asked, notes) = try frame(asking: true)
        // Two frames of a quarter-covering box leave 1 - 0.75 * 0.75.
        #expect(abs(plain.value(16, 16, 3) - 0.4375) < 0.01, "two coats read \(plain.value(16, 16, 3))")
        let worst = asked.worst(against: plain)
        #expect(worst.by < 0.004, "\(call) moved a kept canvas by \(worst.by) at (\(worst.x), \(worst.y))")
        #expect(notes.contains { $0.contains(call) && $0.contains("noClear") },
                "no note names \(call) on a kept canvas: \(notes)")
    }

    /// A path-traced export of a kept canvas is drawn by the ordinary renderer,
    /// and says so.
    @Test func aTraceLeavesAKeptCanvasToTheOrdinaryRenderer() throws {
        func image(traced: Bool) throws -> ([UInt8], Set<String>) {
            let probe = Probe()
            probe.side = 48
            probe.prepare = { s in s.noClear() }
            probe.body = { s in Self.draw(.shadow, s) }
            let renderer = try OllinApp.headlessRenderer(for: probe)
            OllinApp.isRenderingHeadless = true
            defer { OllinApp.isRenderingHeadless = false }
            if traced { renderer.pathTracing = PathTracing(samplesPerPixel: 4, maxDepth: 2) }
            let image = try #require(try OllinApp.renderImage(of: probe, frame: 0, fps: 60, renderer: renderer))
            return (pixels(of: image), probe.drawer.drawerNotes)
        }
        let (plain, _) = try image(traced: false)
        let (asked, notes) = try image(traced: true)
        #expect(plain.contains { $0 > 100 }, "the scene drew nothing")
        #expect(asked == plain, "a trace was asked for and the kept canvas moved")
        #expect(notes.contains { $0.contains("--path-traced") && $0.contains("noClear") },
                "no note names the trace on a kept canvas: \(notes)")
    }

    // MARK: The window

    /// One square a frame through a layer, onto a kept canvas.
    final class LayeredPile: Sketch {
        override var canvasSize: CanvasSize { .square(64) }
        override func setup() { noClear() }
        override func draw() {
            if frameCount == 1 { background(.black) }
            let layer = makeRenderTarget()
            withTarget(layer) {
                noStroke(); fill(.white)
                drawRect(Double(frameCount - 1) * 16, 0, 16, 16)
            }
            drawImage(layer.image, 0, 0)
        }
    }

    final class Sink: SketchExtension {
        var images: [CGImage] = []
        var wantsRenderedFrame: Bool { true }
        func frameRendered(_ sketch: Sketch, image: CGImage) { images.append(image) }
    }

    /// The window fills a kept canvas's layers as an export does.
    @Test func theWindowFillsAKeptCanvasLayers() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let sketch = LayeredPile()
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), device: device)
        view.drawableSize = CGSize(width: 64, height: 64)
        view.colorPixelFormat = sketch.colorOutput.drawablePixelFormat
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        sketch.setCanvasSize(width: 64, height: 64)
        let sink = Sink()
        sketch.extend(sink)
        let runner = SketchRunner(sketch: sketch, view: view, device: device)
        for _ in 0 ..< 3 { runner.draw(in: view) }
        // The runner is held through the wait: a frame is delivered through it,
        // and nothing after the last draw would otherwise keep it.
        withExtendedLifetime(runner) {
            let deadline = CACurrentMediaTime() + 10
            while sink.images.count < 3 {
                if CACurrentMediaTime() > deadline { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
        }
        let last = try #require(sink.images.count == 3 ? sink.images.last : nil)
        let bytes = pixels(of: last)
        func brightness(_ column: Int) -> Int { Int(bytes[(8 * last.width + column * 16 + 8) * 4 + 1]) }
        for column in 0 ..< 3 {
            #expect(brightness(column) > 240, "the square of frame \(column + 1) reads \(brightness(column)) in the window")
        }
        #expect(brightness(3) < 10, "a column no frame drew reads \(brightness(3))")
    }
}

/// A solid nearer the camera covers one farther from it, whichever was drawn
/// first, on every surface a frame draws solids into.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct LayerDepthTests {
    typealias Probe = EffectInvariantTests.Probe

    enum Surface: String, CaseIterable, CustomTestStringConvertible {
        case canvas, layer, feedbackLayer, accumulator, field, keptCanvas
        var testDescription: String { rawValue }
    }

    /// A red box near the camera, drawn first, and a wider blue one behind it,
    /// which shows around the red.
    static func twoBoxes(_ s: Sketch) {
        s.perspective(eye: Vector3(0, 0, 6), target: .zero)
        s.noLights()
        s.noStroke()
        s.fill(Color(red: 1, green: 0, blue: 0))
        s.withState { s.translate(0, 0, 1); s.drawBox(size: 1.5) }
        s.fill(Color(red: 0, green: 0, blue: 1))
        s.withState { s.translate(0, 0, -1); s.drawBox(width: 4, height: 1.5, depth: 1.5) }
    }

    @Test(arguments: Surface.allCases)
    func aNearSolidCoversAFarOneDrawnAfterIt(_ surface: Surface) throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        probe.prepare = { s in
            s.feedback = s.makeFeedback()
            s.accumulator = s.makeAccumulator()
            s.field = s.makeSimField(Self.showsItsMarks)
            if surface == .keptCanvas { s.noClear() }
        }
        probe.body = { s in
            s.background(.black)
            switch surface {
            case .canvas, .keptCanvas:
                Self.twoBoxes(s)
            case .layer:
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { Self.twoBoxes(s) }
                s.drawImage(layer.image, 0, 0)
            case .feedbackLayer:
                s.withFeedback(s.feedback!) { _ in Self.twoBoxes(s) }
                s.drawImage(s.feedback!.image, 0, 0)
            case .accumulator:
                s.accumulator!.reset()
                s.withAccumulator(s.accumulator!) { Self.twoBoxes(s) }
                s.drawImage(s.accumulator!.image, 0, 0)
            case .field:
                s.withField(s.field!) { Self.twoBoxes(s) }
                s.drawImage(s.field!.image, 0, 0)
            }
        }
        let frame = try EffectInvariantTests.render(probe, frame: 1)
        let center = frame.at(16, 16)
        #expect(center.x > 0.9 && center.z < 0.1,
                "\(surface): the center reads red \(center.x), blue \(center.z); the near box is red")
        // The far box is in the picture, beside the near one.
        var blue = 0
        for x in 0 ..< 32 where frame.value(x, 16, 2) > 0.9 && frame.value(x, 16, 0) < 0.1 { blue += 1 }
        #expect(blue >= 4, "\(surface): \(blue) pixels of the far box show on the middle row")
    }

    /// A 2D mark placed at a depth is tested in a layer as on the canvas, with
    /// no solid in the layer: a red square nearer than a blue one drawn after
    /// it stays in front. `route` is how the depth and the camera reach the
    /// marks: set in order, by a world point, restored by `withState`, or with
    /// the camera set last.
    @Test(arguments: Surface.allCases, ["inOrder", "byAWorldPoint", "restored", "cameraLast"])
    func aMarkPlacedAtADepthIsTestedThere(_ surface: Surface, _ route: String) throws {
        @MainActor func marks(_ s: Sketch) {
            let camera = Camera3D.perspective(eye: Vector3(0, 0, 6), target: .zero)
            func red() { s.fill(Color(red: 1, green: 0, blue: 0)); s.drawRect(8, 8, 16, 16) }
            func blue() { s.fill(Color(red: 0, green: 0, blue: 1)); s.drawRect(8, 8, 16, 16) }
            s.noStroke()
            switch route {
            case "byAWorldPoint":
                s.camera(camera)
                s.depth(at: Vector3(0, 0, 2)); red()
                s.depth(at: Vector3(0, 0, -2)); blue()
            case "restored":
                // Both depths and the camera reach their marks by a state put back.
                s.depth(0.8)
                s.withState {
                    s.depth(0.2)
                    s.withState { s.noDepth(); s.camera(camera) }
                    red()
                }
                blue()
            case "cameraLast":
                s.depth(0.2); red()
                s.depth(0.8); blue()
                s.camera(camera)
            default:
                s.camera(camera)
                s.depth(0.2); red()
                s.depth(0.8); blue()
            }
            s.noDepth()
        }
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        probe.prepare = { s in
            s.feedback = s.makeFeedback()
            s.accumulator = s.makeAccumulator()
            s.field = s.makeSimField(Self.showsItsMarks)
            if surface == .keptCanvas { s.noClear() }
        }
        probe.body = { s in
            s.background(.black)
            switch surface {
            case .canvas, .keptCanvas:
                marks(s)
            case .layer:
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { marks(s) }
                s.drawImage(layer.image, 0, 0)
            case .feedbackLayer:
                s.withFeedback(s.feedback!) { _ in marks(s) }
                s.drawImage(s.feedback!.image, 0, 0)
            case .accumulator:
                s.accumulator!.reset()
                s.withAccumulator(s.accumulator!) { marks(s) }
                s.drawImage(s.accumulator!.image, 0, 0)
            case .field:
                s.withField(s.field!) { marks(s) }
                s.drawImage(s.field!.image, 0, 0)
            }
        }
        let center = try EffectInvariantTests.render(probe, frame: 1).at(16, 16)
        #expect(center.x > 0.9 && center.z < 0.1,
                "\(surface), \(route): the center reads red \(center.x), blue \(center.z); the red square is nearer")
    }

    /// A solid in a layer stands in the frame's shadows as one on the canvas
    /// does, under the lights the frame set outside the layer's block: the
    /// scene through a layer is the scene drawn directly.
    @Test func aSolidInALayerCastsAndReceivesTheFramesShadows() throws {
        func frame(layered: Bool, shadows: Bool) throws -> EffectInvariantTests.Frame {
            try EffectInvariantTests.render { s in
                s.background(.black)
                s.perspective(eye: Vector3(3, 4, 5), target: .zero)
                s.directionalLight(.white, direction: Vector3(0.4, -1, -0.3), intensity: 1.5, castsShadow: true)
                if shadows { s.castShadows() }
                @MainActor func solids() {
                    s.noStroke()
                    s.fill(Color(white: 0.8))
                    s.withState { s.translate(0, -0.6, 0); s.drawBox(width: 6, height: 0.2, depth: 6) }
                    s.fill(Color(red: 0.9, green: 0.3, blue: 0.2))
                    s.withState { s.translate(0, 0.4, 0); s.drawBox(size: 1) }
                }
                guard layered else { return solids() }
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { solids() }
                s.drawImage(layer.image, 0, 0)
            }
        }
        let direct = try frame(layered: false, shadows: true)
        let layered = try frame(layered: true, shadows: true)
        let unshadowed = try frame(layered: true, shadows: false)
        let cast = layered.worst(against: unshadowed)
        #expect(cast.by > 0.5, "the shadow darkens the layer's floor by \(cast.by) at most")
        let off = layered.worst(against: direct)
        #expect(off.by < 0.01, "the layer is \(off.by) off the canvas at (\(off.x), \(off.y))")
    }

    /// A block of glowing haze in front of the camera.
    static func haze(_ s: Sketch) {
        s.perspective(eye: Vector3(0, 0, 4), target: .zero)
        s.noStroke()
        s.drawVolume(Volume(width: 8, height: 8, depth: 8, repeating: 1), size: 1.6,
                     medium: Medium(density: 1.5, color: .white, glow: Color(red: 0.2, green: 1, blue: 0.3),
                                    glowIntensity: 2))
    }

    /// A volume shows in a feedback layer and an accumulator as it does in a
    /// plain layer: each is drawn by the same step.
    @Test func aVolumeShowsInEveryLayerThatTakesDrawing() throws {
        func center(_ surface: Surface) throws -> SIMD4<Double> {
            let probe = Probe()
            probe.holds = false
            probe.side = 32
            probe.prepare = { s in
                s.feedback = s.makeFeedback()
                s.accumulator = s.makeAccumulator()
                s.field = s.makeSimField(Self.showsItsMarks)
            }
            probe.body = { s in
                s.background(.black)
                switch surface {
                case .feedbackLayer:
                    s.withFeedback(s.feedback!) { _ in Self.haze(s) }
                    s.drawImage(s.feedback!.image, 0, 0)
                case .accumulator:
                    s.accumulator!.reset()
                    s.withAccumulator(s.accumulator!) { Self.haze(s) }
                    s.drawImage(s.accumulator!.image, 0, 0)
                case .field:
                    s.withField(s.field!) { Self.haze(s) }
                    s.drawImage(s.field!.image, 0, 0)
                default:
                    let layer = s.makeRenderTarget()
                    s.withTarget(layer) { Self.haze(s) }
                    s.drawImage(layer.image, 0, 0)
                }
            }
            return try EffectInvariantTests.render(probe, frame: 1).at(16, 16)
        }
        let plain = try center(.layer)
        #expect(plain.y > 0.2, "the haze in a plain layer reads green \(plain.y)")
        for surface in [Surface.feedbackLayer, .accumulator] {
            let got = try center(surface)
            #expect(abs(got.y - plain.y) < 0.01 && abs(got.x - plain.x) < 0.01,
                    "\(surface): the haze reads \(got), and \(plain) in a plain layer")
        }
        // A field takes the haze as a mark: the cells it covers hold its color.
        let field = try center(.field)
        #expect(field.y > 0.2, "the haze drawn onto a field reads green \(field.y)")
    }

    /// A field that shows the marks drawn onto it: a cell takes the color of a
    /// mark that covers it and keeps what it holds otherwise.
    static let showsItsMarks = Sim.shader(
        Shader("""
            float4 shade(float2 uv, ShaderInfo info) { return cell(info); }
            """),
        inject: Shader("""
            float4 shade(float2 uv, ShaderInfo info) {
                float4 drawn = mark(info);
                return drawn.a > 0.01 ? float4(drawn.rgb / drawn.a, 1.0) : cell(info);
            }
            """))
}
