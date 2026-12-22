@testable import Ollin
import CoreGraphics
import Foundation
import Metal
import Testing

/// What a layer holds belongs to the frame that drew it. A handle kept from
/// an earlier frame shows the frame before or nothing, never storage another
/// layer has since been given; what a layer needs for its pass (a depth, a
/// stencil, normals) is asked again each frame, and its depth is this
/// frame's or none; an accumulator reset on a frame that adds no pass is
/// empty on that frame; layers that draw each other, a layer that draws
/// itself, and a slit scan over the whole frame are each a picture carried
/// from frame to frame, so a still and a sequence show the same thing; and
/// an export that holds a frame holds the one the sketch stopped on.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct LayerFrameStateTests {
    typealias Probe = EffectInvariantTests.Probe
    typealias Frame = EffectInvariantTests.Frame

    private func square(_ s: Sketch, _ column: Int) {
        s.noStroke(); s.fill(.white); s.drawRect(Double(column) * 8, 0, 8, 8)
    }

    private func cell(_ f: Frame, _ column: Int) -> Double { f.value(column * 8 + 4, 4, 0) }

    /// The four columns of a 32-pixel frame, each as 0 or 1.
    private func cells(_ f: Frame) -> [Int] { (0 ..< 4).map { cell(f, $0) > 0.5 ? 1 : 0 } }

    private func frame(_ linear: MetalRenderer.LinearFrame) -> Frame {
        let count = linear.width * linear.height * 4
        let halfs = linear.color.contents().bindMemory(to: Float16.self, capacity: count)
        return Frame(width: linear.width, height: linear.height, rgba: (0 ..< count).map { Float(halfs[$0]) })
    }

    /// Every frame of a sequence, in linear light.
    private func series(_ probe: Probe, frames: Int, skip: Int = 0) throws -> [Frame] {
        var result: [Frame] = []
        _ = try OllinApp.renderFrames(probe, frames: frames, fps: 30, skipSeconds: Double(skip) / 30,
                                      capturesLinear: true) { rendered, _ in
            if let linear = rendered.linear { result.append(self.frame(linear)) }
        }
        return result
    }

    /// A sketch of 32 pixels that draws `body` with the number of the frame,
    /// counted from 0 in each run.
    private func scene(prepare: @escaping @MainActor (Probe) -> Void = { _ in },
                       _ body: @escaping @MainActor (Probe, Int) -> Void) -> Probe {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var tick = 0
        probe.prepare = { s in
            tick = 0
            prepare(s)
        }
        probe.body = { s in
            body(s, tick)
            tick += 1
        }
        return probe
    }

    /// One frame recorded on a fresh sketch that keeps `count` plain layers
    /// made before the frame began.
    private func recorded(keeping count: Int, _ record: (Probe, Drawer, [RenderTarget]) -> Void) -> Drawer {
        let sketch = Probe(), drawer = sketch.drawer
        let kept = (0 ..< count).map { _ in sketch.makeRenderTarget() }
        drawer.beginFrame()
        record(sketch, drawer, kept)
        drawer.endFrame()
        return drawer
    }

    /// One frame recorded on a fresh sketch.
    private func recorded(_ record: (Probe, Drawer) -> Void) -> Drawer {
        let sketch = Probe(), drawer = sketch.drawer
        drawer.beginFrame()
        record(sketch, drawer)
        drawer.endFrame()
        return drawer
    }

    // MARK: A handle kept from an earlier frame

    /// A layer that draws its own picture inside its own block shows itself
    /// as the frame before left it, and nothing when the frame before did not
    /// draw it: frame 1 leaves the layer alone, so frame 2 starts from an
    /// empty layer, and frame 3 builds on frame 2.
    @Test func aLayerDrawnIntoItselfShowsTheFrameBeforeOrNothing() throws {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            s.background(.black)
            guard tick != 1 else { return }
            s.withTarget(a) {
                s.drawImage(a.image, 0, 0)
                self.square(s, tick)
            }
            s.drawImage(a.image, 0, 0)
        }
        let frames = try series(probe, frames: 4)
        #expect(frames.map(cells) == [[1, 0, 0, 0], [0, 0, 0, 0], [0, 0, 1, 0], [0, 0, 1, 1]])
        let note = probe.drawer.drawerNotes.first { $0.contains("its own picture") } ?? ""
        #expect(note.contains("makeFeedback"), "the note reads: \(note)")
    }

    /// "The frame before" is the sketch's frame before, rendered or not. A
    /// still and a sequence that skips do not render a frame that carries
    /// nothing, and frame 1 here carries nothing, so frame 2 must not take
    /// frame 0's picture for the frame before's.
    @Test func aLayerLeftAloneForAFrameIsEmptyHoweverTheFrameIsReached() throws {
        func gapped() -> Probe {
            scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
                let a = s.layer!
                s.background(.black)
                guard tick != 1 else { return }
                s.withTarget(a) {
                    s.drawImage(a.image, 0, 0)
                    self.square(s, tick)
                }
                s.drawImage(a.image, 0, 0)
            }
        }
        let sequence = try series(gapped(), frames: 3)
        let still = try EffectInvariantTests.render(gapped(), frame: 2)
        let skipped = try series(gapped(), frames: 1, skip: 2)
        #expect(cells(sequence[2]) == [0, 0, 1, 0])
        #expect(cells(still) == [0, 0, 1, 0], "the still shows \(cells(still))")
        #expect(skipped.map(cells) == [[0, 0, 1, 0]], "the sequence that skips shows \(skipped.map(cells))")
    }

    /// The same sketch as a still is the sequence's frame: a layer that draws
    /// itself carries a picture from frame to frame, so the frames before the
    /// one asked for are rendered.
    @Test func aStillOfALayerDrawnIntoItselfIsTheSequencesFrame() throws {
        func selfDrawn() -> Probe {
            scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
                let a = s.layer!
                s.background(.black)
                s.withTarget(a) {
                    s.drawImage(a.image, 0, 0)
                    self.square(s, tick)
                }
                s.drawImage(a.image, 0, 0)
            }
        }
        let sequence = try series(selfDrawn(), frames: 3)
        let still = try EffectInvariantTests.render(selfDrawn(), frame: 2)
        #expect(cells(sequence[2]) == [1, 1, 1, 0])
        #expect(cells(still) == [1, 1, 1, 0], "the still shows \(cells(still))")
    }

    /// A frame rendered twice (a spatial video renders each frame once an
    /// eye) keeps the layer's picture for the second render: what the first
    /// left stands in for the frame before, where letting it go would show
    /// the second eye a layer with no past.
    @Test func aSecondRenderOfAFrameKeepsTheLayersPicture() throws {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            s.background(.black)
            s.withTarget(a) {
                s.drawImage(a.image, 0, 0)
                self.square(s, tick)
            }
            s.drawImage(a.image, 0, 0)
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        renderer.capturesLinearFrame = true
        probe.setCanvasSize(width: 32, height: 32)
        try probe.runSetup()
        var second: [Int] = []
        for k in 0 ..< 2 {
            probe.advance(time: Double(k) / 30, deltaTime: 1.0 / 30, frameRate: 30)
            probe.performDraw()
            for _ in 0 ..< 2 {
                _ = try #require(renderer.image(of: probe.drawer, viewport: SIMD2(32, 32), width: 32, height: 32))
            }
            second = cells(frame(try #require(renderer.lastLinearFrame)))
        }
        #expect(second == [1, 1, 0, 0], "the second render of the second frame shows \(second)")
    }

    /// The window's passes share a pool of textures, a set for each of the
    /// frames in flight. A layer left alone for a few frames must not read the
    /// texture its handle last named: by then the pool has given it to
    /// another layer.
    @Test func aLayerDrawnIntoItselfNeverShowsAnotherLayersStorage() throws {
        var other: RenderTarget?
        let probe = scene(prepare: { s in
            s.layer = s.makeRenderTarget()
            other = s.makeRenderTarget()
        }) { s, tick in
            let a = s.layer!
            if tick == 0 { s.withTarget(a) { self.square(s, 0) } }
            if tick == 3 {
                // Opened first, so it takes the texture `a` was drawn into
                // three frames ago.
                s.withTarget(other!) { s.background(.white) }
                s.withTarget(a) { s.drawImage(a.image, 0, 0) }
            }
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        probe.setCanvasSize(width: 32, height: 32)
        try probe.runSetup()
        var first: MTLTexture?
        for k in 0 ..< 4 {
            probe.advance(time: Double(k) / 30, deltaTime: 1.0 / 30, frameRate: 30)
            probe.performDraw()
            try stage(probe, renderer)
            if k == 0 { first = probe.layer?.texture }
        }
        // The setup is what it claims: the other layer was given the very
        // texture the first frame drew this layer into, and filled it white.
        let reused = try #require(other?.texture)
        #expect(first != nil && reused === first, "the pool did not hand the old texture to the other layer")
        #expect((try raw(reused, renderer).min() ?? 0) > 0.99)
        let held = try raw(try #require(probe.layer?.texture), renderer)
        let most = try #require(held.max())
        #expect(most < 0.01, "the layer drew nothing this frame and holds \(most)")
    }

    /// A layer the sketch keeps through a restart starts the new run empty:
    /// drawn into itself on the run's first frame, it shows nothing of the
    /// run before, which the encode before that frame filled it with.
    @Test func aRunStartedOverLeavesNothingInALayerThatDrawsItself() throws {
        var runs = 0
        let probe = scene(prepare: { _ in runs += 1 }) { s, tick in
            // Made on first use, so the second run draws into the same layer.
            if s.layer == nil { s.layer = s.makeRenderTarget() }
            let a = s.layer!
            s.background(.black)
            s.withTarget(a) {
                s.drawImage(a.image, 0, 0)
                self.square(s, (runs - 1) * 2 + tick)
            }
            s.drawImage(a.image, 0, 0)
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        renderer.capturesLinearFrame = true
        var pictures: [[Int]] = []
        for _ in 0 ..< 2 {
            _ = try OllinApp.renderImage(of: probe, frame: 1, fps: 60, renderer: renderer)
            pictures.append(cells(frame(try #require(renderer.lastLinearFrame))))
        }
        #expect(pictures == [[1, 1, 0, 0], [0, 0, 1, 1]])
    }

    /// A layer that lights the scene is read before the frame's layers are
    /// filled, for a scene drawn inside another layer: the frame before's
    /// picture. On the first frame of a run started over there is no frame
    /// before, so the ball takes the plain sky, not the red the run before
    /// left in the layer.
    @Test func aRunStartedOverIsNotLitByALayerOfTheRunBefore() throws {
        var runs = 0
        let probe = scene(prepare: { _ in runs += 1 }) { s, _ in
            // Made on first use, so the second run feeds the same layer.
            if s.layer == nil { s.layer = s.makeRenderTarget() }
            let fed = s.layer!
            s.withTarget(fed) { s.background(runs == 1 ? .red : .blue) }
            s.environment(.feed(fed))
            let ball = s.makeRenderTarget()
            s.withTarget(ball) {
                s.background(.black)
                s.camera(.perspective(eye: Vector3(0, 0, 4)))
                s.material(.polishedMetal)
                s.drawSphere(radius: 1)
            }
            s.background(.black)
            s.drawImage(ball.image, 0, 0)
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        probe.setCanvasSize(width: 32, height: 32)
        // Every frame rendered, as a window or a sequence renders them.
        func rendered(_ k: Int) throws -> (red: Int, blue: Int) {
            probe.advance(time: Double(k) / 30, deltaTime: 1.0 / 30, frameRate: 30)
            probe.performDraw()
            let pixels = Pixels(try #require(renderer.image(of: probe.drawer, viewport: SIMD2(32, 32),
                                                            width: 32, height: 32)))
            return (pixels.channel(0, 16, 16), pixels.channel(2, 16, 16))
        }
        try probe.runSetup()
        let first = try rendered(0)
        let lit = try rendered(1)
        #expect(lit.red > lit.blue + 40, "the first run's second ball reads \(lit)")
        try probe.runSetup()
        let fresh = try rendered(0)
        #expect(fresh.red <= fresh.blue + 40, "the second run's first ball reads \(fresh)")
        // A run started over begins as a first run does: the plain sky.
        #expect(abs(fresh.red - first.red) <= 2 && abs(fresh.blue - first.blue) <= 2,
                "a first run's first ball read \(first), the second run's \(fresh)")
        let relit = try rendered(1)
        #expect(relit.blue > relit.red + 40, "the second run's second ball reads \(relit)")
    }

    /// A scene drawn in a layer and lit by a layer is lit by that layer as
    /// the frame before left it, so the frames before a still are rendered
    /// for it, and a frame the GPU threw away is not drawn again. That holds
    /// for a layer made in `setup()` and for one made on first use, which is
    /// new on the frame that first fills it. `--subframes` still draws it: a
    /// light a moment late.
    @Test(arguments: [false, true])
    func aStillOfASceneLitByALayerIsTheSequencesFrame(madeOnFirstUse: Bool) throws {
        func lit() -> Probe {
            scene(prepare: { if !madeOnFirstUse { $0.layer = $0.makeRenderTarget() } }) { s, _ in
                if s.layer == nil { s.layer = s.makeRenderTarget() }
                let fed = s.layer!
                s.withTarget(fed) { s.background(.red) }
                s.environment(.feed(fed))
                let ball = s.makeRenderTarget()
                s.withTarget(ball) {
                    s.background(.black)
                    s.camera(.perspective(eye: Vector3(0, 0, 4)))
                    s.material(.polishedMetal)
                    s.drawSphere(radius: 1)
                }
                s.background(.black)
                s.drawImage(ball.image, 0, 0)
            }
        }
        let sequence = try series(lit(), frames: 2)[1].at(16, 16)
        let skipped = try series(lit(), frames: 1, skip: 1)[0].at(16, 16)
        let probe = lit()
        let still = try EffectInvariantTests.render(probe, frame: 1).at(16, 16)
        #expect(sequence.x > sequence.z + 0.1, "the sequence's ball reads \(sequence)")
        #expect(still.x > still.z + 0.1, "the still's ball reads \(still)")
        #expect(skipped.x > skipped.z + 0.1, "the ball of the sequence that skips reads \(skipped)")
        #expect(probe.drawer.carriedPicture == .layerLightingALayer)
        #expect(OllinApp.subframeRefusal(probe.drawer, count: 3) == nil)
    }

    /// What reads a fed layer's light before the layers are filled: a solid
    /// drawn in a layer, and the bounced light, on the canvas too. A solid on
    /// the canvas alone reads the light of this frame, and carries nothing.
    @Test func aLightingLayerIsCarriedOnlyWhereItsLightIsReadEarly() {
        func lit(bounced: Bool, inALayer: Bool) -> Drawer {
            recorded(keeping: 2) { s, d, kept in
                d.withTarget(kept[0]) { s.background(.red) }
                s.environment(.feed(kept[0]))
                if bounced { s.globalIllumination() }
                @MainActor func ball() {
                    s.camera(.perspective(eye: Vector3(0, 0, 4)))
                    s.drawSphere(radius: 1)
                }
                if inALayer { d.withTarget(kept[1]) { ball() } } else { ball() }
            }
        }
        #expect(lit(bounced: false, inALayer: false).carriedPicture == nil)
        #expect(lit(bounced: false, inALayer: true).carriedPicture == .layerLightingALayer)
        #expect(lit(bounced: true, inALayer: false).carriedPicture == .layerLightingALayer)
    }

    /// The one carried picture `--subframes` draws does not hide one it
    /// refuses: a lighting layer beside a layer that draws itself is refused
    /// for the layer that draws itself.
    @Test func aLightingLayerDoesNotHideWhatSubframesRefuse() {
        let drawer = recorded(keeping: 2) { s, d, kept in
            d.withTarget(kept[0]) { s.background(.red) }
            s.environment(.feed(kept[0]))
            d.withTarget(kept[1]) {
                s.drawImage(kept[1].image, 0, 0)
                s.camera(.perspective(eye: Vector3(0, 0, 4)))
                s.drawSphere(radius: 1)
            }
        }
        #expect(drawer.carriedPicture == .layerDrawnIntoItself)
        let refusal = OllinApp.subframeRefusal(drawer, count: 3) ?? ""
        #expect(refusal.contains("draws its own picture"), "the refusal reads \"\(refusal)\"")
    }

    /// "The frame before" is the frame the same renderer drew before: a
    /// layer another renderer filled is not it, even when both have drawn as
    /// many frames. (A pool is a renderer's own, and only its owner knows
    /// when a texture is given out again.)
    @Test func aLayerAnotherRendererFilledIsNotTheFrameBefore() throws {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            s.withTarget(a) {
                s.drawImage(a.image, 0, 0)
                self.square(s, tick)
            }
        }
        let other = scene { s, _ in s.background(.black) }
        let first = try OllinApp.headlessRenderer(for: probe)
        let second = try OllinApp.headlessRenderer(for: probe)
        for sketch in [probe, other] {
            sketch.setCanvasSize(width: 32, height: 32)
            try sketch.runSetup()
        }
        func draw(_ sketch: Probe, _ k: Int, on renderer: MetalRenderer) throws {
            sketch.advance(time: Double(k) / 30, deltaTime: 1.0 / 30, frameRate: 30)
            sketch.performDraw()
            try stage(sketch, renderer, pooled: false)
        }
        try draw(probe, 0, on: first)
        try draw(other, 0, on: second)   // the second renderer has now drawn as many frames as the first
        try draw(probe, 1, on: second)
        let held = try raw(probe.layer?.texture, second)
        let columns = (0 ..< 4).map { held[(4 * 32 + $0 * 8 + 4) * 4] > 0.5 ? 1 : 0 }
        #expect(columns == [0, 1, 0, 0], "the layer holds \(columns)")
    }

    /// One frame's layers filled, through the window's pooled textures or,
    /// as an export does, through textures made for the frame.
    private func stage(_ probe: Probe, _ renderer: MetalRenderer, pooled: Bool = true) throws {
        let drawer = probe.drawer
        renderer.frameIndex = (renderer.frameIndex + 1) % MetalRenderer.maxFramesInFlight
        renderer.beginStatefulEncode(drawer)
        let cb = try #require(renderer.makeCommandBuffer())
        var buffers = MetalRenderer.GeometryBuffers()
        buffers.triangle = renderer.exportVertexBuffer(for: drawer.vertices.count)
        buffers.sdf = renderer.exportSDFBuffer(for: drawer.sdfInstances.count)
        buffers.image = renderer.exportImageBuffer(for: drawer.imageVertices.count)
        buffers.line = renderer.exportLineBuffer(for: drawer.lineVertexCount)
        renderer.encodeEffectTargets(drawer, into: cb, buffers: buffers, pooled: pooled)
        cb.commit()
        cb.waitUntilCompleted()
        #expect(cb.status == .completed)
    }

    /// A half-float texture's numbers, row by row. Empty for no texture.
    private func raw(_ texture: MTLTexture?, _ renderer: MetalRenderer) throws -> [Float] {
        guard let texture else { return [] }
        let row = (texture.width * 8 + 255) / 256 * 256
        let buffer = try #require(renderer.device.makeBuffer(length: row * texture.height, options: .storageModeShared))
        let cb = try #require(renderer.makeCommandBuffer())
        let blit = try #require(cb.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: buffer,
                  destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * texture.height)
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        var out: [Float] = []
        for y in 0 ..< texture.height {
            let line = buffer.contents().advanced(by: y * row)
            for c in 0 ..< 4 * texture.width { out.append(Float(line.load(fromByteOffset: c * 2, as: Float16.self))) }
        }
        return out
    }

    // MARK: What a layer's pass needs, and its depth

    /// A depth and a stencil are asked for by what a frame draws into the
    /// layer, and a frame that draws none of it asks for none and leaves no
    /// depth and no normals behind.
    @Test func whatALayersPassNeedsIsAskedAgainEachFrame() throws {
        var needs: [[Bool]] = [], kept: [Bool] = []
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            s.background(.black)
            if tick == 0 {
                s.withTarget(a) {
                    s.ortho(eye: Vector3(0, 0, 10), height: 2)
                    s.withClip(Rectangle(x: 0, y: 0, width: 32, height: 32)) { s.drawMesh(.box()) }
                }
                s.drawImage(a.combined(with: a.depth, .ambientOcclusion()).image, 0, 0)
            } else {
                s.withTarget(a) { self.square(s, 1) }
                s.drawImage(a.image, 0, 0)
            }
            needs.append([a.needsDepth, a.needsStencil])
            // What the frame before left behind the layer's depth and normals.
            if tick == 1 { kept = [a.depthLayer?.texture != nil, a.normalLayer?.texture != nil] }
        }
        _ = try series(probe, frames: 2)
        #expect(needs == [[true, true], [false, false]])
        #expect(kept == [true, true], "the first frame left a depth and normals: \(kept)")
        let layer = try #require(probe.layer)
        #expect(layer.depthLayer?.texture == nil, "a frame with no solid left a depth")
        #expect(layer.depthLayer != nil && layer.depthLayer?.depthReconstruction == nil,
                "a depth that holds nothing still carries a camera")
        #expect(layer.normalLayer?.texture == nil, "a frame with no solid left normals")
    }

    /// A layer's depth is the depth of what this frame drew into it. The
    /// first frame draws a box; the second leaves the layer alone; the third
    /// opens it and draws no solid. Drawn over red, the depth covers the
    /// middle on the first frame alone.
    @Test func aLayersDepthIsThisFramesOrNothing() throws {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            if tick == 0 {
                s.withTarget(a) {
                    s.ortho(eye: Vector3(0, 0, 10), height: 2)
                    s.drawMesh(.box())
                }
            } else if tick == 2 {
                s.withTarget(a) { s.background(.clear) }
            }
            s.background(.red)
            s.drawImage(a.depth.image, 0, 0)
        }
        let reds = try series(probe, frames: 3).map { $0.value(16, 16, 0) }
        #expect(reds[0] < 0.1, "the first frame's depth reads \(reds[0]) over red")
        #expect(reds[1] > 0.9 && reds[2] > 0.9, "the later frames show a depth nobody drew: \(reds)")
    }

    /// A depth kept from a layer that is gone shows nothing: the layer was
    /// made for one frame, and its depth was that frame's.
    @Test func theDepthOfALayerThatIsGoneShowsNothing() throws {
        var kept: RenderTarget?
        let probe = scene { s, tick in
            if tick == 0 {
                let a = s.makeRenderTarget()
                s.withTarget(a) {
                    s.ortho(eye: Vector3(0, 0, 10), height: 2)
                    s.drawMesh(.box())
                }
                kept = a.depth
            }
            s.background(.red)
            s.drawImage(kept!.image, 0, 0)
        }
        let reds = try series(probe, frames: 3).map { $0.value(16, 16, 0) }
        #expect(reds[0] < 0.1, "the first frame's depth reads \(reds[0]) over red")
        #expect(reds[1] > 0.9 && reds[2] > 0.9, "the later frames show the old depth: \(reds)")
    }

    /// A layer filled early in a circle reads another layer's depth as the
    /// frame before left it, and nothing when the frame before did not draw
    /// that layer. `b` draws `a`'s depth and goes first; frame 1 draws
    /// neither, so frame 2's `b` is empty, and frame 3's shows frame 2's
    /// depth.
    @Test func aCircleReadsADepthOfTheFrameBeforeOrNothing() throws {
        var b: RenderTarget?
        let probe = scene(prepare: { s in
            s.layer = s.makeRenderTarget()
            b = s.makeRenderTarget()
        }) { s, tick in
            let a = s.layer!
            s.background(.red)
            guard tick != 1 else { return }
            s.withTarget(b!) { s.drawImage(a.depth.image, 0, 0) }
            s.withTarget(a) {
                s.drawImage(b!.image, 0, 0)
                s.ortho(eye: Vector3(0, 0, 10), height: 2)
                s.drawMesh(.box())
            }
            s.drawImage(b!.image, 0, 0)
        }
        let reds = try series(probe, frames: 4).map { $0.value(16, 16, 0) }
        #expect(reds[0] > 0.9 && reds[1] > 0.9, "nothing was there to read yet: \(reds)")
        #expect(reds[2] > 0.9, "the depth of two frames ago was read as the frame before's: \(reds[2])")
        #expect(reds[3] < 0.1, "the frame before's depth reads \(reds[3]) over red")
    }

    /// A read of a layer's depth is answered for the frame that drew the
    /// depth, and by nothing for a frame that left the layer alone.
    @Test func aReadOfALayersDepthIsThisFramesOrNothing() throws {
        var answered: [Bool] = []
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            if tick == 0 {
                s.withTarget(a) {
                    s.ortho(eye: Vector3(0, 0, 10), height: 2)
                    s.drawMesh(.box())
                }
            }
            s.background(.black)
            answered.append(a.depth.snapshot() != nil)
        }
        _ = try series(probe, frames: 4)
        #expect(answered == [false, true, false, false], "the reads were answered \(answered)")
    }

    /// A compute step handed a layer that holds nothing binds an empty
    /// picture, one clear texel, where it would otherwise leave the texture
    /// unbound. Asked of the binding itself: this GPU reads an unbound
    /// texture as empty too, and only Metal's validation tells the two apart.
    @Test func aStepHandedAnEmptyLayerBindsAnEmptyPicture() throws {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { _, _ in }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        probe.setCanvasSize(width: 32, height: 32)
        try probe.runSetup()
        // No frame has drawn a solid into the layer, so it has no depth.
        let depth = try #require(probe.layer).depth
        #expect(depth.texture == nil)
        let bound = try #require(renderer.computeTexture(for: ImageComputeTexture(depth.image, readsLight: true)),
                                 "a layer that holds nothing was left unbound")
        #expect(bound.width == 1 && bound.height == 1)
        // A picture that is no layer's is bound as it resolves, missing or not.
        #expect(renderer.computeTexture(for: nil) == nil)
    }

    /// A depth scene's backdrop is a picture the frame reads like any other:
    /// a layer the frame left alone is empty under it, where the scene would
    /// otherwise show what the layer last held.
    @Test func aDepthScenesPictureIsReadLikeAnyOther() throws {
        let flat = Image(width: 4, height: 4, color: .gray)
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            if tick == 0 { s.withTarget(a) { s.background(.white) } }
            s.background(.black)
            if tick == 2 { s.drawDepthScene(color: a.image, depth: flat) }
        }
        let last = try series(probe, frames: 3)[2].value(16, 16, 0)
        #expect(last < 0.1, "the backdrop shows the layer of two frames ago: \(last)")
    }

    /// A combine that reads a depth, over a layer no frame drew a depth
    /// into, is its base: sharp stripes stay sharp through a defocus. A solid
    /// drawn into the layer and wiped by `background` leaves no depth behind
    /// either.
    @Test(arguments: [false, true])
    func aDepthCombineOverAnEmptyDepthIsItsBase(wipesASolidFirst: Bool) throws {
        func stripes(defocused: Bool) -> Probe {
            scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, _ in
                let a = s.layer!
                s.withTarget(a) {
                    if wipesASolidFirst {
                        s.ortho(eye: Vector3(0, 0, 10), height: 2)
                        s.drawMesh(.box())
                    }
                    s.background(.black)
                    s.noStroke(); s.fill(.white)
                    for x in stride(from: 0, to: 32, by: 8) { s.drawRect(Double(x), 0, 4, 32) }
                }
                s.background(.black)
                let shown = defocused
                    ? a.combined(with: a.depth, .defocus(focus: 0.5, range: 0.1, maxBlur: 8)) : a
                s.drawImage(shown.image, 0, 0)
            }
        }
        let sharp = try EffectInvariantTests.render(stripes(defocused: false))
        let through = try EffectInvariantTests.render(stripes(defocused: true))
        #expect(sharp.value(2, 16, 0) > 0.9 && sharp.value(6, 16, 0) < 0.1)
        let moved = through.worst(against: sharp).by
        #expect(moved < 0.01, "the stripes moved by \(moved) through a defocus with no depth")
    }

    /// A reflection keeps its history by where it was written and its turn
    /// there. One whose layer has no depth this frame is passed through, and
    /// still takes its turn, so the next reflection keeps its own history.
    @Test func aReflectionPassedThroughStillTakesItsTurn() throws {
        var b: RenderTarget?
        let probe = scene(prepare: { s in
            s.layer = s.makeRenderTarget()
            b = s.makeRenderTarget()
        }) { s, tick in
            s.background(.black)
            for (place, scene) in [s.layer!, b!].enumerated() {
                s.withTarget(scene) {
                    if tick == 1, place == 0 {
                        self.square(s, 0)
                    } else {
                        s.camera(.perspective(eye: Vector3(0, 0, 4)))
                        s.drawSphere(radius: 1)
                    }
                }
                s.drawImage(scene.combined(with: scene.depth, .screenSpaceReflections()).image, 0, 0)
            }
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        probe.setCanvasSize(width: 32, height: 32)
        try probe.runSetup()
        var turns: [Int] = []
        for k in 0 ..< 2 {
            probe.advance(time: Double(k) / 30, deltaTime: 1.0 / 30, frameRate: 30)
            probe.performDraw()
            _ = try #require(renderer.image(of: probe.drawer, viewport: SIMD2(32, 32), width: 32, height: 32))
            turns.append(renderer.ssrOccurrenceThisFrame.values.max() ?? 0)
        }
        #expect(turns == [2, 2], "the reflections written at one place took \(turns) turns")
    }

    /// A depth made with no camera in force carries no camera, least of all
    /// the one an earlier frame drew the layer through.
    @Test func aDepthMadeWithNoCameraCarriesNone() throws {
        let flat = Image(width: 4, height: 4, color: .gray)
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            s.withTarget(a) {
                if tick == 0 {
                    s.ortho(eye: Vector3(0, 0, 10), height: 2)
                    s.drawMesh(.box())
                } else {
                    s.drawDepthScene(color: flat, depth: flat)
                }
            }
            s.background(.black)
            s.drawImage(a.depth.image, 0, 0)
        }
        _ = try series(probe, frames: 2)
        let depth = try #require(probe.layer?.depthLayer)
        #expect(depth.texture != nil, "the depth scene left no depth")
        #expect(depth.depthReconstruction == nil, "the depth carries the camera of the frame before")
    }

    /// True normals are captured for an occlusion over a layer's scene
    /// whichever was written first, the combine or the layer's block.
    @Test(arguments: [false, true])
    func normalsAreCapturedWhicheverCameFirst(combineFirst: Bool) throws {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, _ in
            let a = s.layer!
            var shaded: RenderTarget?
            if combineFirst { shaded = a.combined(with: a.depth, .ambientOcclusion()) }
            s.withTarget(a) {
                s.ortho(eye: Vector3(0, 0, 10), height: 2)
                s.drawMesh(.box())
            }
            if !combineFirst { shaded = a.combined(with: a.depth, .ambientOcclusion()) }
            s.background(.black)
            s.drawImage(shaded!.image, 0, 0)
        }
        _ = try EffectInvariantTests.render(probe)
        #expect(probe.layer?.normalLayer?.texture != nil)
    }

    // MARK: An accumulator reset on a frame that adds nothing

    /// `reset()` on a frame with no block empties the accumulator on that
    /// frame, the mean and the sum alike, and it stays empty until a block
    /// adds a pass. The last block counts as two passes, so its mean is half
    /// its sum.
    @Test(arguments: [false, true])
    func aResetOnAFrameWithNoBlockEmptiesTheAccumulator(showsTheSum: Bool) throws {
        var passes: [Int] = []
        let probe = scene(prepare: { $0.accumulator = $0.makeAccumulator() }) { s, tick in
            let light = s.accumulator!
            switch tick {
            case 0: s.withAccumulator(light) { s.background(.white) }
            case 1: light.reset()
            case 3: s.withAccumulator(light, passes: 2) { self.square(s, 2) }
            default: break
            }
            s.background(.black)
            s.drawImage(showsTheSum ? light.sum : light.image, 0, 0)
            passes.append(light.passes)
        }
        let frames = try series(probe, frames: 4)
        #expect(frames.map(cells).prefix(3) == [[1, 1, 1, 1], [0, 0, 0, 0], [0, 0, 0, 0]])
        let last = (0 ..< 4).map { cell(frames[3], $0) }
        let lit = showsTheSum ? 1.0 : 0.5
        #expect(abs(last[2] - lit) < 0.02 && last[0] < 0.01 && last[1] < 0.01 && last[3] < 0.01,
                "the fresh \(showsTheSum ? "sum" : "mean") reads \(last)")
        #expect(passes == [1, 0, 0, 2])
    }

    /// A frame the GPU threw away is drawn again when it carries nothing,
    /// and a frame that only resets an accumulator is such a frame. The
    /// clear went with the lost frame, so the redraw clears again: the
    /// frames read as they do with no frame lost.
    @Test func aResetSurvivesAFrameTheGPUThrewAway() throws {
        var passes: [Int] = []
        let probe = scene(prepare: { $0.accumulator = $0.makeAccumulator() }) { s, tick in
            let light = s.accumulator!
            switch tick {
            case 0: s.withAccumulator(light) { s.background(.white) }
            case 1: light.reset()
            case 3: s.withAccumulator(light) { self.square(s, 2) }
            default: break
            }
            s.background(.black)
            s.drawImage(light.image, 0, 0)
            passes.append(light.passes)
        }
        OllinApp.plantedDiscards = [1]   // the second frame's first try
        defer { OllinApp.plantedDiscards = [] }
        let frames = try series(probe, frames: 4)
        #expect(frames.map(cells) == [[1, 1, 1, 1], [0, 0, 0, 0], [0, 0, 0, 0], [0, 0, 1, 0]])
    }

    /// An accumulator that holds nothing develops to its ground, on the
    /// frame it was reset as on any other: the print's paper does not blink
    /// out when the average starts over.
    @Test func aResetAccumulatorDevelopsToItsGround() throws {
        let probe = scene(prepare: { $0.accumulator = $0.makeAccumulator() }) { s, tick in
            let light = s.accumulator!
            if tick == 0 { s.withAccumulator(light) { s.background(.white) } }
            if tick == 1 { light.reset() }
            s.background(.blue)
            s.drawImage(light.developed(exposure: 1, ground: .red).image, 0, 0)
        }
        let reset = try series(probe, frames: 2)[1].at(16, 16)
        #expect(reset.x > 0.9 && reset.z < 0.1, "the reset frame's print reads \(reset)")
    }

    /// A reset is done with before the frame's block reads the accumulator,
    /// however the frame is reached. Frame 1 resets and adds nothing; frame 2
    /// draws the mean into its own block. A still and a sequence that skips
    /// never render frame 1, and their frame 2 must find the mean as empty
    /// as the full sequence's does.
    @Test func aResetIsDoneWithBeforeTheNextBlockReads() throws {
        func feedsItself() -> Probe {
            scene(prepare: { $0.accumulator = $0.makeAccumulator() }) { s, tick in
                let light = s.accumulator!
                switch tick {
                case 0: s.withAccumulator(light) { s.background(.white) }
                case 1: light.reset()
                case 2: s.withAccumulator(light) { s.drawImage(light.image, 0, 0) }
                default: break
                }
                s.background(.black)
                s.drawImage(light.image, 0, 0)
            }
        }
        let sequence = try series(feedsItself(), frames: 3)[2].value(16, 16, 0)
        let still = try EffectInvariantTests.render(feedsItself(), frame: 2).value(16, 16, 0)
        let skipped = try series(feedsItself(), frames: 1, skip: 2)[0].value(16, 16, 0)
        #expect(sequence < 0.01 && still < 0.01 && skipped < 0.01,
                "the sequence reads \(sequence), the still \(still), the sequence that skips \(skipped)")
    }

    // MARK: Layers that draw each other

    /// A layer that only reads a circle waits for it: `c` draws `a`, and `a`
    /// and `b` draw each other, so `c` shows what `a` drew this frame.
    @Test func aLayerThatReadsACircleShowsThisFramesPicture() throws {
        var b: RenderTarget?
        let probe = scene(prepare: { s in
            s.layer = s.makeRenderTarget()
            b = s.makeRenderTarget()
        }) { s, _ in
            let a = s.layer!, c = s.makeRenderTarget()
            s.background(.black)
            s.withTarget(c) { s.drawImage(a.image, 0, 0) }
            s.withTarget(a) {
                s.drawImage(b!.image, 0, 0)
                self.square(s, 0)
            }
            s.withTarget(b!) {
                s.drawImage(a.image, 0, 0)
                self.square(s, 1)
            }
            s.drawImage(c.image, 0, 0)
        }
        let first = try EffectInvariantTests.render(probe)
        #expect(cells(first) == [1, 0, 0, 0], "the layer outside the circle shows \(cells(first))")
    }

    /// Two layers that draw each other carry a picture from frame to frame,
    /// so the still of a frame is the sequence's frame.
    @Test func aStillOfACircleIsTheSequencesFrame() throws {
        func circle() -> Probe {
            var b: RenderTarget?
            return scene(prepare: { s in
                s.layer = s.makeRenderTarget()
                b = s.makeRenderTarget()
            }) { s, tick in
                let a = s.layer!
                s.background(.black)
                s.withTarget(a) {
                    s.drawImage(b!.image, 0, 0)
                    self.square(s, tick)
                }
                s.withTarget(b!) { s.drawImage(a.image, 0, 0) }
                s.drawImage(b!.image, 0, 0)
            }
        }
        let sequence = try series(circle(), frames: 2)
        let still = try EffectInvariantTests.render(circle(), frame: 1)
        #expect(cells(sequence[1]) == [1, 1, 0, 0])
        #expect(cells(still) == [1, 1, 0, 0], "the still shows \(cells(still))")
    }

    /// What counts as a picture carried from frame to frame: layers in a
    /// circle and a layer that draws itself do, and layers that read each
    /// other in an order do not, so their frames before a still are not
    /// rendered for nothing. A circle of layers made this very frame counts
    /// too: a layer made on first use and kept is made in the frame that
    /// first fills it, and the next frame reads that fill.
    @Test func aCircleCarriesAPictureAndAnOrderDoesNot() {
        let inOrder = recorded(keeping: 2) { s, d, kept in
            d.withTarget(kept[0]) { s.drawImage(kept[1].image, 0, 0) }
            d.withTarget(kept[1]) { self.square(s, 0) }
            s.drawImage(kept[0].image, 0, 0)
        }
        #expect(!inOrder.usesFeedback)
        let circle = recorded(keeping: 2) { s, d, kept in
            d.withTarget(kept[0]) { s.drawImage(kept[1].image, 0, 0) }
            d.withTarget(kept[1]) { s.drawImage(kept[0].image, 0, 0) }
        }
        #expect(circle.carriedPicture == .layersInACircle)
        let itself = recorded(keeping: 1) { s, d, kept in
            d.withTarget(kept[0]) { s.drawImage(kept[0].image, 0, 0) }
        }
        #expect(itself.carriedPicture == .layerDrawnIntoItself)
        let madeThisFrame = recorded { s, d in
            let a = s.makeRenderTarget()
            d.withTarget(a) { s.drawImage(a.image, 0, 0) }
        }
        #expect(madeThisFrame.carriedPicture == .layerDrawnIntoItself)
        let canvasOnly = recorded { s, _ in self.square(s, 0) }
        #expect(!canvasOnly.usesFeedback)
    }

    // MARK: A slit scan over the whole frame

    /// A slit scan run over the finished frame keeps a ring of frames like
    /// one run over a layer, so the frames before a still are rendered for
    /// it: the right edge of the third frame is the first frame's red.
    @Test func aStillUnderAWholeFrameSlitScanIsTheSequencesFrame() throws {
        func scanned() -> Probe {
            var ring: LayerHistory?
            return scene(prepare: { ring = $0.makeLayerHistory(capacity: 4) }) { s, tick in
                s.background(tick == 0 ? .red : .white)
                s.postProcess(.slitScan(ring!, delay: .across))
            }
        }
        let sequence = try series(scanned(), frames: 3)
        let still = try EffectInvariantTests.render(scanned(), frame: 2)
        for (name, frame) in [("sequence", sequence[2]), ("still", still)] {
            let oldest = frame.at(30, 16), newest = frame.at(1, 16)
            #expect(oldest.x > 0.9 && oldest.y < 0.1, "the \(name)'s oldest edge reads \(oldest)")
            #expect(newest.x > 0.9 && newest.y > 0.9, "the \(name)'s newest edge reads \(newest)")
        }
    }

    /// The delay map of a slit scan over the whole frame is read like any
    /// layer a frame draws. Drawn white, it reads the oldest frame held, the
    /// red one; on a frame that drew nothing into it, it is empty, and every
    /// pixel reads the newest frame.
    @Test func aWholeFrameSlitScansMapIsEmptyOnAFrameThatDidNotDrawIt() throws {
        var ring: LayerHistory?
        let probe = scene(prepare: { s in
            ring = s.makeLayerHistory(capacity: 4)
            s.layer = s.makeRenderTarget()
        }) { s, tick in
            if tick < 2 { s.withTarget(s.layer!) { s.background(.white) } }
            s.background(tick == 0 ? .red : .white)
            s.postProcess(.slitScan(ring!, delay: .map(s.layer!.image)))
        }
        let frames = try series(probe, frames: 3)
        let mapped = frames[1].at(16, 16), unmapped = frames[2].at(16, 16)
        #expect(mapped.x > 0.9 && mapped.y < 0.1, "a white map read \(mapped), not the oldest frame")
        #expect(unmapped.y > 0.9, "the third frame read a map nobody drew: \(unmapped)")
    }

    enum Carried: String, CaseIterable, CustomTestStringConvertible {
        case slitScanOfALayer, slitScanOfTheFrame, layersInACircle, aLayerDrawnIntoItself, aStepThatReadsALayer
        var testDescription: String { rawValue }
    }

    /// `--subframes` refuses each picture carried from frame to frame, and
    /// says which it is.
    @Test(arguments: Carried.allCases)
    func subframesRefuseWhatIsCarriedByName(_ carried: Carried) {
        let drawer = recorded(keeping: 2) { s, d, kept in
            switch carried {
            case .slitScanOfALayer:
                let ring = s.makeLayerHistory(capacity: 4), a = s.makeRenderTarget()
                d.withTarget(a) { self.square(s, 0) }
                s.drawImage(a.filtered(.slitScan(ring)).image, 0, 0)
            case .slitScanOfTheFrame:
                s.postProcess(.slitScan(s.makeLayerHistory(capacity: 4)))
            case .layersInACircle:
                d.withTarget(kept[0]) { s.drawImage(kept[1].image, 0, 0) }
                d.withTarget(kept[1]) { s.drawImage(kept[0].image, 0, 0) }
            case .aLayerDrawnIntoItself:
                d.withTarget(kept[0]) { s.drawImage(kept[0].image, 0, 0) }
            case .aStepThatReadsALayer:
                let a = s.makeRenderTarget()
                d.withTarget(a) { self.square(s, 0) }
                s.compute(ComputeKernel(entry: "reads", "kernel void reads() {}"),
                          buffers: [ComputeBuffer<Float>(count: 4)], textures: [a.image])
            }
        }
        let refusal = OllinApp.subframeRefusal(drawer, count: 3) ?? ""
        let name: String
        switch carried {
        case .slitScanOfALayer, .slitScanOfTheFrame: name = "slit scan"
        case .layersInACircle: name = "draw each other"
        case .aLayerDrawnIntoItself: name = "draws its own picture"
        case .aStepThatReadsALayer: name = "compute step that reads a layer"
        }
        #expect(refusal.contains(name), "\(carried): the refusal reads \"\(refusal)\"")
        #expect(!refusal.contains("reflections"), "\(carried): the refusal blames the reflections: \(refusal)")
    }

    /// A web page cannot replay a picture it never saw, so it refuses to
    /// skip frames of a sketch that carries one, and says which it is.
    @Test func aWebPageRefusesToSkipACarriedPictureByName() {
        var b: RenderTarget?
        let circle = scene(prepare: { s in
            s.layer = s.makeRenderTarget()
            b = s.makeRenderTarget()
        }) { s, tick in
            let a = s.layer!
            s.background(.black)
            s.withTarget(a) {
                s.drawImage(b!.image, 0, 0)
                self.square(s, tick)
            }
            s.withTarget(b!) { s.drawImage(a.image, 0, 0) }
            s.drawImage(b!.image, 0, 0)
        }
        let refusal = #expect(throws: WebExportRefusal.self) {
            _ = try OllinApp.recordWebFrames(of: circle, frames: 2, fps: 30, skipSeconds: 2.0 / 30)
        }
        #expect(refusal?.call.contains("draw each other") == true, "the refusal reads: \(refusal?.call ?? "none")")
    }

    /// A page keeps a picture between frames for a feedback layer alone, so
    /// it refuses a layer that draws itself, and names what does keep one.
    @Test func aWebPageRefusesALayerThatDrawsItself() {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, tick in
            let a = s.layer!
            s.background(.black)
            s.withTarget(a) {
                s.drawImage(a.image, 0, 0)
                self.square(s, tick)
            }
            s.drawImage(a.image, 0, 0)
        }
        let refusal = #expect(throws: WebExportRefusal.self) {
            _ = try OllinApp.recordWebFrames(of: probe, frames: 2, fps: 30)
        }
        #expect(refusal?.call.contains("makeFeedback") == true, "the refusal reads: \(refusal?.call ?? "none")")
    }

    enum Looped: String, CaseIterable, CustomTestStringConvertible {
        case aKeptPairBesideAFeedbackLayer, aPlainLayerAndAFeedbackLayer, aPairMadeEachFrame, aPlainLayerAndAField
        var testDescription: String { rawValue }
    }

    /// The page is refused exactly what it cannot replay. A kept pair that
    /// draw each other is refused whatever else the frame holds; a plain
    /// layer and a feedback layer that draw each other are the loop a page
    /// does keep; a pair made each frame has no frame before on the Mac
    /// either; and a plain layer and a field that draw each other read the
    /// field before it has stepped, which a page plays empty.
    @Test(arguments: Looped.allCases)
    func aWebPageIsRefusedOnlyWhatItCannotReplay(_ looped: Looped) throws {
        var b: RenderTarget?
        let probe = scene(prepare: { s in
            s.layer = s.makeRenderTarget()
            b = s.makeRenderTarget()
            s.feedback = s.makeFeedback()
            s.field = s.makeSimField(.reactionDiffusion(feed: 0.037, kill: 0.06), scale: 0.5)
        }) { s, tick in
            s.background(.black)
            let trail = s.feedback!
            switch looped {
            case .aPlainLayerAndAField:
                let a = s.layer!, field = s.field!
                s.withTarget(a) { s.drawImage(field.image, 0, 0); self.square(s, tick) }
                s.withField(field) { s.drawImage(a.image, 0, 0) }
                s.drawImage(a.image, 0, 0)
            case .aKeptPairBesideAFeedbackLayer:
                let a = s.layer!
                s.withFeedback(trail) { _ in self.square(s, 3) }
                s.withTarget(a) { s.drawImage(b!.image, 0, 0); self.square(s, tick) }
                s.withTarget(b!) { s.drawImage(a.image, 0, 0) }
                s.drawImage(b!.image, 0, 0)
            case .aPlainLayerAndAFeedbackLayer:
                let a = s.layer!
                s.withTarget(a) { s.drawImage(trail.image, 0, 0); self.square(s, tick) }
                s.withFeedback(trail) { _ in s.drawImage(a.image, 0, 0) }
                s.drawImage(a.image, 0, 0)
            case .aPairMadeEachFrame:
                let a = s.makeRenderTarget(), c = s.makeRenderTarget()
                s.withTarget(a) { s.drawImage(c.image, 0, 0); self.square(s, tick) }
                s.withTarget(c) { s.drawImage(a.image, 0, 0) }
                s.drawImage(c.image, 0, 0)
            }
        }
        let named: [Looped: String] = [.aKeptPairBesideAFeedbackLayer: "makeFeedback",
                                       .aPlainLayerAndAField: "simulation field"]
        if let name = named[looped] {
            let refusal = #expect(throws: WebExportRefusal.self) {
                _ = try OllinApp.recordWebFrames(of: probe, frames: 2, fps: 30)
            }
            #expect(refusal?.call.contains(name) == true, "the refusal reads: \(refusal?.call ?? "none")")
        } else {
            _ = try OllinApp.recordWebFrames(of: probe, frames: 2, fps: 30)
        }
    }

    // MARK: An export that holds a frame

    /// Stops the sketch's loop once a frame has been rendered.
    final class StopsAfterAFrame: SketchExtension {
        func afterFrame(_ sketch: Sketch, _ info: FrameInfo) { sketch.noLoop() }
    }

    /// An extension can stop the loop after a frame is rendered. A subframe
    /// still that was rendering the frames before the one asked for then
    /// holds that frame, the picture it already has.
    @Test func aSubframeStillHoldsAFrameAnExtensionStoppedOn() throws {
        let probe = scene(prepare: { $0.layer = $0.makeRenderTarget() }) { s, _ in
            s.background(.white)
            s.withTarget(s.layer!) { self.square(s, 0) }
            _ = s.layer!.snapshot()   // a read, so the frames on the way are rendered
        }
        probe.extend(StopsAfterAFrame())
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        OllinApp.exportSubframes = 4
        defer {
            OllinApp.isRenderingHeadless = false
            OllinApp.exportSubframes = 1
        }
        let held = try #require(try OllinApp.renderImage(of: probe, frame: 3, fps: 60, renderer: renderer),
                                "the still came back with no picture")
        #expect(Pixels(held).gray(16, 16) > 250)
    }

    /// A frame the sketch stops on settles like any frame written, whether
    /// it is the first frame written or one before it. The sketch stops in
    /// `setup()` and paints red on its first draw and blue on its second, so
    /// under `--settle 2` the frame it holds is blue.
    @Test(arguments: [0, 1])
    func aFrameHeldBeforeTheFirstOneWrittenSettles(skip: Int) throws {
        let probe = scene { s, tick in s.background(tick == 0 ? .red : .blue) }
        probe.holds = true
        OllinApp.exportSettle = 2
        defer { OllinApp.exportSettle = 1 }
        var held: [[Int]] = []
        _ = try OllinApp.renderFrames(probe, frames: 2, fps: 30, skipSeconds: Double(skip) / 30) { rendered, _ in
            let pixels = Pixels(try #require(rendered.image))
            held.append([pixels.channel(0, 16, 16), pixels.channel(2, 16, 16)])
        }
        #expect(held == [[0, 255], [0, 255]], "skipping \(skip): the held frames read \(held) as red and blue")
    }

    /// A sketch that stops its loop on a frame the export did not render (a
    /// frame before the first one written, whose picture builds on nothing)
    /// is written as that frame, not as the last frame that happened to be
    /// rendered before it.
    @Test func aHeldExportHoldsTheFrameTheSketchStoppedOn() throws {
        let probe = scene { s, tick in
            if tick == 0 {
                if s.feedback == nil { s.feedback = s.makeFeedback() }
                s.withFeedback(s.feedback!) { _ in s.background(.red) }
                s.background(.red)
            } else {
                s.background(.white)
                s.noLoop()
            }
        }
        var greens: [UInt8] = []
        _ = try OllinApp.renderFrames(probe, frames: 2, fps: 30, skipSeconds: 3.0 / 30) { rendered, _ in
            let at = 16 * rendered.bytesPerRow + 16 * 4 + 1
            greens.append(rendered.pixels.load(fromByteOffset: at, as: UInt8.self))
        }
        #expect(greens == [255, 255], "the held frames have green \(greens), which is the red frame's when 0")
    }

    /// A kept canvas takes the frame a spatial video holds once. Two half
    /// coats of white over black leave three quarters of the light, byte 225;
    /// the held frame rendered a second time would add a third coat.
    @Test func aHeldSpatialVideoAddsItsFrameToAKeptCanvasOnce() throws {
        let probe = scene(prepare: { s in
            s.background(.black)
            s.noClear()
        }) { s, tick in
            s.noStroke(); s.fill(Color(white: 1, alpha: 0.5)); s.drawRect(0, 0, 32, 32)
            if tick == 1 { s.noLoop() }
        }
        var grays: [Int] = []
        _ = try OllinApp.renderStereoFrames(probe, frames: 2, fps: 30, skipSeconds: 3.0 / 30,
                                            geometry: .automatic) { pair, _ in
            grays.append(Pixels(pair.left).gray(16, 16))
        }
        #expect(grays.count == 2 && grays.allSatisfy { abs($0 - 225) <= 2 }, "the held frames read \(grays)")
    }

    /// Counts its own steps on the GPU, and stops its loop on its second
    /// draw. The step adds to its buffer in place, as a particle system's
    /// does, so a step run twice shows (a simulation that writes a second
    /// texture from the first gives the same answer however often it runs).
    final class Stepper: Sketch {
        override var canvasSize: CanvasSize { .square(16) }
        let steps = ComputeBuffer<Float>(count: 4)
        private let step = ComputeKernel(entry: "count_a_step", """
            kernel void count_a_step(device float *steps [[buffer(0)]],
                                     uint id [[thread_position_in_grid]]) {
                if (id >= 4) { return; }
                steps[id] += 1.0;
            }
        """)
        private var draws = 0
        override func setup() { draws = 0 }
        override func draw() {
            background(.black)
            compute(step, over: steps)
            draws += 1
            if draws == 2 { noLoop() }
        }
    }

    enum Drive: String, CaseIterable, CustomTestStringConvertible {
        case still, sequence, subframeStill, spatialVideo
        var testDescription: String { rawValue }
    }

    /// The frame a sketch stops its loop on is rendered once, which runs its
    /// compute steps once, whichever export holds it and however many frames
    /// before the first one written it stopped: two draws are two steps.
    @Test(arguments: Drive.allCases)
    func theFrameASketchStopsOnIsSteppedOnce(_ drive: Drive) throws {
        let sketch = Stepper()
        switch drive {
        case .still:
            _ = try OllinApp.image(of: sketch, frame: 3)
        case .sequence:
            _ = try OllinApp.renderFrames(sketch, frames: 2, fps: 30, skipSeconds: 3.0 / 30) { _, _ in }
        case .subframeStill:
            _ = try SubframeExportTests.render(sketch, frame: 3, subframes: 4)
        case .spatialVideo:
            _ = try OllinApp.renderStereoFrames(sketch, frames: 2, fps: 30, skipSeconds: 3.0 / 30,
                                                geometry: .automatic) { _, _ in }
        }
        let counted = try #require(sketch.steps.snapshot())
        #expect(counted.allSatisfy { $0 == 2 }, "\(drive): two draws ran \(counted.first ?? -1) steps")
    }
}
