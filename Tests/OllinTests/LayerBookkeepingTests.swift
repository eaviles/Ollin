import Foundation
import Metal
import Testing
@testable import Ollin

/// What a layer holds, read from the sketch's own code: a layer shows what this
/// frame drew into it, whichever layer the sketch opened first; a layer no
/// frame drew into is empty; a persistent layer's last frame is its last
/// frame on a frame that leaves it alone. Each reading is the linear frame, as
/// in `EffectInvariantTests`, whose probe and reader these use.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct LayerBookkeepingTests {
    typealias Probe = EffectInvariantTests.Probe
    typealias Frame = EffectInvariantTests.Frame

    private func render(side: Int = 32, _ body: @escaping @MainActor (Probe) -> Void) throws -> Frame {
        try EffectInvariantTests.render(side: side, body)
    }

    /// A sketch that runs frame after frame, every frame rendered: `tick` counts
    /// the frames drawn, and a feedback layer nothing reads keeps the drive
    /// rendering the frames before the one asked for.
    private func running(side: Int = 32, frame: Int, feedback: Bool = false, accumulator: Bool = false,
                         layers: Int = 0, notes: Notes? = nil,
                         _ body: @escaping @MainActor (Probe, Int, [RenderTarget]) -> Void) throws -> Frame {
        let probe = Probe(); probe.holds = false; probe.side = side
        defer { notes?.said = probe.drawer.drawerNotes }
        var tick = 0
        var kept: [RenderTarget] = []
        var drive: Feedback?
        probe.prepare = { s in
            if feedback { s.feedback = s.makeFeedback() }
            if accumulator { s.accumulator = s.makeAccumulator() }
            kept = (0 ..< layers).map { _ in s.makeRenderTarget() }
            drive = s.makeFeedback(scale: 0.25)
        }
        probe.body = { s in
            s.background(.clear)
            if let drive { s.withFeedback(drive) { _ in } }
            body(s, tick, kept)
            tick += 1
        }
        return try EffectInvariantTests.render(probe, frame: frame)
    }

    /// What the sketch's drawer said to its author over a run.
    final class Notes { var said: Set<String> = [] }

    private func square(_ s: Sketch, _ column: Int, row: Int = 0) {
        s.noStroke(); s.fill(.white); s.drawRect(Double(column) * 8, Double(row) * 8, 8, 8)
    }

    /// Alpha at the middle of the 8-pixel cell at `column`, `row`.
    private func cell(_ f: Frame, _ column: Int, _ row: Int = 0) -> Double {
        f.value(column * 8 + 4, row * 8 + 4, 3)
    }

    // MARK: The order layers are filled in

    /// A feedback layer that draws a plain layer opened after it shows that
    /// layer's picture of this frame.
    @Test func aFeedbackLayerCanShowALayerOpenedAfterIt() throws {
        let f = try running(frame: 2, feedback: true) { s, tick, _ in
            let fb = s.feedback!, later = s.makeRenderTarget()
            s.withFeedback(fb) { _ in s.drawImage(later.image, 0, 0) }
            s.withTarget(later) { self.square(s, tick) }
            s.drawImage(fb.image, 0, 0)
        }
        #expect(cell(f, 2) > 0.99 && cell(f, 1) == 0, "this frame's square reads \(cell(f, 2)), the frame before's \(cell(f, 1))")
    }

    /// A feedback layer's block that draws a filter's result made the same frame
    /// shows it: last frame blurred and drawn back is `previous` in a layer, that
    /// layer filtered, and the result drawn in the block.
    @Test func aFeedbackBlockShowsAFiltersResultOfTheSameFrame() throws {
        let f = try running(frame: 2, feedback: true) { s, tick, _ in
            let fb = s.feedback!, last = s.makeRenderTarget()
            s.withTarget(last) { s.drawImage(fb.previous, 0, 0) }
            s.withFeedback(fb) { _ in
                s.drawImage(last.filtered(.invert()).filtered(.invert()).image, 0, 0)
                self.square(s, tick)
            }
            s.drawImage(fb.image, 0, 0)
        }
        // Every frame's square is still there: each frame drew the one before back.
        #expect(cell(f, 0) > 0.99 && cell(f, 1) > 0.99 && cell(f, 2) > 0.99,
                "the three frames' squares read \(cell(f, 0)), \(cell(f, 1)), \(cell(f, 2))")
    }

    /// A plain layer that draws an accumulator's mean shows the mean with this
    /// frame's pass in it.
    @Test func aLayerShowsAnAccumulatorsMeanOfTheSameFrame() throws {
        func shown(throughALayer: Bool) throws -> Frame {
            try running(frame: 0, accumulator: true) { s, tick, _ in
                let acc = s.accumulator!
                let copy = s.makeRenderTarget()
                if throughALayer { s.withTarget(copy) { s.drawImage(acc.image, 0, 0) } }
                s.withAccumulator(acc) { self.square(s, 1) }
                s.drawImage(throughALayer ? copy.image : acc.image, 0, 0)
            }
        }
        let direct = try shown(throughALayer: false), copied = try shown(throughALayer: true)
        #expect(cell(direct, 1) > 0.99)
        #expect(copied.worst(against: direct).by == 0, "through a layer the first frame's mean reads \(cell(copied, 1))")
    }

    /// A chain of three layers opened in the reverse of the order they read in
    /// shows the last link's picture in the first, with a filter in the chain
    /// or without one.
    @Test(arguments: [true, false])
    func aChainOpenedBackwardsIsFilledForwards(throughAFilter: Bool) throws {
        let f = try render { s in
            s.background(.clear)
            let a = s.makeRenderTarget(), b = s.makeRenderTarget(), c = s.makeRenderTarget()
            s.withTarget(a) { s.drawImage(b.image, 0, 0); self.square(s, 0) }
            s.withTarget(b) {
                s.drawImage((throughAFilter ? c.filtered(.invert()).filtered(.invert()) : c).image, 0, 0)
                self.square(s, 1)
            }
            s.withTarget(c) { self.square(s, 2) }
            s.drawImage(a.image, 0, 0)
        }
        #expect(cell(f, 0) > 0.99 && cell(f, 1) > 0.99 && cell(f, 2) > 0.99,
                "the three squares read \(cell(f, 0)), \(cell(f, 1)), \(cell(f, 2))")
    }

    /// Two layers that draw each other's image are not a hang: the one opened
    /// first is drawn first and shows the other as the frame before left it.
    @Test func twoLayersThatDrawEachOtherAreAFrameLateOnOneEdge() throws {
        let notes = Notes()
        let f = try running(frame: 2, layers: 2, notes: notes) { s, tick, kept in
            let a = kept[0], b = kept[1]
            s.withTarget(a) { s.drawImage(b.image, 0, 8); self.square(s, tick, row: 0) }
            s.withTarget(b) { s.drawImage(a.image, 0, 16); self.square(s, tick, row: 0) }
            s.drawImage(b.image, 0, 0)
        }
        // b holds its own square of this frame (row 0), a's of this frame (row 2),
        // and through a, its own of the frame before (row 3, a column back).
        #expect(cell(f, 2, 0) > 0.99, "b's own square")
        #expect(cell(f, 2, 2) > 0.99, "a's square of this frame, read through b: \(cell(f, 2, 2))")
        #expect(cell(f, 1, 3) > 0.99 && cell(f, 2, 3) == 0,
                "b as a saw it: the frame before's square reads \(cell(f, 1, 3)), this frame's \(cell(f, 2, 3))")
        // The author is told once which layer went first, over three frames.
        let said = notes.said.filter { $0.hasPrefix("Two layers draw each other's picture in one frame") }
        #expect(said.count == 1 && said.first?.contains("a plain layer (32 by 32) is drawn first here") == true, "\(notes.said)")
    }

    // MARK: A layer nothing drew into

    /// A layer kept from `setup()` that a frame draws nothing into is empty on
    /// that frame, on the canvas and as the other layer of a combine.
    @Test func aKeptLayerNoFrameDrewIntoIsEmpty() throws {
        let f = try running(frame: 1, layers: 1) { s, tick, kept in
            if tick == 0 { s.withTarget(kept[0]) { self.square(s, 0) } }
            s.drawImage(kept[0].image, 0, 0)
            let base = s.makeRenderTarget()
            s.withTarget(base) { self.square(s, 3, row: 3) }
            s.drawImage(base.combined(with: kept[0], .mix(amount: 0.5)).image, 0, 8)
        }
        #expect(cell(f, 0, 0) == 0, "the kept layer's last picture reads \(cell(f, 0, 0)) on the canvas")
        #expect(cell(f, 0, 1) == 0, "and \(cell(f, 0, 1)) through a mix of a half")
    }

    /// A filter over a layer nothing drew into is the filter over a layer whose
    /// block drew nothing.
    @Test func aFilterOverALayerNothingDrewIntoIsTheFilterOverAnEmptyLayer() throws {
        func shown(opened: Bool) throws -> Frame {
            try render { s in
                s.background(.clear)
                let layer = s.makeRenderTarget()
                if opened { s.withTarget(layer) {} }
                s.drawImage(layer.filtered(.develop(exposure: 1, ground: Color(linear: 0.25, green: 0.25, blue: 0.25))).image, 0, 0)
            }
        }
        let opened = try shown(opened: true), never = try shown(opened: false)
        #expect(opened.value(16, 16, 3) > 0.99, "the ground reaches an empty layer")
        #expect(never.worst(against: opened).by == 0, "over a layer never opened the ground reads \(never.value(16, 16, 3))")
    }

    // MARK: A persistent layer on a frame that leaves it alone

    /// `previous` on a frame with no block is what the last block drew.
    @Test func previousOnAFrameWithNoBlockIsTheLastFrameDrawn() throws {
        let f = try running(frame: 3, feedback: true) { s, tick, _ in
            let fb = s.feedback!
            if tick < 3 { s.withFeedback(fb) { _ in self.square(s, tick) } }
            s.drawImage(fb.previous, 0, 0)
            s.drawImage(fb.image, 0, 8)
        }
        #expect(cell(f, 2, 1) > 0.99, "`image` holds the last block's square")
        #expect(cell(f, 2, 0) > 0.99 && cell(f, 1, 0) == 0,
                "`previous` reads the last block's square at \(cell(f, 2, 0)) and the one before at \(cell(f, 1, 0))")
    }

    /// What `previous` names at the top of an encode: the front of the pair,
    /// and on a second encode of a frame whose first encode drew the block and
    /// flipped the pair, the texture that first encode read.
    @Test func previousIsResolvedBeforeAnyPassOfTheFrame() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        let sketch = Probe(), drawer = sketch.drawer
        let fb = sketch.makeFeedback(width: 4, height: 4)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4,
                                                                  mipmapped: false)
        let a = try #require(device.makeTexture(descriptor: descriptor))
        let b = try #require(device.makeTexture(descriptor: descriptor))
        let slot = MetalRenderer.FeedbackSlot(a: a, b: b, w: 4, h: 4, format: .rgba16Float, owner: fb)
        renderer.feedbackSlots[ObjectIdentifier(fb)] = slot
        // A frame is a new one when the drawer has begun another since the
        // last encode (its own count of frames, not the sketch's frame count).
        var last: UInt32?
        func begin(frame: UInt32) {
            if frame != last { drawer.beginFrame(); drawer.endFrame(); last = frame }
            drawer.setComputeFrame(resolution: SIMD2(4, 4), mouse: .zero, time: 0, dt: 0, frameCount: frame)
            renderer.beginStatefulEncode(drawer)
            renderer.resolveFeedbackFronts()
        }
        begin(frame: 0)
        #expect(fb.previousLayer.texture === a, "the front of a fresh pair")
        // As the frame's block does: draw into the back, stamp the pair, flip it.
        slot.writtenIn = renderer.statefulEncodeSerial
        slot.flipped.toggle()
        begin(frame: 0)
        #expect(renderer.statefulEncodeIsRepeat)
        #expect(fb.previousLayer.texture === a, "a second encode of the frame reads what the first read")
        begin(frame: 1)
        #expect(fb.previousLayer.texture === b, "the next frame, with or without a block, reads what the block drew")
        begin(frame: 1)
        #expect(fb.previousLayer.texture === b, "and its second encode too, when no block flipped the pair")
    }

    /// A run started over on the same drawer counts its frames from 1 again,
    /// and its first frame is still a new frame to the renderer: the layers
    /// step. Told by the sketch's frame count, that frame read as a second
    /// encode of the old run's frame 1 and stepped nothing.
    @Test func aFrameCountThatStartsOverIsStillANewFrame() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        let drawer = Probe().drawer
        func encode(frameCount: UInt32, newFrame: Bool) {
            if newFrame { drawer.beginFrame(); drawer.endFrame() }
            drawer.setComputeFrame(resolution: SIMD2(4, 4), mouse: .zero, time: 0, dt: 0, frameCount: frameCount)
            renderer.beginStatefulEncode(drawer)
        }
        encode(frameCount: 1, newFrame: true)
        let stepped = renderer.statefulEncodeSerial
        encode(frameCount: 1, newFrame: false)
        #expect(renderer.statefulEncodeIsRepeat && renderer.statefulEncodeSerial == stepped, "a second encode of one frame is a repeat")
        // The run starts over: the count is 1 again, on a frame the drawer began anew.
        encode(frameCount: 1, newFrame: true)
        #expect(!renderer.statefulEncodeIsRepeat, "the first frame of a run started over was taken for a repeat")
        #expect(renderer.statefulEncodeSerial == stepped + 1)
    }

    /// A filter's result belongs to the frame that asked for it. Kept in a
    /// property and drawn on a later frame it draws nothing, a filter over it
    /// makes nothing, and a note says so once.
    @Test func aResultKeptPastItsFrameDrawsNothing() throws {
        var saved: RenderTarget?
        let notes = Notes()
        let f = try running(frame: 2, notes: notes) { s, tick, _ in
            let layer = s.makeRenderTarget()
            s.withTarget(layer) { self.square(s, 0) }
            // An inverted picture keeps its alpha, which is what the cells read.
            if tick == 0 { saved = layer.filtered(.invert()) }
            s.drawImage(saved!.image, 0, 0)                               // row 0
            s.drawImage(saved!.filtered(.invert()).image, 0, 8)           // row 1: a new filter over it
            s.drawImage(layer.filtered(.invert()).image, 8, 16)           // row 2: one made this frame
        }
        #expect(cell(f, 1, 2) > 0.99, "a result made this frame draws")
        #expect(cell(f, 0, 0) == 0, "the kept result reads \(cell(f, 0, 0))")
        #expect(cell(f, 0, 1) == 0, "a filter over the kept result reads \(cell(f, 0, 1))")
        #expect(notes.said.filter { $0.contains("kept from an earlier frame") }.count == 1, "the notes were \(notes.said)")
    }

    /// A snapshot of a layer the frame drew nothing into is nothing, and never
    /// the picture an earlier frame left under the same handle.
    @Test func aSnapshotOfALayerTheFrameLeftAloneIsNothing() throws {
        var answered: [Bool] = []
        _ = try running(frame: 3, layers: 1) { s, tick, kept in
            // A call answers with what the frame before asked for.
            answered.append(kept[0].snapshot() != nil)
            if tick == 0 { s.withTarget(kept[0]) { self.square(s, 0) } }
        }
        #expect(answered == [false, true, false, false],
                "frame by frame a snapshot answered \(answered): only the first frame drew into the layer")
    }

    /// The slit scan's delay map is a read like any other. A map that is a
    /// layer's picture is filled before the filter that reads it, whichever was
    /// recorded first, and a map layer the frame drew nothing into is filled
    /// empty.
    @Test func aSlitScansDelayMapIsFilledBeforeTheScan() {
        var scan: RenderTarget?, map: RenderTarget?
        let drawn = scheduled { s, _ in
            let scene = s.makeRenderTarget(), delays = s.makeRenderTarget()
            s.withTarget(scene) { self.square(s, 0) }
            scan = scene.filtered(.slitScan(s.makeLayerHistory(capacity: 4), delay: .map(delays.image)))
            s.withTarget(delays) { self.square(s, 1) }
            map = delays
        }
        let order = drawn.order.map(ObjectIdentifier.init)
        let scanAt = order.firstIndex(of: ObjectIdentifier(scan!)), mapAt = order.firstIndex(of: ObjectIdentifier(map!))
        #expect(scanAt != nil && mapAt != nil && mapAt! < scanAt!, "the map is filled at \(String(describing: mapAt)), the scan at \(String(describing: scanAt))")

        var kept: RenderTarget?
        let leftAlone = scheduled { s, _ in
            let scene = s.makeRenderTarget(), delays = s.makeRenderTarget()
            s.withTarget(scene) { self.square(s, 0) }
            _ = scene.filtered(.slitScan(s.makeLayerHistory(capacity: 4), delay: .map(delays.image)))
            kept = delays
        }
        #expect(leftAlone.unopened.contains { $0 === kept! }, "a map nothing drew into is not filled empty")
    }

    /// A layer that lights the scene is read like a picture: on a frame that
    /// draws nothing into it, it is empty, and the scene is lit by an empty
    /// layer, the same as on a frame that opened it and drew nothing.
    @Test func anEnvironmentFedALayerTheFrameLeftAloneIsLitByAnEmptyLayer() throws {
        func ball(emptyBlock: Bool) throws -> Frame {
            try running(side: 64, frame: 1, layers: 1) { s, tick, kept in
                let fed = kept[0]
                if tick == 0 { s.withTarget(fed) { s.background(.red) } }
                else if emptyBlock { s.withTarget(fed) {} }
                s.environment(.feed(fed))
                s.camera(.perspective(eye: Vector3(0, 0, 4)))
                s.material(.polishedMetal)
                s.drawSphere(radius: 1)
            }
        }
        let skipped = try ball(emptyBlock: false), blank = try ball(emptyBlock: true)
        #expect(blank.value(32, 32, 3) > 0.99, "the ball is drawn")
        #expect(blank.value(32, 32, 0) < 0.05, "lit by an empty layer the ball's red reads \(blank.value(32, 32, 0))")
        #expect(skipped.worst(against: blank).by < 0.01,
                "the ball still reflects the frame before: red \(skipped.value(32, 32, 0))")
    }

    /// A feedback layer's `background` holds through a second block of the frame.
    @Test func aFeedbackLayersBackgroundHoldsThroughASecondBlock() throws {
        let f = try running(frame: 1, feedback: true) { s, tick, _ in
            let fb = s.feedback!
            s.withFeedback(fb) { _ in s.background(Color(linear: 0, green: 0, blue: 0.5)) }
            s.withFeedback(fb) { _ in self.square(s, 0) }
            s.drawImage(fb.image, 0, 0)
        }
        #expect(cell(f, 0) > 0.99, "the second block's square")
        #expect(abs(f.value(20, 20, 2) - 0.5) < 0.002, "the first block's background reads \(f.value(20, 20, 2)) after the second")
    }

    // MARK: compose under a transform

    /// A `compose` block under a rotation, a scale, or a symmetry draws where
    /// the same drawing would without it.
    @Test(arguments: [0, 1, 2])
    func composeUnderAnyTransformDrawsWhereTheDrawingWould(which: Int) throws {
        func shown(composed: Bool) throws -> Frame {
            try render(side: 64) { s in
                s.background(.clear)
                @MainActor func mark() { s.noStroke(); s.fill(.white); s.drawRect(8, 4, 12, 6) }
                @MainActor func drawn() { if composed { s.compose { s.layer { mark() } } } else { mark() } }
                switch which {
                case 0: s.translate(32, 32); s.rotate(.pi / 2); drawn()
                case 1: s.scale(2); drawn()
                default: s.translate(32, 32); s.symmetry(4); drawn()
                }
            }
        }
        let direct = try shown(composed: false), composed = try shown(composed: true)
        #expect(direct.sum(3) > 50)
        #expect(composed.mean(against: direct) < 0.002,
                "compose strays from the drawing by a mean of \(composed.mean(against: direct)), holding \(composed.sum(3)) of alpha against \(direct.sum(3))")
    }

    // MARK: background inside a layer

    /// A wipe in a layer's second block takes the layer's earlier marks and
    /// nothing of the canvas's, drawn before, between, or after its blocks.
    @Test func aWipeInALaterBlockLeavesTheCanvasItsRuns() throws {
        let f = try render { s in
            s.background(.clear)
            let layer = s.makeRenderTarget()
            self.square(s, 0)
            s.withTarget(layer) { self.square(s, 1) }
            self.square(s, 2)
            s.withTarget(layer) { s.background(.clear); self.square(s, 3) }
            s.drawImage(layer.image, 0, 8)
        }
        #expect(cell(f, 0) > 0.99 && cell(f, 2) > 0.99, "the canvas's own squares read \(cell(f, 0)) and \(cell(f, 2))")
        #expect(cell(f, 1) == 0 && cell(f, 3) == 0, "nothing of the layer's is on the canvas's row")
        #expect(cell(f, 3, 1) > 0.99 && cell(f, 1, 1) == 0,
                "the layer holds its second block's square (\(cell(f, 3, 1))) and not its first's (\(cell(f, 1, 1)))")
    }

    /// A wipe inside a clip leaves the clip in force for what the block draws
    /// next, in the block that opened the clip and with another layer's runs
    /// recorded inside it.
    @Test(arguments: [false, true])
    func aWipeInsideAClipKeepsTheClip(aroundAnotherLayer: Bool) throws {
        let f = try render { s in
            s.background(.clear)
            let layer = s.makeRenderTarget(), inner = s.makeRenderTarget()
            s.withTarget(layer) {
                s.withClip(Rectangle(x: 0, y: 0, width: 16, height: 16)) {
                    self.square(s, 0)
                    if aroundAnotherLayer { s.withTarget(inner) { self.square(s, 3, row: 3) } }
                    s.background(.clear)
                    s.noStroke(); s.fill(.white); s.drawRect(0, 0, 32, 32)
                }
            }
            s.drawImage(layer.image, 0, 0)
            s.drawImage(inner.image, 0, 0)
        }
        #expect(cell(f, 0, 0) > 0.99 && cell(f, 1, 1) > 0.99, "inside the clip the fill reads \(cell(f, 0, 0))")
        #expect(cell(f, 2, 0) == 0 && cell(f, 0, 2) == 0, "outside the clip it reads \(cell(f, 2, 0)) and \(cell(f, 0, 2))")
        #expect(cell(f, 3, 3) == (aroundAnotherLayer ? 1 : 0), "the other layer's square reads \(cell(f, 3, 3))")
    }

    /// A wipe in a feedback layer's second block takes the first block's marks.
    @Test func aWipeInAFeedbackLayersSecondBlockTakesTheFirst() throws {
        let f = try running(frame: 1, feedback: true) { s, _, _ in
            let fb = s.feedback!
            s.withFeedback(fb) { _ in self.square(s, 0) }
            s.withFeedback(fb) { _ in s.background(.clear); self.square(s, 1) }
            s.drawImage(fb.image, 0, 0)
        }
        #expect(cell(f, 1) > 0.99 && cell(f, 0) == 0, "the second block's square reads \(cell(f, 1)), the first's \(cell(f, 0))")
    }

    // MARK: A layer the renderer makes

    /// A block on a filter's result, a generated pattern, or a layer's depth
    /// is skipped, and the sketch's author is told once why.
    @Test func drawingIntoALayerTheRendererMakesIsSkippedAndSaid() throws {
        var ran = 0
        func shown(drawingIntoTheResult: Bool) throws -> (Frame, Set<String>) {
            let probe = Probe(); probe.side = 32
            probe.body = { s in
                s.background(.clear)
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { self.square(s, 0) }
                let result = layer.filtered(.invert())
                if drawingIntoTheResult {
                    s.withTarget(result) { ran += 1; self.square(s, 2) }
                    s.withTarget(layer.combined(with: result, .mix())) { ran += 1 }
                    s.withTarget(layer.depth) { ran += 1 }
                    s.withTarget(s.generate(.checkers())) { ran += 1 }
                }
                s.drawImage(result.image, 0, 0)
            }
            let frame = try EffectInvariantTests.render(probe)
            return (frame, probe.drawer.drawerNotes)
        }
        let (plain, quiet) = try shown(drawingIntoTheResult: false)
        let (drawn, notes) = try shown(drawingIntoTheResult: true)
        #expect(ran == 0, "\(ran) of the four blocks ran")
        #expect(drawn.worst(against: plain).by == 0, "the result is the filter's alone")
        let said = notes.filter { $0.hasPrefix("withTarget on a layer the renderer makes") }
        #expect(said.count == 1 && quiet.allSatisfy { !$0.hasPrefix("withTarget on") }, "the notes read \(notes)")
    }

    // MARK: An accumulator's reset

    /// `passes` after a `reset()`: nothing when the reset comes ahead of the
    /// frame's block or between frames, the frame's own passes when it comes
    /// after the block.
    @Test func resetKeepsOnlyThePassesOfTheFrameItIsCalledIn() {
        let sketch = Probe(), drawer = sketch.drawer
        let acc = sketch.makeAccumulator()
        drawer.beginFrame()
        drawer.withAccumulator(acc, passes: 1) {}
        drawer.endFrame()
        #expect(acc.passes == 1)
        acc.reset()   // between frames, as an input hook would
        #expect(acc.passes == 0 && acc.passesAtRecord == 0 && acc.needsClear)
        drawer.beginFrame()
        drawer.withAccumulator(acc, passes: 1) {}
        #expect(acc.passes == 1)
        drawer.withAccumulator(acc, passes: 2) {}
        acc.reset()   // after the frame's blocks
        #expect(acc.passes == 3 && acc.passesAtRecord == 3 && acc.needsClear, "the frame's own three passes: \(acc.passes)")
        drawer.endFrame()
        drawer.beginFrame()
        acc.reset()   // ahead of the block
        #expect(acc.passes == 0)
        drawer.withAccumulator(acc, passes: 1) {}
        #expect(acc.passes == 1 && acc.passesAtRecord == 1)
        drawer.endFrame()
    }

    // MARK: The fill order, as recorded

    /// One frame recorded on a fresh sketch, and the order its layers fill in.
    private func scheduled(_ record: (Probe, Drawer) -> Void) -> LayerSchedule {
        let sketch = Probe(), drawer = sketch.drawer
        drawer.beginFrame()
        record(sketch, drawer)
        drawer.endFrame()
        return drawer.layerSchedule()
    }

    private func same(_ got: [RenderTarget], _ want: [RenderTarget]) -> Bool {
        got.map(ObjectIdentifier.init) == want.map(ObjectIdentifier.init)
    }

    /// A frame in which no layer reads a later one is filled by kind (plain
    /// layers, feedback layers, accumulators, then filters), in recorded order
    /// within a kind.
    @Test func aFrameWithNothingToWaitForIsFilledByKind() {
        var want: [RenderTarget] = []
        let schedule = scheduled { s, d in
            let a = s.makeRenderTarget(), b = s.makeRenderTarget()
            let fb = s.makeFeedback(), acc = s.makeAccumulator()
            d.withFeedback(fb) { _ in }
            d.withTarget(a) {}
            let op = a.filtered(.invert())
            d.withAccumulator(acc, passes: 1) {}
            d.withTarget(b) {}
            want = [a, b, fb.writeLayer, acc.writeLayer, op]
        }
        #expect(same(schedule.order, want))
        #expect(schedule.early.isEmpty && schedule.unopened.isEmpty && schedule.earlyNote == nil)
    }

    /// A layer goes after the layers it reads, whatever was opened first, and
    /// a filter of it after that.
    @Test func aLayerIsFilledAfterTheLayersItReads() {
        var want: [RenderTarget] = []
        let schedule = scheduled { s, d in
            let a = s.makeRenderTarget(), b = s.makeRenderTarget(), acc = s.makeAccumulator()
            d.withTarget(a) { s.drawImage(b.image, 0, 0); s.drawImage(acc.image, 0, 0) }
            let op = a.filtered(.invert())
            d.withTarget(b) {}
            d.withAccumulator(acc, passes: 1) {}
            want = [b, acc.writeLayer, a, op]
        }
        #expect(same(schedule.order, want))
        #expect(schedule.early.isEmpty)
    }

    /// A kept batch is read for the layers its own runs draw: a layer it is
    /// replayed into is filled after the layer the batch pictures, whichever
    /// block was opened first, as it would be had the draws been made there.
    @Test func aLayerIsFilledAfterTheLayersAKeptBatchInItReads() {
        var want: [RenderTarget] = []
        let schedule = scheduled { s, d in
            let a = s.makeRenderTarget(), b = s.makeRenderTarget()
            let kept = s.makeBatch { s.drawImage(b.image, 0, 0) }
            d.withTarget(a) { s.drawBatch(kept) }
            d.withTarget(b) {}
            want = [b, a]
        }
        #expect(same(schedule.order, want))
        #expect(schedule.early.isEmpty)
    }

    /// A batch kept from an earlier frame is read for its layer on the frame
    /// that replays it, where nothing else names the layer: the frame fills the
    /// layer empty, as it does for a direct draw of a layer no block opened,
    /// and the batch does not show what the layer last held.
    @Test func aBatchKeptFromAnEarlierFrameBringsItsLayerIntoTheFrameThatReplaysIt() {
        let sketch = Probe(), drawer = sketch.drawer
        drawer.beginFrame()
        let layer = sketch.makeRenderTarget()
        let kept = sketch.makeBatch { sketch.drawImage(layer.image, 0, 0) }
        drawer.endFrame()
        drawer.beginFrame()
        sketch.drawBatch(kept)
        drawer.endFrame()
        let schedule = drawer.layerSchedule()
        #expect(same(schedule.unopened, [layer]))
        #expect(same(schedule.order, [layer]))
    }

    /// The same in pixels: a kept batch that pictures a layer opened later,
    /// replayed into a layer opened first, shows that layer's picture of this
    /// frame beside the first layer's own square.
    @Test func aKeptBatchShowsTheLayerItPicturesAsThisFrameDrewIt() throws {
        let f = try render { s in
            s.background(.clear)
            let a = s.makeRenderTarget(), b = s.makeRenderTarget()
            let kept = s.makeBatch { s.drawImage(b.image, 0, 0) }
            s.withTarget(a) { s.drawBatch(kept); self.square(s, 0) }
            s.withTarget(b) { self.square(s, 1) }
            s.drawImage(a.image, 0, 0)
        }
        #expect(cell(f, 0) > 0.99 && cell(f, 1) > 0.99, "the two squares read \(cell(f, 0)), \(cell(f, 1))")
    }

    /// A kept batch that pictures a layer the frame never opened puts that
    /// layer in the frame, to be filled empty, as a direct draw of it does.
    @Test func aKeptBatchOnTheCanvasBringsInTheLayerItPictures() {
        var read: [RenderTarget] = []
        let schedule = scheduled { s, _ in
            let b = s.makeRenderTarget()
            let kept = s.makeBatch { s.drawImage(b.image, 0, 0) }
            s.drawBatch(kept)
            read = [b]
        }
        #expect(same(schedule.unopened, read))
        #expect(same(schedule.order, read))
    }

    /// Two layers that read each other: the one that comes first by kind and
    /// record order goes early, and the note names it.
    @Test func layersThatReadEachOtherPutOneEarlyAndSayWhich() {
        var want: [RenderTarget] = [], first: [RenderTarget] = []
        let plain = scheduled { s, d in
            let a = s.makeRenderTarget(), b = s.makeRenderTarget()
            d.withTarget(a) { s.drawImage(b.image, 0, 0) }
            d.withTarget(b) { s.drawImage(a.image, 0, 0) }
            want = [a, b]; first = [a]
        }
        #expect(same(plain.order, want) && same(plain.early, first))
        let note = plain.earlyNote ?? ""
        #expect(note.contains("a plain layer (") && note.contains(") is drawn first here"), "\(note)")
        // A feedback layer opened first still goes after the plain layer it
        // reads, as it does in a frame with nothing to wait for.
        let mixed = scheduled { s, d in
            let fb = s.makeFeedback(), a = s.makeRenderTarget()
            d.withFeedback(fb) { _ in s.drawImage(a.image, 0, 0) }
            d.withTarget(a) { s.drawImage(fb.image, 0, 0) }
            want = [a, fb.writeLayer]; first = [a]
        }
        #expect(same(mixed.order, want) && same(mixed.early, first))
    }

    /// A layer that only waits on a circle is not where the circle is broken:
    /// `c` reads `a`, and `a` and `b` read each other, so one of those two
    /// goes early and `c` follows the one it reads.
    @Test func aCircleIsBrokenAtALayerOnIt() {
        var want: [RenderTarget] = [], first: [RenderTarget] = []
        let schedule = scheduled { s, d in
            let c = s.makeRenderTarget(), a = s.makeRenderTarget(), b = s.makeRenderTarget()
            d.withTarget(c) { s.drawImage(a.image, 0, 0) }
            d.withTarget(a) { s.drawImage(b.image, 0, 0) }
            d.withTarget(b) { s.drawImage(a.image, 0, 0) }
            want = [a, c, b]; first = [a]
        }
        #expect(same(schedule.order, want), "the order")
        #expect(same(schedule.early, first), "\(schedule.early.count) layers went early")
    }

    /// The order is worked out once for a frame that has been drawn, and
    /// again when the frame is recorded into after that.
    @Test func aFrameRecordedIntoAfterItClosedIsOrderedAgain() {
        let sketch = Probe(), drawer = sketch.drawer
        drawer.beginFrame()
        let a = sketch.makeRenderTarget()
        drawer.withTarget(a) {}
        drawer.endFrame()
        #expect(same(drawer.layerSchedule().order, [a]))
        let b = sketch.makeRenderTarget()
        drawer.withTarget(b) {}
        #expect(same(drawer.layerSchedule().order, [a, b]))
    }

    /// A frame that has been drawn is ordered once, however many ask and
    /// whatever they ask; a frame still open is ordered at every ask.
    @Test func aDrawnFramesOrderIsWorkedOutOnce() {
        let sketch = Probe(), drawer = sketch.drawer
        drawer.beginFrame()
        let a = sketch.makeRenderTarget()
        drawer.withTarget(a) {}
        let open = drawer.scheduleBuilds
        _ = drawer.layerSchedule()
        _ = drawer.layerSchedule()
        #expect(drawer.scheduleBuilds == open + 2)
        drawer.endFrame()
        let closed = drawer.scheduleBuilds
        _ = drawer.layerSchedule()
        _ = drawer.layerSchedule()
        _ = drawer.usesFeedback
        #expect(drawer.scheduleBuilds == closed + 1, "a drawn frame was ordered \(drawer.scheduleBuilds - closed) times")
    }

    /// A frame still being drawn is ordered each time it is asked: the layer
    /// that lights the scene can be named again, which changes what the
    /// frame reads and adds nothing to its lists.
    @Test func aFrameStillBeingDrawnIsOrderedEachTimeItIsAsked() {
        let sketch = Probe(), drawer = sketch.drawer
        drawer.beginFrame()
        let a = sketch.makeRenderTarget(), b = sketch.makeRenderTarget()
        sketch.environment(.feed(a))
        #expect(same(drawer.layerSchedule().unopened, [a]))
        sketch.environment(.feed(b))
        #expect(same(drawer.layerSchedule().unopened, [b]), "the first layer named is still the one read")
        drawer.endFrame()
    }

    /// What was worked out for a frame goes when the next frame begins, and
    /// with it the layers the frame made: on a frame with no layer nothing
    /// would otherwise replace it, and a layer made for one frame would keep
    /// its texture for as long as the sketch drew none.
    @Test func aFramesOrderLetsItsLayersGoWhenTheNextFrameBegins() {
        let sketch = Probe(), drawer = sketch.drawer
        weak var made: RenderTarget?
        drawer.beginFrame()
        do {
            let a = sketch.makeRenderTarget()
            made = a
            drawer.withTarget(a) {}
        }
        drawer.endFrame()
        #expect(drawer.layerSchedule().order.count == 1 && made != nil)
        drawer.beginFrame()
        drawer.endFrame()
        #expect(made == nil, "the frame's layer outlived the frame")
    }

    /// A plain layer that draws its own picture, or its own depth, inside its
    /// own block is a circle of one, and the note says what to use instead. A
    /// feedback layer that draws its own `image` reads storage it keeps, and
    /// is none.
    @Test func aLayerThatDrawsItselfIsACircleOfOne() {
        var itself: [RenderTarget] = []
        let picture = scheduled { s, d in
            let a = s.makeRenderTarget()
            d.withTarget(a) { s.drawImage(a.image, 0, 0) }
            itself = [a]
        }
        #expect(same(picture.selfReading, itself) && picture.early.isEmpty)
        let note = picture.selfNote ?? ""
        #expect(note.contains("a plain layer (") && note.contains("makeFeedback"), "\(note)")
        let depth = scheduled { s, d in
            let a = s.makeRenderTarget()
            d.withTarget(a) { s.drawImage(a.depth.image, 0, 0) }
            itself = [a]
        }
        #expect(same(depth.selfReading, itself))
        let kept = scheduled { s, d in
            let fb = s.makeFeedback(), acc = s.makeAccumulator()
            d.withFeedback(fb) { _ in s.drawImage(fb.image, 0, 0) }
            d.withAccumulator(acc, passes: 1) { s.drawImage(acc.image, 0, 0) }
        }
        #expect(kept.selfReading.isEmpty && kept.selfNote == nil)
    }

    /// Which early read, and which read of itself, can show a picture of the
    /// frame before: one of a plain layer made in an earlier frame. Layers
    /// made this frame have nothing to show yet.
    @Test func onlyAKeptLayerCanBeReadAsTheFrameBeforeLeftIt() {
        let sketch = Probe(), drawer = sketch.drawer
        let keptA = sketch.makeRenderTarget(), keptB = sketch.makeRenderTarget()
        drawer.beginFrame()
        drawer.withTarget(keptA) { sketch.drawImage(keptB.image, 0, 0) }
        drawer.withTarget(keptB) { sketch.drawImage(keptA.image, 0, 0) }
        #expect(drawer.layerSchedule().readsAKeptLayerEarly && !drawer.layerSchedule().aKeptLayerReadsItself)
        drawer.withTarget(keptA) { sketch.drawImage(keptA.image, 0, 0) }
        #expect(drawer.layerSchedule().aKeptLayerReadsItself)
        drawer.endFrame()
        let made = scheduled { s, d in
            let a = s.makeRenderTarget(), b = s.makeRenderTarget()
            d.withTarget(a) { s.drawImage(b.image, 0, 0); s.drawImage(a.image, 0, 0) }
            d.withTarget(b) { s.drawImage(a.image, 0, 0) }
        }
        #expect(made.early.count == 1 && made.selfReading.count == 1)
        #expect(!made.readsAKeptLayerEarly && !made.aKeptLayerReadsItself && !made.readsAFieldEarly)
        // A plain layer and a field that draw each other: the layer goes
        // first, and reads the field as the frame before left it.
        let withAField = scheduled { s, d in
            let a = s.makeRenderTarget(), field = s.makeSimField(.reactionDiffusion(feed: 0.037, kill: 0.06))
            d.withTarget(a) { s.drawImage(field.image, 0, 0) }
            d.withField(field) { s.drawImage(a.image, 0, 0) }
        }
        #expect(withAField.readsAFieldEarly && !withAField.readsAKeptLayerEarly)
    }

    /// A feedback layer's last frame is ready before the frame starts, so a
    /// layer that draws `previous` waits on nothing and the loop is no cycle.
    @Test func readingPreviousWaitsOnNothing() {
        var want: [RenderTarget] = []
        let schedule = scheduled { s, d in
            let fb = s.makeFeedback(), a = s.makeRenderTarget()
            d.withFeedback(fb) { _ in s.drawImage(a.image, 0, 0) }
            d.withTarget(a) { s.drawImage(fb.previous, 0, 0) }
            want = [a, fb.writeLayer]
        }
        #expect(same(schedule.order, want) && schedule.early.isEmpty)
    }

    /// A plain layer the frame reads and never opened is in the order, to be
    /// filled empty, with the clear color of a frame before taken off it; read
    /// through its depth it is the layer that joins.
    @Test func aLayerReadAndNeverOpenedIsFilledEmpty() {
        var want: [RenderTarget] = []
        var kept: RenderTarget!
        let onCanvas = scheduled { s, _ in
            kept = s.makeRenderTarget()
            kept.clearColor = .red
            s.drawImage(kept.image, 0, 0)
            want = [kept]
        }
        #expect(same(onCanvas.order, want) && same(onCanvas.unopened, want))
        #expect(kept.clearColor.alpha == 0, "the kept color reads \(kept.clearColor)")
        let throughDepth = scheduled { s, d in
            let base = s.makeRenderTarget(), scene = s.makeRenderTarget()
            d.withTarget(base) {}
            let op = base.combined(with: scene.depth, .mix())
            want = [base, scene, op]
        }
        #expect(same(throughDepth.order, want) && throughDepth.unopened.count == 1)
    }

    /// A run a wipe took reads nothing: the layer it drew is nothing to wait
    /// for, and a layer only such a run read is not filled on its account.
    @Test func aWipedRunReadsNothing() {
        var want: [RenderTarget] = []
        let schedule = scheduled { s, d in
            let a = s.makeRenderTarget(), b = s.makeRenderTarget(), never = s.makeRenderTarget()
            // The first block's runs cannot be cut off the lists once another
            // layer has drawn, so the wipe hands them to no surface in place.
            d.withTarget(a) { s.drawImage(b.image, 0, 0); s.drawImage(never.image, 0, 0) }
            d.withTarget(b) { s.drawImage(a.image, 0, 0) }
            d.withTarget(a) { s.background(.clear) }
            want = [a, b]
        }
        #expect(same(schedule.order, want), "the order")
        #expect(schedule.early.isEmpty, "\(schedule.early.count) layers went early")
        #expect(schedule.unopened.isEmpty, "\(schedule.unopened.count) layers were filled empty for a wiped run")
    }
}
