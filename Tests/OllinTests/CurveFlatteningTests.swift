import Foundation
import Testing
@testable import Ollin
@testable import OllinExpander

/// A curve drawn as straight pieces stays within a tenth of a pixel of
/// itself: the pieces are counted from how much the curve bends, never from
/// its length alone, so a small circle shows no facets and a curve drawn
/// enlarged is cut by the pixels it lands on.
@Suite struct CurveFlatteningTests {

    /// The farthest a cubic stands from the polyline it was cut into, read
    /// off the curve itself at sixteen places inside every piece.
    private func deviation(of curve: CubicBezier, from points: [Vector2]) -> Double {
        // `points` leaves the start out, and the cut is at even steps of the parameter.
        let all = [curve.start] + points
        let pieces = points.count
        var worst = 0.0
        for i in 0..<pieces {
            let a = all[i], b = all[i + 1]
            let ab = b - a
            let length2 = max(ab.dot(ab), 1e-300)
            for k in 1..<16 {
                let t = (Double(i) + Double(k) / 16) / Double(pieces)
                let p = curve.point(at: t)
                let along = min(max((p - a).dot(ab) / length2, 0), 1)
                worst = max(worst, (p - (a + ab * along)).length)
            }
        }
        return worst
    }

    private func quarterCircle(_ r: Double) -> CubicBezier {
        let k = 0.5522847498307936
        return CubicBezier(start: Vector2(r, 0), control1: Vector2(r, k * r), control2: Vector2(k * r, r), end: Vector2(0, r))
    }

    /// A circle of four cubics, the form an imported drawing and a rounded
    /// corner take, stands within a tenth of a unit of its chords at every
    /// size. Cut by length alone it stood 0.18 off at a radius of 20.
    @Test(arguments: [0.5, 2.0, 5.0, 10.0, 20.0, 31.0, 40.0, 100.0, 400.0, 2000.0])
    func aCircleOfCubicsStaysWithinATenthOfAUnit(radius: Double) {
        let curve = quarterCircle(radius)
        let points = CurveSampling.cubic(from: curve.start, control1: curve.control1, control2: curve.control2, end: curve.end)
        let off = deviation(of: curve, from: points)
        #expect(off <= 0.1, "radius \(radius): \(points.count) pieces stand \(off) from the curve")
    }

    /// The same holds for a curve that is no circle: a cubic with a tight
    /// turn at one end, a quadratic, a smooth run through points, and a
    /// Hobby fit.
    @Test func aBentCurveStaysWithinTheTolerance() {
        let hook = CubicBezier(start: Vector2(0, 0), control1: Vector2(300, 0), control2: Vector2(300, 40), end: Vector2(260, 40))
        for tolerance in [0.5, 0.1, 0.02] {
            let points = CurveSampling.cubic(from: hook.start, control1: hook.control1, control2: hook.control2, end: hook.end,
                                             tolerance: tolerance)
            let off = deviation(of: hook, from: points)
            #expect(off <= tolerance, "a hook at tolerance \(tolerance): \(points.count) pieces stand \(off) off")
        }
        // A quadratic, as the cubic it is.
        let a = Vector2(10, 200), c = Vector2(120, -40), b = Vector2(230, 200)
        let quad = CubicBezier(start: a, control1: a + (c - a) * (2.0 / 3.0), control2: b + (c - b) * (2.0 / 3.0), end: b)
        let flat = CurveSampling.quadratic(from: a, control: c, end: b)
        #expect(deviation(of: quad, from: flat) <= 0.1)

        // A smooth run: every span against the cubic `Path.cubics` says it is.
        let anchors = [Vector2(0, 0), Vector2(60, 90), Vector2(140, -30), Vector2(180, 80), Vector2(260, 10)]
        let path = Path { p in
            p.move(to: anchors[0])
            for point in anchors.dropFirst() { p.curve(to: point) }
        }
        let run = path.contour.points
        var cursor = 0
        for span in path.cubics {
            // The span's pieces run from its start to the next anchor.
            let end = run[(cursor + 1)...].firstIndex { $0.distance(to: span.end) < 1e-9 }!
            #expect(deviation(of: span, from: Array(run[(cursor + 1)...end])) <= 0.1)
            cursor = end
        }

        let hobby = HobbySpline(through: anchors, closed: true)
        let fit = hobby.sampledPoints() + [anchors[0]]
        var at = 0
        for span in hobby.segments {
            let end = fit[(at + 1)...].firstIndex { $0.distance(to: span.end) < 1e-9 }!
            let curve = CubicBezier(start: span.start, control1: span.control1, control2: span.control2, end: span.end)
            #expect(deviation(of: curve, from: Array(fit[(at + 1)...end])) <= 0.1)
            at = end
        }
    }

    /// A curve is never cut into fewer pieces than its length alone asked
    /// for before the bend was counted: six, and one for every eight units.
    /// So nothing drawn from a path's points grows coarser.
    @Test func aCurveIsNeverCutCoarserThanItsLengthAsks() {
        // Straight as a curve can be: the bend asks for one piece.
        let straight = CurveSampling.cubic(from: Vector2(0, 0), control1: Vector2(100, 0), control2: Vector2(200, 0), end: Vector2(300, 0))
        #expect(straight.count == 38)
        let short = CurveSampling.quadratic(from: Vector2(0, 0), control: Vector2(1, 0.01), end: Vector2(2, 0))
        #expect(short.count == 6)
        // A loose tolerance takes nothing away either.
        let loose = CurveSampling.cubic(from: Vector2(0, 0), control1: Vector2(40, 60), control2: Vector2(80, 60), end: Vector2(120, 0),
                                        tolerance: 50)
        #expect(loose.count == 24)
    }

    /// A path names its own tolerance: a tenth of the usual one for a path
    /// drawn ten times its size, and the points follow.
    @Test func aPathIsCutToTheToleranceItIsGiven() {
        let r = 4.0, k = 0.5522847498307936 * 4.0
        let path = Path { p in
            p.move(to: Vector2(r, 0))
            p.cubicCurve(to: Vector2(0, r), control1: Vector2(r, k), control2: Vector2(k, r))
        }
        #expect(path.contour.points == path.contour(tolerance: 0.1).points)
        #expect(path.shape.contours[0].points == path.contour.points)
        let curve = quarterCircle(r)
        for tolerance in [0.1, 0.01, 0.001] {
            let points = path.contour(tolerance: tolerance).points
            #expect(deviation(of: curve, from: Array(points.dropFirst())) <= tolerance,
                    "tolerance \(tolerance): \(points.count) points")
            #expect(path.shape(tolerance: tolerance).contours[0].points == points)
        }
        #expect(path.contour(tolerance: 0.001).points.count > path.contour.points.count)
    }

    /// A curve with a point at infinity, or one that is not a number, is cut
    /// into some finite count and never traps; so is a tolerance of zero, of
    /// less than zero, and one that is not a number.
    @Test func aCurveThatIsNotFiniteIsStillCut() {
        let far = CurveSampling.cubic(from: .zero, control1: Vector2(.infinity, 0), control2: Vector2(1, 1), end: Vector2(2, 0))
        #expect(far.count >= 6 && far.count <= 1000)
        let none = CurveSampling.quadratic(from: .zero, control: Vector2(.nan, .nan), end: Vector2(2, 0))
        #expect(none.count >= 6 && none.count <= 1000)
        for tolerance in [0.0, -1.0, .nan, .infinity] {
            let cut = CurveSampling.cubic(from: .zero, control1: Vector2(10, 30), control2: Vector2(30, 30), end: Vector2(40, 0),
                                          tolerance: tolerance)
            #expect(cut.count >= 6 && cut.count <= 1000, "tolerance \(tolerance): \(cut.count) pieces")
        }
        #expect(StrokeExpander.circleSegments(for: .infinity) == 100_000)
        #expect(StrokeExpander.circleSegments(for: .nan) == 24)
        #expect(StrokeExpander.circleSegments(for: -3) == 24)
    }

    /// A tessellated circle (an arc, a dashed ring, a round join) keeps every
    /// edge within a tenth of a unit of the circle. An eight-point edge alone
    /// stood a quarter of a pixel inside a circle 31 in radius.
    @Test(arguments: [0.05, 1.0, 6.0, 12.0, 20.0, 31.0, 50.0, 80.0, 200.0, 1500.0])
    func aTessellatedCircleStaysWithinATenthOfAUnit(radius: Double) {
        let n = StrokeExpander.circleSegments(for: radius)
        let inside = radius * (1 - cos(.pi / Double(n)))
        #expect(inside <= 0.1, "radius \(radius): \(n) edges stand \(inside) inside the circle")
        #expect(n >= 24 && n >= Int((2 * .pi * radius / 8).rounded(.up)))
    }
}

/// The same curve under a transform: what is drawn is cut by the pixels it
/// lands on, read back from the vector export, which records the points the
/// drawer was handed.
@Suite(.enabled(if: Snapshot.hasMetal))
@MainActor
struct CurveFlatteningUnderATransformTests {

    private final class Scaled: Sketch {
        var zoom = 1.0
        var byValue = false
        override var canvasSize: CanvasSize { .square(400) }
        override func setup() { noLoop() }
        override func draw() {
            background(.white)
            noFill(); stroke(.black)
            scale(zoom)
            let r = 12.0, k = 0.5522847498307936 * 12.0
            let build: (inout Path) -> Void = { p in
                p.move(to: Vector2(14 + r, 14))
                p.cubicCurve(to: Vector2(14, 14 + r), control1: Vector2(14 + r, 14 + k), control2: Vector2(14 + k, 14 + r))
            }
            if byValue { drawShape(Path(build).shape) } else { drawShape(build) }
        }
    }

    /// How far inside the true quarter circle the recorded points' chords
    /// stand, in canvas pixels.
    private func facet(zoom: Double, byValue: Bool = false) throws -> (pixels: Double, points: Int) {
        let sketch = Scaled()
        sketch.zoom = zoom; sketch.byValue = byValue
        let svg = try SVG(data: Data(try OllinApp.svg(of: sketch).utf8))
        // The frame's background is a contour of its own; the curve is the one with the points.
        let points = try #require(svg.contours.max { $0.points.count < $1.points.count }).points
        let center = Vector2(14, 14) * zoom, radius = 12 * zoom
        var worst = 0.0
        for i in 0..<(points.count - 1) {
            worst = max(worst, radius - ((points[i] + points[i + 1]) / 2 - center).length)
        }
        return (worst, points.count)
    }

    /// Drawn through `drawShape { }` a curve keeps its facets under a tenth
    /// of a pixel whatever the scale it is drawn under.
    @Test(arguments: [0.25, 1.0, 3.0, 8.0, 30.0])
    func aCurveDrawnEnlargedIsCutByThePixel(zoom: Double) throws {
        let drawn = try facet(zoom: zoom)
        #expect(drawn.pixels <= 0.1, "at \(zoom)x: \(drawn.points) points, facets of \(drawn.pixels) px")
    }

    /// A shape made from the path beforehand has no transform to read, so
    /// it keeps the cut of its own units: the form to reach for is
    /// `shape(tolerance:)`.
    @Test func aShapeMadeBeforehandKeepsItsOwnCut() throws {
        let plain = try facet(zoom: 1, byValue: true)
        let large = try facet(zoom: 8, byValue: true)
        #expect(plain.points == large.points)
        #expect(large.pixels > 0.1)
    }
}
