import Foundation
import Metal
import MetalKit
import Testing
@testable import Ollin

/// A glow, a shadow, and the variable blurs where the effect invariants do not
/// look: at the canvas's edge, on a canvas that is kept, on the smallest marks,
/// and at the settings a sketch can reach by accident. Read in linear light
/// before the present pass, like those.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct GlowAndBlurTests {
    typealias Probe = EffectInvariantTests.Probe
    typealias Frame = EffectInvariantTests.Frame

    private static func render(side: Int = 96, wide: Int = 0,
                               _ body: @escaping @MainActor (Probe) -> Void) throws -> Frame {
        try EffectInvariantTests.render(side: side, wide: wide, body)
    }

    // MARK: The canvas's edge

    /// Draw `marks` in a layer, filter it, and draw it back, on a canvas that ends
    /// at 96 and on one that runs on to 192: the first 96 columns must agree. The
    /// marks end at 95 at most, since a shape's soft edge reaches into the pixel
    /// after it, and the wider canvas would hold light the cut one does not.
    private static func edgeError(_ filter: Filter, _ marks: @escaping @MainActor (Probe) -> Void) throws
        -> (by: Double, x: Int, y: Int, channel: Int) {
        func go(_ wide: Int) throws -> Frame {
            try render(side: 96, wide: wide) { s in
                s.background(.clear)
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { s.noStroke(); marks(s) }
                s.drawImage(layer.filtered(filter).image, 0, 0)
            }
        }
        let cut = try go(96), open = try go(192)
        return cut.worst(against: open, x: 0..<96, y: 0..<96)
    }

    /// A mark that touches the edge glows as it would with room beyond it: what is
    /// past the canvas is nothing, not the border's own pixels over and over.
    /// One shadow is carried wholly past the edge, and what its blur spreads back
    /// still shows.
    @Test(arguments: [Filter.bloom(threshold: 0.3, radius: 12), .halation(threshold: 0.3, radius: 12),
                      .dropShadow(offset: Vector2(24, 0), radius: 8, color: .red),
                      .dropShadow(offset: Vector2(-50, 12), radius: 1, color: .red),
                      .dropShadow(offset: Vector2(-10, 0), radius: 8, color: .red),
                      .innerShadow(offset: Vector2(0, 0), radius: 8, color: .red),
                      .innerShadow(offset: Vector2(-6, 0), radius: 8, color: .red),
                      .innerShadow(offset: Vector2(5.5, -3.25), radius: 8, color: .red)])
    func aMarkOnTheEdgeIsReadAsIfTheCanvasRanOn(_ filter: Filter) throws {
        let off = try Self.edgeError(filter) { s in s.fill(.white); s.drawRect(76, 30, 19, 36) }
        #expect(off.by < 0.01, "off by \(off.by) at (\(off.x), \(off.y)) in channel \(off.channel)")
    }

    /// A shadow moved out of the canvas leaves it empty, at whatever distance, and
    /// one moved nearly that far still shows what its blur spreads back.
    @Test(arguments: [94.0, 100, 140, 5_000, 1e9, -94, -140, -1e9])
    func aShadowMovedOffTheCanvasIsGone(_ far: Double) throws {
        func go(_ filter: Filter?) throws -> Frame {
            try Self.render { s in
                s.background(.clear)
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { s.noStroke(); s.fill(.white); s.drawRect(1, 1, 94, 60) }
                s.drawImage(filter.map { layer.filtered($0).image } ?? layer.image, 0, 0)
            }
        }
        for radius in [0.0, 4, 1e9] {
            let moved = try go(.innerShadow(offset: Vector2(far, 0), radius: radius, color: .black))
            let near = far > 0 ? 95 - 2 : 2
            // The widest blur is twice the canvas across, and leaves 4% of the ink in view.
            if abs(far) > 130 || radius > 100 { #expect(moved.value(near, 48) < (radius > 100 ? 0.05 : 0.01)) }
            let dropped = try go(.dropShadow(offset: Vector2(0, far), radius: radius, color: .red))
            // Below the box the canvas is clear, so a shadow there would show.
            if abs(far) > 130 && radius < 100 { #expect(dropped.value(48, 80, 3) < 0.01) }
            #expect(dropped.value(48, 48, 1) > 0.99)
        }
        #expect(try go(nil).value(48, 48) > 0.99)
    }

    /// The same on a whole frame, through the live window's pass as well as an export's.
    @Test func aLightLeavingTheCanvasTakesItsGlowWithIt() throws {
        var glows: [Double] = []
        for step in 0..<12 {
            let x = 80 + Double(step) * 2.0
            func light(_ filter: Filter?) throws -> Double {
                try Self.render(side: 96) { s in
                    s.background(.black); s.noStroke(); s.fill(.white); s.drawCircle(x, 48, 5)
                    if let filter { s.postProcess(filter) }
                }.sum()
            }
            glows.append(try light(.bloom(radius: 12)) - light(nil))
        }
        for (before, after) in zip(glows, glows.dropFirst()) {
            #expect(after <= before * 1.02, "the glow rose on its way out: \(glows)")
        }
        #expect(glows[0] > 20)
        #expect(glows.last! < 0.5)
    }

    /// The plain blur still reads its border as running on, so a picture blurred to
    /// its edge keeps its tone there.
    @Test func aBlurredFieldKeepsItsToneAtTheCorners() throws {
        let frame = try Self.render { s in
            s.background(Color(linear: 0.5, green: 0.5, blue: 0.5)); s.postProcess(.gaussianBlur(radius: 12))
        }
        for (x, y) in [(0, 0), (95, 0), (48, 95), (95, 95), (48, 48)] {
            #expect(abs(frame.value(x, y) - 0.5) < 0.003)
        }
    }

    // MARK: A kept canvas

    /// Whole-frame filters run over a canvas that is kept, and the pile they read
    /// never takes their result in: three faint passes under an invert are the
    /// inverse of three passes, not an invert of an invert.
    @Test func aFilterOverAKeptCanvasReadsThePileAndLeavesItAlone() throws {
        func frame(_ last: Int, _ filter: Filter?) throws -> Frame {
            let probe = Probe(); probe.holds = false
            probe.prepare = { s in s.noClear(); s.background(.black) }
            probe.body = { s in
                s.blendMode(.add); s.noStroke(); s.fill(Color(linear: 0.1, green: 0.1, blue: 0.1))
                s.drawRect(24, 24, 48, 48)
                if let filter { s.postProcess(filter) }
            }
            return try EffectInvariantTests.render(probe, frame: last)
        }
        let plain = try frame(2, nil), bloomed = try frame(2, .bloom(threshold: 0.05, radius: 6))
        #expect(plain.value(48, 48) > 0.25)
        #expect(bloomed.value(20, 48) > 0.02, "no glow beside the mark")
        #expect(bloomed.value(48, 48) < plain.value(48, 48) * 2.02, "the glow went into the pile")
        let inverted = try frame(2, .invert())
        #expect(inverted.value(4, 4) > 0.99)
        #expect(inverted.value(48, 48) < 0.9)
        let twice = try frame(2, nil).value(48, 48)
        #expect(abs(Color.linearToSrgb(twice) + Color.linearToSrgb(inverted.value(48, 48)) - 1) < 0.01)
    }

    /// What is drawn over the frame stays over the filter on a kept canvas too.
    @Test func anOverlayOnAKeptCanvasIsNotFiltered() throws {
        let frame = try Self.render { s in
            s.noClear(); s.background(.black)
            s.postProcess(.invert())
            s.withOverlay { s.noStroke(); s.fill(.red); s.drawRect(30, 30, 30, 30) }
        }
        #expect(frame.value(4, 4) > 0.99)
        #expect(frame.value(45, 45, 0) > 0.99 && frame.value(45, 45, 1) < 0.01)
    }

    /// In a window the same filter runs, at the window's own scale: a blur over a
    /// kept canvas is the one over a canvas cleared every frame, in a window of the
    /// canvas's size and in one of twice that.
    @Test(arguments: [96, 192])
    func aWindowFiltersAKeptCanvasAtItsOwnScale(_ drawable: Int) throws {
        func shown(keeping: Bool) throws -> Frame {
            try EffectInvariantTests.window(side: 96, drawable: drawable) { s in
                if keeping { s.noClear() }
                s.background(.black); s.noStroke(); s.fill(.white); s.drawRect(44, 0, 8, 96)
                s.postProcess(.gaussianBlur(radius: 8))
            }
        }
        let kept = try shown(keeping: true), cleared = try shown(keeping: false)
        #expect(cleared.value(40, 48) > 0.1)
        // A window hands its frame over in 8 bits, so a step is 0.005 here.
        for x in [30, 40, 48, 60] {
            #expect(abs(kept.value(x, 48) - cleared.value(x, 48)) < 0.008, "column \(x) in a window of \(drawable)")
        }
    }

    // MARK: The variable blurs

    /// Where a variable blur is full it is `gaussianBlur`, from the first full row
    /// on, whichever way it runs, and on a finer layer as well. The fine detail
    /// before that row must not show through it.
    @Test(arguments: [0.0, Double.pi / 2, .pi, -.pi / 2, 0.6])
    func aProgressiveBlurIsTheGaussianFromWhereItIsFull(_ angle: Double) throws {
        func go(_ filter: Filter) throws -> Frame {
            try Self.render(side: 256) { s in
                s.background(.black); s.noStroke(); s.fill(.white)
                for i in 0..<8 { s.drawRect(Double(i) * 32 + 12, 0, 8, 256); s.drawRect(0, Double(i) * 32 + 12, 256, 8) }
                s.postProcess(filter)
            }
        }
        let full = try go(.gaussianBlur(radius: 14))
        let grown = try go(.progressiveBlur(angle: angle, start: 0.42, end: 0.5, radius: 14))
        // The canvas's own edge bends a slanted blur's reading of it, so stay inside.
        let reach = 0.5 * (abs(cos(angle)) + abs(sin(angle))) * 256
        var worst = 0.0
        for y in stride(from: 48, to: 208, by: 4) { for x in stride(from: 48, to: 208, by: 4) {
            let along = (Double(x) + 0.5 - 128) * cos(angle) + (Double(y) + 0.5 - 128) * sin(angle)
            guard (along + reach) / (2 * reach) >= 0.5 else { continue }
            worst = max(worst, abs(grown.value(x, y) - full.value(x, y)))
        } }
        #expect(worst < 0.012, "off by \(worst) where it is full, at an angle of \(angle)")
    }

    /// The tilt-shift's twin of the same statement, past its falloff.
    @Test(arguments: [0.0, 0.5])
    func aTiltShiftIsTheGaussianPastItsFalloff(_ angle: Double) throws {
        func go(_ filter: Filter) throws -> Frame {
            try Self.render(side: 256) { s in
                s.background(.black); s.noStroke(); s.fill(.white)
                for i in 0..<8 { s.drawRect(Double(i) * 32 + 12, 0, 8, 256); s.drawRect(0, Double(i) * 32 + 12, 256, 8) }
                s.postProcess(filter)
            }
        }
        let full = try go(.gaussianBlur(radius: 10))
        let tilted = try go(.tiltShift(focus: 0.5, angle: angle, band: 0.05, falloff: 0.08, radius: 10))
        var worst = 0.0
        for y in stride(from: 40, to: 216, by: 4) { for x in stride(from: 40, to: 216, by: 4) {
            let across = abs(-(Double(x) + 0.5 - 128) * sin(angle) + (Double(y) + 0.5 - 128) * cos(angle)) / 256
            guard across >= 0.131 else { continue }
            worst = max(worst, abs(tilted.value(x, y) - full.value(x, y)))
        } }
        #expect(worst < 0.012, "off by \(worst) past the falloff, at an angle of \(angle)")
    }

    /// Both passes are told the angle and which of the two they are, never a
    /// direction: a page eases the rows between two frames, and a direction eased
    /// from one way to the other passes through none at all.
    @Test func aPassIsToldItsAngleAndNotItsDirection() throws {
        for filter in [Filter.progressiveBlur(angle: 0.6), .tiltShift(angle: 0.6)] {
            let pair = try #require(filter.pairPass(width: 96, height: 96))
            #expect(pair.first.params.last == SIMD4(0, 0, 0, 0) && pair.second.params.last == SIMD4(1, 0, 0, 0))
            #expect(pair.first.params.dropLast() == pair.second.params.dropLast())
        }
    }

    /// A blur averages what it covers on a layer kept finer than the canvas: lines
    /// three texels apart come out as one gray, and none is stepped over.
    @Test(arguments: [2.0, 3.0])
    func aWideVariableBlurStepsOverNothing(_ scale: Double) throws {
        let frame = try Self.render(side: 96) { s in
            s.background(.black)
            let layer = s.makeRenderTarget(scale: scale)
            s.withTarget(layer) {
                s.background(.black); s.noStroke(); s.fill(.white)
                for i in stride(from: 0.0, to: 96 * scale, by: 3) { s.drawRect(i / scale, 0, 1 / scale, 96) }
            }
            s.drawImage(layer.filtered(.progressiveBlur(angle: 0, start: -0.002, end: -0.001, radius: 60)).image,
                        0, 0, 96 * scale, 96 * scale)
        }
        // Neighbors, not the whole row: the border repeats its own column, which tilts
        // the gray a little from one side to the other.
        let row = (30..<66).map { frame.value($0, 48) }
        let step = zip(row, row.dropFirst()).map { abs($0 - $1) }.max()!
        #expect(row.min()! > 0.2 && step < 0.01, "a step of \(step) between two pixels")
    }

    /// On a slant too, a pattern one pixel fine blurs to its mean. At 45 degrees a
    /// checkerboard keeps its color all along a pass, which is the hardest there is.
    @Test(arguments: [Double.pi / 4, 0.5])
    func aSlantedVariableBlurKeepsNoFineDetail(_ angle: Double) throws {
        let frame = try Self.render(side: 64) { s in
            s.background(.black); s.noStroke(); s.fill(.white)
            for y in 0..<64 { for x in 0..<64 where (x + y) % 2 == 0 { s.drawPoint(Double(x) + 0.5, Double(y) + 0.5) } }
            s.postProcess(.progressiveBlur(angle: angle, start: -0.002, end: -0.001, radius: 4))
        }
        let sharp = try Self.render(side: 64) { s in
            s.background(.black); s.noStroke(); s.fill(.white)
            for y in 0..<64 { for x in 0..<64 where (x + y) % 2 == 0 { s.drawPoint(Double(x) + 0.5, Double(y) + 0.5) } }
        }
        func swing(_ f: Frame) -> Double {
            var most = 0.0
            for y in 24..<40 { for x in 24..<39 { most = max(most, abs(f.value(x, y) - f.value(x + 1, y))) } }
            return most
        }
        #expect(swing(sharp) > 0.3)
        #expect(swing(frame) < 0.15 * swing(sharp), "\(swing(frame)) left of \(swing(sharp))")
    }

    /// A layer far narrower than its shadow's reach still holds it: what a blur
    /// spreads back from past the edge is the same as on a wide canvas.
    @Test func aNarrowLayersShadowIsNotCut() throws {
        func go(_ wide: Int) throws -> Frame {
            try Self.render(side: 96) { s in
                s.background(.clear)
                let layer = s.makeRenderTarget(width: wide, height: 96)
                s.withTarget(layer) { s.noStroke(); s.fill(.white); s.drawRect(1, 1, 14, 94) }
                s.drawImage(layer.filtered(.dropShadow(offset: Vector2(32, 0), radius: 16, color: .red)).image, 0, 0)
            }
        }
        let narrow = try go(17), open = try go(96)
        #expect(open.value(16, 48, 3) > 0.05)
        #expect(abs(narrow.value(16, 48, 3) - open.value(16, 48, 3)) < 0.01)
    }

    /// The widest blur the pair takes is as wide on a layer kept at twice the size,
    /// and at three times.
    @Test(arguments: [2.0, 3.0])
    func theWidestVariableBlurHoldsOnAFinerLayer(_ finer: Double) throws {
        func go(_ scale: Double, _ filter: Filter) throws -> Frame {
            try Self.render(side: 256) { s in
                s.background(.black)
                let layer = s.makeRenderTarget(scale: scale)
                s.withTarget(layer) { s.background(.black); s.noStroke(); s.fill(.white); s.drawCircle(128, 128, 40) }
                s.drawImage(layer.filtered(filter).image, 0, 0, 256, 256)
            }
        }
        let full = try go(finer, .gaussianBlur(radius: 80))
        let grown = try go(finer, .progressiveBlur(start: 0, end: 0.001, radius: 80))
        for x in [40, 128, 200, 248] {
            #expect(abs(grown.value(x, 128) - full.value(x, 128)) < 0.02 * full.value(128, 128), "column \(x)")
        }
    }

    // MARK: Halation's tint

    /// The halo is light in the tint's color, so a tint with no light in it, or no
    /// alpha, leaves what the layer is drawn over alone.
    @Test(arguments: [Color.clear, .black, Color(red: 1, green: 0.4, blue: 0.1, alpha: 0)])
    func aTintWithNoLightAddsNothing(_ tint: Color) throws {
        func go(_ filter: Filter?) throws -> Frame {
            try Self.render { s in
                s.background(.white)
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { s.noStroke(); s.fill(.white); s.drawRect(32, 0, 32, 96) }
                s.drawImage((filter.map { layer.filtered($0) } ?? layer).image, 0, 0)
            }
        }
        #expect(try go(.halation(radius: 8, tint: tint)).worst(against: go(nil)).by < 0.001)
    }

    /// A tint's alpha is the halo's strength, as a layer style's color's is.
    @Test func aTintsAlphaIsTheHalosStrength() throws {
        func beside(_ tint: Color, _ amount: Double) throws -> SIMD4<Double> {
            try Self.render { s in
                s.background(.clear)
                let layer = s.makeRenderTarget()
                s.withTarget(layer) { s.noStroke(); s.fill(.white); s.drawRect(32, 0, 32, 96) }
                s.drawImage(layer.filtered(.halation(amount: amount, radius: 8, tint: tint)).image, 0, 0)
            }.at(68, 48)
        }
        let half = try beside(Color(red: 1, green: 0.4, blue: 0.1, alpha: 0.5), 1)
        let less = try beside(Color(red: 1, green: 0.4, blue: 0.1), 0.5)
        #expect(half.x > 0.01)
        for c in 0..<4 { #expect(abs(half[c] - less[c]) < 0.001, "channel \(c): \(half) against \(less)") }
    }

    // MARK: Small lights

    /// With the threshold just over a dark ground, a light a pixel across keeps its
    /// glow wherever it falls on the pixel grid. (At the default threshold it does
    /// not: the cut is made pixel by pixel, and a small light's pixels dim as it
    /// slides between them.)
    @Test func aLowThresholdKeepsASmallLightsGlowSteady() throws {
        var shares: [Double] = []
        for phase in 0..<8 {
            func light(_ filter: Filter?) throws -> Double {
                try Self.render(side: 64) { s in
                    s.background(.black); s.noStroke(); s.fill(.white)
                    s.drawCircle(32 + Double(phase) / 8, 32 + Double(phase) / 8, 0.75)
                    if let filter { s.postProcess(filter) }
                }.sum()
            }
            let own = try light(nil)
            shares.append((try light(.bloom(threshold: 0.05, radius: 6)) - own) / own)
        }
        #expect(shares.min()! > 0.9 && shares.max()! / shares.min()! < 1.12, "\(shares)")
    }

    // MARK: Settings a sketch reaches by accident

    /// Every size, cut, and strength a glow or a blur holds is a finite number,
    /// whatever arithmetic made it.
    @Test(arguments: [Double.infinity, -.infinity, .nan, 1e300])
    func noFilterHoldsANumberThatIsNotOne(_ bad: Double) {
        let filters: [Filter] = [.gaussianBlur(radius: bad), .bloom(threshold: bad, amount: bad, radius: bad),
                                 .halation(threshold: bad, amount: bad, radius: bad),
                                 .dropShadow(radius: bad), .innerShadow(radius: bad),
                                 .dropShadow(offset: Vector2(bad, bad)),
                                 .halation(tint: Color(red: bad, green: 0.4, blue: bad, alpha: bad)),
                                 .tiltShift(focus: bad, angle: bad, band: bad, falloff: bad, radius: bad),
                                 .progressiveBlur(angle: bad, start: bad, end: bad, radius: bad)]
        for filter in filters {
            #expect(Self.numbers(in: filter.kind).allSatisfy { Float($0).isFinite }, "\(filter.kind)")
        }
    }

    private static func numbers(in value: Any) -> [Double] {
        if let d = value as? Double { return [d] }
        if let f = value as? Float { return [Double(f)] }
        return Mirror(reflecting: value).children.flatMap { numbers(in: $0.value) }
    }

    /// And the frame they make is a picture: a radius past any canvas blurs a field
    /// to itself and ends nothing.
    @Test func aRadiusPastAnyCanvasStillDrawsAPicture() throws {
        for filter in [Filter.gaussianBlur(radius: .infinity), .bloom(radius: .infinity),
                       .bloom(threshold: .infinity), .dropShadow(radius: .infinity)] {
            let frame = try Self.render { s in
                s.background(Color(linear: 0.25, green: 0.25, blue: 0.25)); s.postProcess(filter)
            }
            #expect(frame.rgba.allSatisfy { $0.isFinite })
            #expect(abs(frame.value(48, 48) - 0.25) < 0.01, "\(filter.kind)")
        }
    }

    // MARK: What a glow holds

    /// A glow borrows one texture and gives it back, so a chain of them holds one
    /// result each and one between them, over the three frames in flight.
    @Test func aChainOfGlowsSharesItsScratch() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let renderer = try MetalRenderer(device: device, pixelFormat: ollinColorPixelFormat,
                                         sampleCount: ollinPreferredSampleCount(device))
        let view = MTKView(frame: CGRect(x: 0, y: 0, width: 64, height: 64), device: device)
        view.colorPixelFormat = ollinColorPixelFormat
        view.drawableSize = CGSize(width: 64, height: 64)
        view.isPaused = true; view.enableSetNeedsDisplay = true
        let probe = Probe(); probe.side = 64
        probe.body = { s in
            s.background(.black); s.noStroke(); s.fill(.white); s.drawCircle(32, 32, 8)
            for _ in 0..<5 { s.postProcess(.bloom(radius: 4)) }
        }
        probe.setCanvasSize(width: 64, height: 64)
        try probe.setup()
        for _ in 0..<6 {
            probe.performDraw()
            renderer.render(probe.drawer, viewport: SIMD2<Float>(64, 64), in: view)
        }
        let held = try #require(renderer.census["filterTextures"])
        #expect(held > 0)
        #expect(held <= 3 * 3, "\(held) textures for five glows in three frames")
    }

    /// What a chain draws is the same whether its textures are handed round or each
    /// is its own: a window takes them from the pool, an export makes one per pass.
    @Test func aChainDrawsTheSameFromThePool() throws {
        func chain(_ s: Probe) {
            s.background(Color(white: 0.1)); s.noStroke()
            let layer = s.makeRenderTarget()
            s.withTarget(layer) { s.noStroke(); s.fill(.orange); s.drawCircle(30, 60, 12) }
            let lit = layer.filtered(.bloom(threshold: 0.1, radius: 5))
            s.drawImage(lit.filtered(.dropShadow(offset: Vector2(9, -6), radius: 3)).image, 0, 0)
            s.drawImage(lit.filtered(.innerShadow(offset: Vector2(-4, 3), radius: 2)).image, 30, 0)
            s.postProcess(.bloom(threshold: 0.2, radius: 6))
            s.postProcess(.halation(threshold: 0.4, radius: 9))
            s.postProcess(.tiltShift(radius: 4))
            s.postProcess(.bloom(threshold: 0.3, radius: 3))
            s.withOverlay { s.fill(.white); s.drawRect(4, 4, 12, 6) }
        }
        let pooled = try EffectInvariantTests.window(side: 96, drawable: 96, chain)
        let own = try Self.render(chain)
        // A window hands its frame over in 8 bits, with the light past white cut.
        var off = (by: 0.0, x: 0, y: 0)
        for y in 0..<96 { for x in 0..<96 { for c in 0..<3 {
            let by = abs(min(max(pooled.value(x, y, c), 0), 1) - min(max(own.value(x, y, c), 0), 1))
            if by > off.by { off = (by, x, y) }
        } } }
        #expect(off.by < 0.02, "off by \(off.by) at (\(off.x), \(off.y))")
    }

    /// A shader that does not compile leaves the picture it was given. Its own output
    /// was never written, and in a window that texture is one a glow just handed back.
    @Test func aBrokenShaderHandsThePictureOn() throws {
        func go(_ broken: Bool) throws -> Frame {
            try EffectInvariantTests.window(side: 96, drawable: 96) { s in
                s.background(Color(white: 0.3)); s.noStroke(); s.fill(.white); s.drawCircle(48, 48, 10)
                s.postProcess(.bloom(radius: 6))
                if broken { s.postProcess(.shader(Shader("this is no shader"))) }
            }
        }
        #expect(try go(true).worst(against: go(false), x: 0..<96, y: 0..<96).by < 0.008)
    }

    /// A generator that does not compile draws nothing, and a combine that does not
    /// keeps its base.
    @Test func aBrokenGeneratorOrCombineShowsNoLeftovers() throws {
        let bad = Shader("this is no shader")
        let frame = try EffectInvariantTests.window(side: 96, drawable: 96) { s in
            s.background(.black)
            let lamp = s.makeRenderTarget()
            s.withTarget(lamp) { s.noStroke(); s.fill(.white); s.drawCircle(24, 48, 12) }
            s.drawImage(lamp.filtered(.bloom(radius: 8)).image, 0, 0, 0, 0)
            let base = s.makeRenderTarget()
            s.withTarget(base) { s.noStroke(); s.fill(.green); s.drawRect(60, 10, 20, 20) }
            s.drawImage(base.combined(with: lamp, .shader(bad)).image, 0, 0)
            s.drawImage(s.generate(.shader(bad)).image, 0, 0)
        }
        #expect(frame.value(70, 20, 1) > 0.1 && frame.value(70, 20, 0) < 0.05)
        #expect(frame.value(24, 48, 0) < 0.01 && frame.value(40, 80, 1) < 0.01)
    }

    /// A layer history a kept canvas's filter reads is let go of with its owner.
    @Test func aKeptCanvasLetsGoOfAnOldHistory() throws {
        let probe = Probe()
        var history: LayerHistory?
        probe.holds = false
        probe.prepare = { s in s.noClear(); history = s.makeLayerHistory(capacity: 4) }
        probe.body = { s in
            s.background(.black)
            if let history { s.postProcess(.slitScan(history)) }
        }
        let renderer = try OllinApp.headlessRenderer(for: probe)
        _ = try OllinApp.renderImage(of: probe, frame: 2, fps: 60, renderer: renderer)
        #expect(renderer.layerHistorySlots.count == 1)
        history = nil
        probe.performDraw(); probe.performDraw()
        _ = renderer.image(of: probe.drawer, viewport: SIMD2<Float>(96, 96), width: 96, height: 96)
        #expect(renderer.layerHistorySlots.isEmpty)
    }
}
