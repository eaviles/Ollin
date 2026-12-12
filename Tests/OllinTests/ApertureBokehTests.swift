import CoreGraphics
import Ollin
import Testing

/// Probes for the shape an out-of-focus highlight takes: the opening the light came
/// through, rather than a circle. A blurred step edge is what these read, because the
/// blur of a step edge runs exactly as far as the opening reaches that way, so the
/// ramp's width measures the opening along one line without any of the dilution a
/// single bright dot would suffer. Metal-gated.
@Suite
@MainActor
struct ApertureBokehTests {

    /// A round opening reaches the same distance every way, so the ramp across a
    /// vertical edge is as wide as `maxBlur`.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aRoundOpeningReachesTheSameDistanceEveryWay() throws {
        let round = try rampWidth(EdgeProbe.make(blades: 0))
        #expect(abs(round - 60) <= 8)
    }

    /// Six blades put a flat side across the direction of the edge, so the blur reaches
    /// less far that way than a round opening does. Turning the iris by half a blade
    /// brings a corner around instead, and the blur reaches further than round.
    @Test(.enabled(if: Snapshot.hasMetal))
    func bladesReachFurtherAtACornerThanAlongAFlatSide() throws {
        let round = try rampWidth(EdgeProbe.make(blades: 0))
        let flat = try rampWidth(EdgeProbe.make(blades: 6))
        let corner = try rampWidth(EdgeProbe.make(blades: 6, irisAngle: .pi / 6))
        #expect(flat < round)
        #expect(corner > round)
        // A hexagon of the same area as the round opening: 0.952 across a flat side,
        // 1.0996 at a corner.
        #expect(abs(flat / round - 0.952) <= 0.09)
        #expect(abs(corner / round - 1.0996) <= 0.09)
    }

    /// Three blades make an opening that is not its own mirror image: a flat side one
    /// way and a corner the other. Behind the focus the blur reaches back over the edge
    /// by the flat's distance. In front of the focus the opening is turned half around,
    /// as a lens turns it (the light has not crossed yet when it lands), and the blur
    /// reaches by the corner's, twice as far. An even count is its own mirror image and
    /// reads the same on both sides of the focus.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anOddBladedOpeningTurnsAroundInFrontOfTheFocus() throws {
        let round = try rampWidth(EdgeProbe.make(blades: 0))
        let roundInFront = try rampWidth(EdgeProbe.make(blades: 0, inFront: true))
        let behind = try rampWidth(EdgeProbe.make(blades: 3))
        let inFront = try rampWidth(EdgeProbe.make(blades: 3, inFront: true))
        #expect(abs(roundInFront - round) <= 2, "a round opening reads \(round) behind the focus and \(roundInFront) in front")
        // A triangle of the round opening's area: 0.778 across a flat side, 1.555 at a corner.
        #expect(abs(behind / round - 0.778) <= 0.09, "behind the focus the blur reaches \(behind / round) of the round one")
        #expect(abs(inFront / roundInFront - 1.555) <= 0.12, "in front of the focus the blur reaches \(inFront / roundInFront) of the round one")
        let six = try rampWidth(EdgeProbe.make(blades: 6))
        let sixInFront = try rampWidth(EdgeProbe.make(blades: 6, inFront: true))
        #expect(abs(six - sixInFront) <= 2, "six blades read \(six) behind the focus and \(sixInFront) in front")
    }

    /// The blur plans its reach by tiles as wide as its widest blur, and skips a
    /// neighborhood of tiles that holds one color, since any blur of one color is that
    /// color. An edge that falls exactly on the tiles' grid has one flat color in every
    /// tile on each side of it, and it blurs like an edge anywhere else: the
    /// neighborhood holds two colors, whichever tiles they are in.
    @Test(.enabled(if: Snapshot.hasMetal))
    func anEdgeOnTheTileGridBlursLikeAnyOther() throws {
        // A cap of 60 px makes tiles 62 px wide, so 310 is a tile's edge and 300 is not.
        // The step is drawn with no soft rim, so the tiles beside it are flat to the bit.
        let offTheGrid = try rampWidth(EdgeProbe.make(blades: 0, hardEdged: true))
        let onTheGrid = try rampWidth(EdgeProbe.make(blades: 0, edgeAt: 310, hardEdged: true))
        #expect(abs(onTheGrid - offTheGrid) <= 3,
                "an edge on the tile grid blurs \(onTheGrid) px, one off it \(offTheGrid)")
        // Two edges left sharp agree as well, so the blur has to be there: most of
        // the 60 px cap, and short of where the measure gives up.
        #expect(onTheGrid >= 40 && onTheGrid < 100, "the edge on the grid blurs \(onTheGrid) px under a cap of 60")
    }

    /// Away from the middle of the frame the barrel clips the opening along the line to
    /// the middle, and hardly at all across it. So a highlight out near the right edge
    /// reaches much less far sideways than it does up and down: the lemon lying the long
    /// way around the frame.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theBarrelLaysAHighlightDownTowardTheCorner() throws {
        let acrossTheRadius = try rampWidth(EdgeProbe.make(catsEye: 1, edgeAt: 560), y: 300)
        let alongTheRadius = try rampWidth(EdgeProbe.make(catsEye: 1, horizontal: true),
                                           column: 560)
        #expect(acrossTheRadius < alongTheRadius * 0.7)
    }

    /// With no clipping asked for, the same two readings agree: the shape stays round
    /// wherever it sits in the frame.
    @Test(.enabled(if: Snapshot.hasMetal))
    func withoutClippingAHighlightStaysRoundAnywhereInTheFrame() throws {
        let acrossTheRadius = try rampWidth(EdgeProbe.make(edgeAt: 560), y: 300)
        let alongTheRadius = try rampWidth(EdgeProbe.make(horizontal: true), column: 560)
        #expect(abs(acrossTheRadius - alongTheRadius) <= 8)
    }

    /// A scene defocused by its own depth takes the blade count from the camera that
    /// drew it, so the live blur, the flare ghosts, and the path-traced export cannot
    /// disagree about what lens this is. Naming no blade count at the call is what
    /// leaves the camera in charge.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aSceneTakesItsBladesFromItsOwnCamera() throws {
        let round = try OllinApp.image(of: SceneProbe.make(blades: 0), frame: 1)
        let six = try OllinApp.image(of: SceneProbe.make(blades: 6), frame: 1)
        let again = try OllinApp.image(of: SceneProbe.make(blades: 6), frame: 1)
        #expect(difference(round, six) > 12)
        // Two runs of the same lens differ only by the present pass's own dither.
        #expect(difference(six, again) <= 2)
    }

    /// A depth map drawn by hand carries no camera, so it stays round on its own and
    /// only the call itself can shape it.
    @Test(.enabled(if: Snapshot.hasMetal))
    func aDrawnDepthMapStaysRoundUntilTheCallSaysOtherwise() throws {
        let round = try rampWidth(EdgeProbe.make())
        let stated = try rampWidth(EdgeProbe.make(blades: 6, irisAngle: .pi / 6))
        #expect(abs(round - 60) <= 8)
        #expect(stated > round)
    }

    /// The barrel changes the shape of a blur and never its light: a disc defocused
    /// through the clipped opening carries the light the sharp disc had, as it does
    /// through a round one. Dividing by the round opening's area, the gather let a
    /// pinched disc carry only the clipped share of its light.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theBarrelKeepsTheLight() throws {
        let sharp = try LinearLuminanceFrame(of: BarrelDiscProbe.make(catsEye: 1, maxBlur: 0)).total
        let round = try LinearLuminanceFrame(of: BarrelDiscProbe.make(catsEye: 0)).total
        let clipped = try LinearLuminanceFrame(of: BarrelDiscProbe.make(catsEye: 1)).total
        #expect(abs(round - sharp) < sharp * 0.01, "round \(round) against sharp \(sharp)")
        #expect(abs(clipped - sharp) < sharp * 0.01, "clipped \(clipped) against sharp \(sharp)")
    }

    /// Under the barrel a near disc's silhouette still falls as softly as its blur
    /// allows. With the clipped share of the light lost, the disc kept its whole color
    /// inside its silhouette (normalized by its own weights) and covered the backdrop by
    /// only that share outside: a step at the silhouette of everything near, growing
    /// toward the frame's edges.
    @Test(.enabled(if: Snapshot.hasMetal))
    func theBarrelLeavesNoStepAtASilhouette() throws {
        // The disc stands at (480, 300), so the barrel clips its opening along x, the
        // line to the frame's middle, and the walk down the column through its center
        // crosses the silhouette at y = 350 where the opening is nearly whole.
        let frame = try LinearLuminanceFrame(of: BarrelDiscProbe.make(catsEye: 1))
        let column = (300 ..< 420).map { frame.at(480, $0) }
        let inside = column[0]
        var steepest = 0.0
        for i in 1 ..< column.count { steepest = max(steepest, abs(column[i] - column[i - 1]) / inside) }
        // A disc blur of radius r spreads an edge over 2r, at most 2 / (pi r) a pixel.
        // Allowed: two and a half times that for the opening's shortest reach, which
        // the pinch leaves at (1 - p) of the blur, p being 0.9 of the way out to the corner.
        let shortest = 40.0 * (1 - 0.9 * 180 / hypot(300.0, 300.0))
        #expect(steepest < 2.5 * 2 / (.pi * shortest),
                "the silhouette steps by \(steepest) a pixel; a blur of \(shortest) px falls by at most \(2 / (.pi * shortest))")
    }

    // MARK: Readback helpers

    /// The largest difference between two images at any one channel, in 0...255. A mean
    /// is the wrong reading here: the shape of a highlight moves a few thousand pixels
    /// on a mostly black frame, which any average buries.
    private func difference(_ a: CGImage, _ b: CGImage) -> Double {
        let pa = Pixels(a), pb = Pixels(b)
        guard pa.bytes.count == pb.bytes.count else { return .infinity }
        var worst = 0.0
        for i in 0 ..< pa.bytes.count {
            worst = max(worst, abs(Double(pa.bytes[i]) - Double(pb.bytes[i])))
        }
        return worst
    }

    /// Half the width of the blurred ramp across the probe's edge, in pixels: the
    /// distance from the edge out to where the blur has run out of reach. Read on the
    /// bright side, from the edge outward, as the first sample that is essentially white.
    private func rampWidth(_ probe: EdgeProbe, y: Int = 300, column: Int? = nil) throws -> Double {
        let px = try edgeFrame(probe)
        let edge = Int(probe.edgeAt)
        // Walk away from the edge into the dark side. The blur runs out exactly where
        // the opening stops reaching back over the bright side, so the first sample
        // that is properly black (and stays black) is the reach. The present pass
        // dithers, so a single sample is not enough to call it.
        func sample(_ step: Int) -> Int {
            if let column { return Int(px.bytes[((edge - step) * px.width + column) * 4]) }
            return Int(px.bytes[(y * px.width + edge - step) * 4])
        }
        for step in 1 ..< 200 where (0 ... 3).allSatisfy({ sample(step + $0) <= 2 }) {
            return Double(step)
        }
        return 200
    }

    /// What changes an edge probe's picture: every setting it takes.
    private struct EdgeKey: Hashable {
        var blades: Int?, irisAngle: Double, catsEye: Double, edgeAt: Double, horizontal: Bool, inFront: Bool
        var hardEdged: Bool
    }

    /// The edge frames already rendered this run, so an opening several probes measure
    /// (the round one, the hexagon turned to a corner) is rendered once.
    private static var edges: [EdgeKey: Pixels] = [:]

    private func edgeFrame(_ probe: EdgeProbe) throws -> Pixels {
        let key = EdgeKey(blades: probe.blades, irisAngle: probe.irisAngle, catsEye: probe.catsEye,
                          edgeAt: probe.edgeAt, horizontal: probe.horizontal, inFront: probe.inFront,
                          hardEdged: probe.hardEdged)
        if let known = Self.edges[key] { return known }
        let px = Pixels(try OllinApp.image(of: probe, frame: 1))
        Self.edges[key] = px
        return px
    }

}

// MARK: Probe sketch

/// A hard black-to-white step edge over a depth map that is the same everywhere, so
/// every pixel blurs by exactly `maxBlur` and the ramp across the edge measures how far
/// the opening reaches in that direction and nothing else. The map is the far end
/// with the focus at the near one, or with `inFront` the other way around, so the
/// whole layer stands in front of the focus.
private final class EdgeProbe: Sketch {
    var blades: Int? = nil
    var irisAngle = 0.0
    var catsEye = 0.0
    var edgeAt = 300.0
    var horizontal = false
    var inFront = false
    /// The bright side as a polygon on whole pixels, which has no soft rim: the
    /// rectangle's own rim puts a gray pixel just outside its edge.
    var hardEdged = false

    static func make(blades: Int? = nil, irisAngle: Double = 0, catsEye: Double = 0,
                     edgeAt: Double = 300, horizontal: Bool = false, inFront: Bool = false,
                     hardEdged: Bool = false) -> EdgeProbe {
        let probe = EdgeProbe()
        probe.blades = blades; probe.irisAngle = irisAngle; probe.catsEye = catsEye
        probe.edgeAt = edgeAt; probe.horizontal = horizontal; probe.inFront = inFront
        probe.hardEdged = hardEdged
        return probe
    }

    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        compose {
            layer {
                background(.black)
                noStroke(); fill(.white)
                if hardEdged {
                    drawPolygon([Vector2(edgeAt, 0), Vector2(600, 0), Vector2(600, 600), Vector2(edgeAt, 600)])
                } else if horizontal {
                    drawRect(0, edgeAt, 600, 600 - edgeAt)
                } else {
                    drawRect(edgeAt, 0, 600 - edgeAt, 600)
                }
            }
            .defocused(by: aside { background(inFront ? .black : .white) },
                       focus: inFront ? 1 : 0, range: 0.05, maxBlur: 60,
                       blades: blades, irisAngle: irisAngle, catsEye: catsEye)
        }
    }
}

/// A small 3D scene defocused by its own depth buffer, so the blade count reaches the
/// blur through the camera rather than through the call.
private final class SceneProbe: Sketch {
    var blades = 0

    static func make(blades: Int) -> SceneProbe {
        let probe = SceneProbe()
        probe.blades = blades
        return probe
    }

    override var canvasSize: CanvasSize { .square(480) }
    override func draw() {
        noLoop()
        background(.black)
        let scene = makeRenderTarget()
        withTarget(scene) {
            background(Color(white: 0.02))
            var view = Camera3D(eye: Vector3(0, 1.4, 9), target: Vector3(0, 0, -2),
                                near: 4, far: 22,
                                projection: .perspective(fieldOfView: .pi / 4))
            view.apertureBlades = blades
            camera(view)
            // Small, very bright balls on black, so what the blur spreads is close to a
            // point of light and the shape of the opening is most of what is left.
            ambientLight(.white)
            for i in 0 ..< 4 {
                let t = Double(i) / 3
                withState {
                    translate(-2.6 + t * 5.2, 0, 3 - t * 12)
                    fill(.white)
                    drawSphere(radius: 0.34)
                }
            }
        }
        drawImage(scene.combined(with: scene.depth,
                                 .defocus(focus: 1, range: 0.05, maxBlur: 70)).image, 0, 0)
    }
}

/// A white disc of radius 50 at (480, 300) over black, at the near end of its depth
/// map with the backdrop at the far end, focus 0.5, range 0.05: the disc blurs by the
/// full `maxBlur` (40 px, so it reaches 570 and never the frame's edge), and the
/// barrel's pinch there is 0.9 of 180 / 424 at a `catsEye` of 1.
private final class BarrelDiscProbe: Sketch {
    var catsEye = 0.0
    var maxBlur = 40.0

    static func make(catsEye: Double, maxBlur: Double = 40) -> BarrelDiscProbe {
        let probe = BarrelDiscProbe()
        probe.catsEye = catsEye; probe.maxBlur = maxBlur
        return probe
    }

    override var canvasSize: CanvasSize { .square(600) }
    override func draw() {
        noLoop()
        compose {
            layer {
                background(.black)
                noStroke(); fill(.white)
                drawCircle(480, 300, 50)
            }
            .defocused(by: aside {
                background(.white)
                noStroke(); fill(.black)
                drawCircle(480, 300, 50)
            }, focus: 0.5, range: 0.05, maxBlur: maxBlur, catsEye: catsEye)
        }
    }
}
