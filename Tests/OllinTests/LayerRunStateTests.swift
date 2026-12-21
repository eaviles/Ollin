@testable import Ollin
import CoreGraphics
import Foundation
import Metal
import MetalKit
import QuartzCore
import Testing

/// What the renderer keeps from frame to frame belongs to one run of one
/// sketch, and what a read hands back belongs to the layer and the frame that
/// asked. A run started over begins from nothing, whichever layers the sketch
/// still holds; a kept canvas that is kept again begins a new pile; and a
/// `snapshot()` is the answer to the same layer's call of the frame before, or
/// nothing.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct LayerRunStateTests {
    typealias Probe = EffectInvariantTests.Probe
    typealias Frame = EffectInvariantTests.Frame

    private func square(_ s: Sketch, _ column: Int) {
        s.noStroke(); s.fill(.white); s.drawRect(Double(column) * 8, 0, 8, 8)
    }

    private func cell(_ f: Frame, _ column: Int) -> Double { f.value(column * 8 + 4, 4, 0) }

    private func cells(_ f: Frame) -> [Double] { (0 ..< 4).map { cell(f, $0) } }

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

    // MARK: A run started over

    enum Carried: String, CaseIterable, CustomTestStringConvertible {
        case feedbackLayer, accumulator, field, keptCanvas
        var testDescription: String { rawValue }
    }

    /// A sketch that makes its layer on first use holds the same layer through
    /// a second run. The first run draws columns 0 and 1 and the second 2 and
    /// 3, on one renderer: the second run's picture holds its own columns.
    @Test(arguments: Carried.allCases)
    func aRunStartedOverCarriesNothingIn(_ kind: Carried) throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var runs = 0, tick = 0
        probe.prepare = { s in
            runs += 1
            tick = 0
            if kind == .keptCanvas {
                s.background(.black)
                s.noClear()
            }
        }
        probe.body = { s in
            let column = (runs - 1) * 2 + tick
            tick += 1
            switch kind {
            case .feedbackLayer:
                if s.feedback == nil { s.feedback = s.makeFeedback() }
                s.background(.black)
                s.withFeedback(s.feedback!) { previous in
                    s.drawImage(previous, 0, 0)
                    self.square(s, column)
                }
                s.drawImage(s.feedback!.image, 0, 0)
            case .accumulator:
                if s.accumulator == nil { s.accumulator = s.makeAccumulator() }
                s.background(.black)
                s.withAccumulator(s.accumulator!) { self.square(s, column) }
                s.drawImage(s.accumulator!.sum, 0, 0)
            case .field:
                if s.field == nil { s.field = s.makeSimField(LayerDepthTests.showsItsMarks) }
                s.background(.black)
                s.withField(s.field!) { self.square(s, column) }
                s.drawImage(s.field!.image, 0, 0)
            case .keptCanvas:
                self.square(s, column)
            }
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        renderer.capturesLinearFrame = true
        var pictures: [[Double]] = []
        for _ in 0 ..< 2 {
            _ = try OllinApp.renderImage(of: probe, frame: 1, fps: 60, renderer: renderer)
            pictures.append(cells(frame(try #require(renderer.lastLinearFrame))))
        }
        #expect(pictures[0][0] > 0.9 && pictures[0][1] > 0.9, "\(kind): the first run drew \(pictures[0])")
        #expect(pictures[1][2] > 0.9 && pictures[1][3] > 0.9, "\(kind): the second run drew \(pictures[1])")
        #expect(pictures[1][0] < 0.02 && pictures[1][1] < 0.02,
                "\(kind): the second run shows the first run's columns, \(pictures[1])")
    }

    /// A read asked on the first frame of a run started over has no answer:
    /// the last answer the drawer holds is the run before's.
    @Test func aRunStartedOverHoldsNoAnswerToARead() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var answered: [Bool] = []
        probe.body = { s in
            // Made on first use, so the second run reads the very same layer.
            if s.layer == nil { s.layer = s.makeRenderTarget() }
            s.background(.black)
            s.withTarget(s.layer!) { self.square(s, 1) }
            answered.append(s.layer!.snapshot() != nil)
        }
        _ = try OllinApp.image(of: probe, frame: 2)
        #expect(answered == [false, true, true])
        answered.removeAll()
        _ = try OllinApp.image(of: probe, frame: 1)
        #expect(answered == [false, true], "the second run's reads were answered \(answered)")
    }

    // MARK: The pile

    /// A canvas that was kept, then cleared each frame, then kept again starts
    /// a new pile: what it held before the clearing is gone.
    @Test func thePileStartsOverWhenTheCanvasIsKeptAgain() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var tick = 0
        probe.body = { s in
            switch tick {
            case 0: s.noClear(); s.background(.black); self.square(s, 0)
            case 1: self.square(s, 1)
            case 2: s.clearEachFrame(); s.background(.black)
            default: s.noClear(); self.square(s, 3)
            }
            tick += 1
        }
        let got = cells(try EffectInvariantTests.render(probe, frame: 3))
        #expect(got[3] > 0.98, "the square drawn onto the new pile reads \(got[3])")
        #expect(got[0] < 0.02 && got[1] < 0.02, "the old pile came back: \(got)")
    }

    /// Two widget pictures of one moment's drawing are the same picture: each
    /// is a run of its own, on a renderer the timeline shares.
    @Test func widgetPicturesAreEachARunOfTheirOwn() throws {
        final class Veil: Sketch {
            override var canvasSize: CanvasSize { .square(32) }
            override func setup() { background(.black); noClear() }
            override func draw() {
                noStroke()
                fill(Color(white: 1, alpha: 0.5))
                drawRect(0, 0, 32, 32)
            }
        }
        let frames = OllinApp.widgetFrames(size: .square(32), count: 2) { Veil() }
        try #require(frames.count == 2)
        let grays = frames.map { Int(pixels(of: $0.image)[(16 * 32 + 16) * 4 + 1]) }
        #expect(grays[0] == grays[1], "two pictures of one veil read \(grays)")
    }

    /// A layer the sketch no longer holds gives its storage back on the next
    /// frame, whether or not that frame fills a layer of its own.
    @Test func aLayerThatIsGoneLetsGoOfItsStorageOnAFrameThatFillsNone() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var tick = 0
        probe.body = { s in
            if tick == 0 {
                s.feedback = s.makeFeedback()
                s.withFeedback(s.feedback!) { _ in self.square(s, 0) }
            } else {
                s.feedback = nil       // the frames from here on fill no layer
            }
            tick += 1
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        probe.setCanvasSize(width: 32, height: 32)
        try probe.runSetup()
        var held: [Int] = []
        for index in 0 ..< 3 {
            probe.advance(time: Double(index) / 30, deltaTime: 1.0 / 30, frameRate: 30)
            probe.performDraw()
            _ = renderer.renderedFrame(of: probe.drawer, viewport: SIMD2<Float>(repeating: 32), width: 32, height: 32)
            held.append(renderer.feedbackSlots.count)
        }
        #expect(held == [1, 0, 0], "the layer's storage, frame by frame: \(held)")
    }

    // MARK: A read answers its own layer's call of the frame before

    /// Two kept layers, the first read on even frames only: the second's read
    /// is the second's picture on every frame, whatever its place among the
    /// frame's reads.
    @Test func aReadIsAnsweredForItsOwnLayer() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var kept: [RenderTarget] = []
        probe.prepare = { s in kept = [s.makeRenderTarget(), s.makeRenderTarget()] }
        probe.body = { s in
            s.background(.black)
            s.withTarget(kept[0]) { self.square(s, 0) }
            s.withTarget(kept[1]) { self.square(s, 1) }
            if s.frameCount % 2 == 1 { _ = kept[0].snapshot() }
            if let picture = kept[1].snapshot() { s.drawImage(picture, 0, 0, 32, 32) }
        }
        let shownFrames = try series(probe, frames: 5)
        try #require(shownFrames.count == 5)
        for (index, shown) in shownFrames.enumerated().dropFirst() {
            let got = cells(shown)
            #expect(got[1] > 0.9 && got[0] < 0.02,
                    "frame \(index): the second layer's read shows \(got), and it holds column 1")
        }
    }

    /// Layers made anew each frame are answered by the call that reads them: a
    /// read of the first that comes and goes leaves the second's answer its own.
    @Test func aReadOfALayerMadeEachFrameIsAnsweredByItsCall() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        probe.body = { s in
            s.background(.black)
            let first = s.makeRenderTarget(), second = s.makeRenderTarget()
            s.withTarget(first) { self.square(s, 0) }
            s.withTarget(second) { self.square(s, 1) }
            if s.frameCount % 2 == 1 { _ = first.snapshot() }
            if let picture = second.snapshot() { s.drawImage(picture, 0, 0, 32, 32) }
        }
        let shownFrames = try series(probe, frames: 5)
        try #require(shownFrames.count == 5)
        for (index, shown) in shownFrames.enumerated().dropFirst() {
            let got = cells(shown)
            #expect(got[1] > 0.9 && got[0] < 0.02,
                    "frame \(index): the second layer's read shows \(got), and it holds column 1")
        }
    }

    /// A read answers from the frame before. After a frame that did not ask,
    /// or one that drew nothing into the layer, there is no frame before's
    /// answer, and an older one is not handed back in its place.
    @Test(arguments: ["a frame that did not ask", "a frame that drew nothing into the layer"])
    func aReadIsNeverOlderThanTheFrameBefore(_ gap: String) throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var answered: [Bool] = []
        probe.prepare = { s in s.layer = s.makeRenderTarget() }
        probe.body = { s in
            s.background(.black)
            let quiet = s.frameCount == 3
            if !quiet || gap == "a frame that did not ask" { s.withTarget(s.layer!) { self.square(s, 1) } }
            if quiet && gap == "a frame that did not ask" { return }
            answered.append(s.layer!.snapshot() != nil)
        }
        _ = try series(probe, frames: 5)
        // Frames 1 to 5. The third is the quiet one.
        let want = gap == "a frame that did not ask"
            ? [false, true, false, true]          // 1, 2, 4, 5: the fourth has no answer from the third
            : [false, true, true, false, true]    // the fourth has none: the third filled nothing
        #expect(answered == want, "\(gap): the reads were answered \(answered)")
    }

    /// A sequence that starts late renders the frames it skips when a read
    /// answers from them, as a still does: each frame's read is answered by the
    /// frame before it, whose square stands one column back.
    @Test func aSkippedFrameIsRenderedForTheReadThatFollowsIt() throws {
        var answered: [Bool] = []
        func probe() -> Probe {
            let probe = Probe()
            probe.holds = false
            probe.side = 32
            var tick = 0
            probe.prepare = { s in s.layer = s.makeRenderTarget() }
            probe.body = { s in
                s.background(.black)
                s.withTarget(s.layer!) { self.square(s, tick) }
                let picture = s.layer!.snapshot()
                answered.append(picture != nil)
                if let picture { s.drawImage(picture, 0, 0, 32, 32) }
                tick += 1
            }
            return probe
        }
        let whole = try series(probe(), frames: 3)
        #expect(answered == [false, true, true])
        answered.removeAll()
        let late = try series(probe(), frames: 1, skip: 2)
        #expect(answered == [false, true, true], "with two frames skipped, the reads were answered \(answered)")
        let wholeLast = try #require(whole.last), lateFirst = try #require(late.first)
        #expect(cells(wholeLast)[1] > 0.9)
        #expect(cells(lateFirst)[1] > 0.9, "the frame after two skipped ones shows \(cells(lateFirst))")
    }

    /// A still with subframes renders the frames before it for a read as a
    /// sequence does: the same reads are answered on the way.
    @Test func aSubframeStillRendersTheFramesAReadAnswersFrom() throws {
        let still = LayerReadbackTests.SnapshotMarker()
        let report = HeadlessFrameReportTests.Report()
        still.extend(report)
        _ = try SubframeExportTests.render(still, frame: 2, subframes: 2)
        #expect(still.seen.prefix(3) == [nil, 1, 2], "on the way to a still of frame 2, the reads saw \(still.seen)")
        // Two frames on the way and two moments of the frame asked for, each rendered and reported.
        #expect(report.infos.count == 4, "\(report.infos.count) rendered frames were reported")
    }

    // MARK: A run started over, where the sketch can see it

    /// On the first frame of a run started over, a layer the sketch still holds
    /// shows nothing before its block is opened, counts no pass, and reads
    /// nothing back: the handles the sketch kept do not show the run before.
    @Test func aRunStartedOverShowsAndCountsNothingOfTheRunBefore() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var runs = 0
        var counts: [Int] = [], fieldRead: [Bool] = [], countsInSetup: [Int] = []
        probe.prepare = { s in
            runs += 1
            if let kept = s.accumulator { countsInSetup.append(kept.passes) }
        }
        probe.body = { s in
            if s.feedback == nil {
                s.feedback = s.makeFeedback()
                s.accumulator = s.makeAccumulator()
                s.field = s.makeSimField(LayerDepthTests.showsItsMarks)
            }
            s.background(.black)
            if runs == 1 {
                s.withFeedback(s.feedback!) { _ in self.square(s, 0) }
                s.withAccumulator(s.accumulator!) { self.square(s, 1) }
                s.withField(s.field!) { self.square(s, 2) }
            } else {
                counts.append(s.accumulator!.passes)
                fieldRead.append(s.field!.snapshot() != nil)
            }
            // Drawn with no block opened in the second run, each added to the
            // others (a field's picture is opaque).
            s.blendMode(.add)
            s.drawImage(s.feedback!.image, 0, 0)
            s.drawImage(s.feedback!.previous, 0, 0)
            s.drawImage(s.accumulator!.image, 0, 0)
            s.drawImage(s.field!.image, 0, 0)
            s.blendMode(.normal)
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        renderer.capturesLinearFrame = true
        _ = try OllinApp.renderImage(of: probe, frame: 1, fps: 60, renderer: renderer)
        let first = cells(frame(try #require(renderer.lastLinearFrame)))
        #expect(first[0] > 0.9 && first[1] > 0.9 && first[2] > 0.9, "the first run drew \(first)")
        _ = try OllinApp.renderImage(of: probe, frame: 0, fps: 60, renderer: renderer)
        let second = cells(frame(try #require(renderer.lastLinearFrame)))
        #expect(second.allSatisfy { $0 < 0.02 }, "the second run's first frame shows the run before: \(second)")
        #expect(counts == [0], "the accumulator counted \(counts) passes before the second run added any")
        #expect(countsInSetup == [0], "the second run's setup() read \(countsInSetup) passes")
        #expect(fieldRead == [false], "the field was read back before the second run stepped it")
    }

    /// The histories the renderer and the drawer keep for the passes that work
    /// from the frame before are one run's too: the first frame of the next run
    /// finds none of them.
    @Test func aRunStartedOverForgetsTheHistories() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        let sketch = Sketch()
        sketch.setCanvasSize(width: 32, height: 32)
        let drawer = sketch.drawer
        drawer.beginRun()
        drawer.beginFrame()
        drawer.camera(.perspective(eye: Vector3(0, 0, 5), target: .zero))
        drawer.endFrame()
        renderer.noteRun(of: drawer)
        let texture = try #require(renderer.makeFloatResolve(width: 4, height: 4))
        func slot() -> MetalRenderer.SSRHistorySlot { MetalRenderer.SSRHistorySlot(a: texture, b: texture, w: 4, h: 4) }
        renderer.taaHistory = slot(); renderer.rtReflectHistory = slot(); renderer.causticsHistory = slot()
        renderer.ssrHistorySlots[.init(source: "here", occurrence: 0)] = slot()
        renderer.giState = MetalRenderer.GIProbeState(irrA: texture, irrB: texture, depA: texture, depB: texture,
                                                      offA: texture, offB: texture)
        // A frame of the same run keeps them all, and the camera of the frame before.
        drawer.beginFrame()
        #expect(drawer.previousSketchCamera != nil)
        drawer.camera(.perspective(eye: Vector3(0, 0, 5), target: .zero))
        drawer.endFrame()
        renderer.noteRun(of: drawer)
        #expect(renderer.taaHistory != nil && renderer.giState != nil && renderer.ssrHistorySlots.count == 1)
        // The next run keeps none, and its first frame has no camera before it.
        drawer.beginRun()
        drawer.beginFrame()
        #expect(drawer.previousCamera3D == nil, "the camera of the run before is the first frame's camera before")
        drawer.endFrame()
        renderer.noteRun(of: drawer)
        #expect(renderer.taaHistory == nil && renderer.rtReflectHistory == nil && renderer.causticsHistory == nil)
        #expect(renderer.ssrHistorySlots.isEmpty)
        #expect(renderer.giState == nil, "the bounced light's probes are the run before's")
    }

    /// A picture the sketch saved of a layer that keeps one (`feedback.image`)
    /// holds the layer after the feedback itself is gone. It shows nothing of
    /// the run before either.
    @Test func aSavedPictureOfALayerThatIsGoneShowsNothingOfTheRunBefore() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var runs = 0
        var saved: Image?
        weak var owner: Feedback?
        probe.prepare = { _ in runs += 1 }
        probe.body = { s in
            s.background(.black)
            if runs == 1, saved == nil {
                let feedback = s.makeFeedback()
                owner = feedback
                s.withFeedback(feedback) { _ in self.square(s, 0) }
                saved = feedback.image
            }
            if let saved { s.drawImage(saved, 0, 0) }
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        renderer.capturesLinearFrame = true
        _ = try OllinApp.renderImage(of: probe, frame: 2, fps: 60, renderer: renderer)
        #expect(owner == nil, "the feedback layer is gone, and its picture is all the sketch holds")
        _ = try OllinApp.renderImage(of: probe, frame: 0, fps: 60, renderer: renderer)
        let second = cells(frame(try #require(renderer.lastLinearFrame)))
        #expect(second[0] < 0.02, "the saved picture shows the run before: \(second)")
    }

    /// A combine whose second layer holds nothing yet, a feedback layer no
    /// block has drawn into, reads it as empty: the base is still there.
    @Test func aCombineWithALayerThatHoldsNothingYetKeepsItsBase() throws {
        let probe = Probe()
        probe.side = 32
        probe.prepare = { s in s.feedback = s.makeFeedback() }
        probe.body = { s in
            s.background(.black)
            let base = s.makeRenderTarget()
            s.withTarget(base) { self.square(s, 1) }
            s.drawImage(base.combined(with: s.feedback!, .mix(amount: 0)).image, 0, 0)
        }
        let got = cells(try EffectInvariantTests.render(probe))
        #expect(got[1] > 0.9, "the base's square reads \(got[1]) through the combine")
    }

    /// The drawer's list of what keeps a picture does not grow with the layers
    /// a sketch makes and lets go of.
    @Test func theListOfWhatKeepsAPictureLetsGoOfWhatIsGone() {
        let sketch = Sketch()
        sketch.setCanvasSize(width: 16, height: 16)
        for _ in 0 ..< 1000 { _ = sketch.makeFeedback() }
        #expect(sketch.drawer.keptPicturesListed < 200, "\(sketch.drawer.keptPicturesListed) entries for layers that are gone")
    }

    /// A restart in the window shows no made frame of the run before: one
    /// still waiting to be presented is dropped with the run.
    @Test func aRestartDropsAFrameStillWaitingToBeShown() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let sketch = Sketch()
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 32, height: 32), device: device)
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        sketch.setCanvasSize(width: 32, height: 32)
        let runner = SketchRunner(sketch: sketch, view: view, device: device)
        let waiting = try #require(runner.renderer.makeFloatResolve(width: 4, height: 4))
        runner.renderer.heldFrame = waiting
        runner.restart(variation: 3)
        #expect(runner.renderer.heldFrame == nil)
    }

    /// `setup()` run again in place, for an asset that changed on disk, is not
    /// a new run: the clock goes on, and so does the picture.
    @Test func aSetupRunAgainInPlaceKeepsThePicture() throws {
        final class Pile: Sketch {
            override var canvasSize: CanvasSize { .square(64) }
            override func setup() { noClear() }
            override func draw() {
                if frameCount == 1 { background(.black) }
                noStroke(); fill(.white)
                drawRect(Double(frameCount - 1) * 16, 0, 16, 16)
            }
        }
        final class Sink: SketchExtension {
            var images: [CGImage] = []
            var wantsRenderedFrame: Bool { true }
            func frameRendered(_ sketch: Sketch, image: CGImage) { images.append(image) }
        }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let sketch = Pile()
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), device: device)
        view.drawableSize = CGSize(width: 64, height: 64)
        view.colorPixelFormat = sketch.colorOutput.drawablePixelFormat
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        sketch.setCanvasSize(width: 64, height: 64)
        let sink = Sink()
        sketch.extend(sink)
        let runner = SketchRunner(sketch: sketch, view: view, device: device)
        runner.draw(in: view)
        runner.rerunSetup()
        runner.draw(in: view)
        withExtendedLifetime(runner) {
            let deadline = CACurrentMediaTime() + 10
            while sink.images.count < 2 {
                if CACurrentMediaTime() > deadline { break }
                RunLoop.current.run(until: Date().addingTimeInterval(0.005))
            }
        }
        let last = try #require(sink.images.count == 2 ? sink.images.last : nil)
        let bytes = pixels(of: last)
        let columns = (0 ..< 2).map { Int(bytes[(8 * last.width + $0 * 16 + 8) * 4 + 1]) }
        #expect(columns[0] > 240 && columns[1] > 240, "after a setup run again, the two squares read \(columns)")
    }

    // MARK: Storage

    /// A read's buffer is let go once the read is delivered. An export delivers
    /// each frame's reads itself and never turns the run loop, so nothing that
    /// waits on the run loop may hold one.
    @Test func aReadIsLetGoOnceItIsDelivered() throws {
        let probe = Probe()
        probe.holds = false
        probe.side = 32
        var tick = 0
        probe.prepare = { s in s.layer = s.makeRenderTarget() }
        probe.body = { s in
            // A read on even frames, nothing at all on odd ones.
            if tick % 2 == 0 {
                s.withTarget(s.layer!) { self.square(s, 0) }
                _ = s.layer!.snapshot()
            }
            tick += 1
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        OllinApp.isRenderingHeadless = true
        defer { OllinApp.isRenderingHeadless = false }
        probe.setCanvasSize(width: 32, height: 32)
        try probe.runSetup()
        final class Weak { weak var buffer: MTLBuffer? }
        var seen: [Weak] = []
        for index in 0 ..< 8 {
            autoreleasepool {
                probe.advance(time: Double(index) / 30, deltaTime: 1.0 / 30, frameRate: 30)
                probe.performDraw()
                _ = renderer.renderedFrame(of: probe.drawer, viewport: SIMD2<Float>(repeating: 32), width: 32, height: 32)
                renderer.finishPendingLayerReadbacks()
                if index % 2 == 0, let buffer = renderer.readbackBuffers.last {
                    let weak = Weak(); weak.buffer = buffer; seen.append(weak)
                }
            }
        }
        try #require(seen.count == 4)
        let alive = seen.filter { $0.buffer != nil }.count
        #expect(alive <= 1, "\(alive) of 4 reads' buffers are still held after the frames that let them go")
    }

    // MARK: The page

    /// The web page records a pile kept again as a new one, as the Mac draws it.
    @Test func thePageStartsANewPileWhenTheCanvasIsKeptAgain() throws {
        final class OffAndOn: Sketch {
            override var canvasSize: CanvasSize { .square(32) }
            override func draw() {
                switch frameCount {
                case 1: noClear(); background(.black)
                case 2: clearEachFrame(); background(.black)
                default: noClear()
                }
                noStroke(); fill(.white)
                drawRect(Double(frameCount - 1) * 8, 0, 8, 8)
            }
        }
        let recording = try OllinApp.recordWebFrames(of: OffAndOn(), frames: 4, fps: 30, controls: false)
        // The fourth frame goes on piling: it starts from what the third left.
        #expect(recording.frames.map { $0.clear != nil } == [true, true, true, false],
                "the frames that start from the background: \(recording.frames.map { $0.clear != nil })")
    }

    /// The page cannot read a layer back on any frame, the ones it skips
    /// included: the export stops there and names the call.
    @Test func thePageRefusesAReadInTheFramesItSkips() throws {
        final class ReadsEarly: Sketch {
            override var canvasSize: CanvasSize { .square(32) }
            override func draw() {
                background(.black)
                let layer = makeRenderTarget()
                withTarget(layer) { noStroke(); fill(.white); drawRect(0, 0, 8, 8) }
                drawImage(layer.image, 0, 0)
                if frameCount <= 2 { _ = layer.snapshot() }
            }
        }
        #expect {
            _ = try OllinApp.recordWebFrames(of: ReadsEarly(), frames: 1, fps: 30, skipSeconds: 2.0 / 30,
                                             controls: false)
        } throws: { error in
            (error as? WebExportRefusal)?.call.contains("snapshot") == true
        }
    }
}
